#!/usr/bin/env bash

# 通用打包脚本
# 支持指定 Maven profile，并自动分析服务依赖顺序，更新部署脚本。

set -euo pipefail  # 严格错误处理模式

# --- 全局变量定义 ---
readonly SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
# 支持项目根目录及 scripts/java-app 等嵌套入口。
project_root_candidate="$SCRIPT_DIR"
while [ ! -f "$project_root_candidate/pom.xml" ] && [ "$project_root_candidate" != / ]; do
  project_root_candidate=$(dirname "$project_root_candidate")
done
if [ "$project_root_candidate" = / ]; then project_root_candidate="$SCRIPT_DIR"; fi
readonly PROJECT_ROOT_DIR="$project_root_candidate"
readonly DEFAULT_MAVEN_PROFILE="dev"
readonly TOOLS_DIR="${PROJECT_ROOT_DIR}/.tools"
readonly MVND_DIR="${TOOLS_DIR}/mvnd"
readonly MVND_INSTALL_SCRIPT="${MVND_INSTALL_SCRIPT:-$PROJECT_ROOT_DIR/build-tools/mvnd/mvnd.sh}"
readonly DEP_FILE="$PROJECT_ROOT_DIR/.service-order.conf"
readonly DEP_FILE_IGNORE_ENTRY=".service-order.conf"
# 全局变量
MAVEN_PROFILE="${DEFAULT_MAVEN_PROFILE}"
TARGET_MODULE=""
OFFLINE_MODE=false
CLEAN_BUILD=true
SKIP_TESTS=true
FLATTEN_SKIP="${FLATTEN_SKIP:-true}"
PARALLEL_THREADS="1C"
LOCAL_RUN=false
BUILD_COMMAND=""
VERBOSE_MODE=false
BUILD_PROGRESS_INTERVAL_SECONDS="${BUILD_PROGRESS_INTERVAL_SECONDS:-30}"
INSTALL_MODE=false
FAILURE_REPORTED=false
# 动态变更模块检测的计划与成功快照
DYNAMIC_CHANGED_MODULES=()
DYNAMIC_CHANGES_DETECTED=false
DYNAMIC_CHANGES_RESULT=0
# 本次是否真正执行了 Maven 构建（false=跳过构建复用产物）
BUILD_EXECUTED=false
BUILD_FORCE=false
PREVIEW_MODE=false
BUILD_STATE_FILE=""
BUILD_PENDING_SNAPSHOT=""
BUILD_JAVA_VERSION=""
CHANGE_BASE="${GIT_PREVIOUS_SUCCESSFUL_COMMIT:-}"
MAVEN_SETTINGS="${MAVEN_SETTINGS:-}"
MAVEN_EXTRA_PROFILES="${MAVEN_EXTRA_PROFILES:-}"
OS=$(uname -s)
cpu_cores=2  # 默认值

# 获取CPU核心数的函数
get_cpu_cores() {
    local cores=2  # 默认值
    case "$OS" in
        Linux)
            if command -v nproc >/dev/null 2>&1; then
                cores=$(nproc)
            fi
            ;;
        Darwin)
            if command -v sysctl >/dev/null 2>&1; then
                cores=$(sysctl -n hw.logicalcpu 2>/dev/null || echo 2)
            fi
            ;;
        *)
            cores=2
            ;;
    esac
    echo "$cores"
}

# 初始化CPU核心数
cpu_cores=$(get_cpu_cores)

# 显示帮助信息
show_help() {
    cat << EOF
用法: $0 [选项] [Maven Profile]

参数:
  Maven Profile        Maven 构建配置文件 (默认: dev)

选项:
  -m, --module=<modules>   指定要构建的模块（支持逗号分隔的多个模块名，支持模糊匹配）
  -P, --profile=<profile>  指定 Maven profile（默认: dev）
  --offline           离线构建模式
  --no-clean          跳过清理阶段
  --local-run         本地启动构建，不生成部署包（通常配合 -m、--install、--no-clean）
  --with-tests        执行测试
  --install           强制使用 install 目标；指定模块中含公共库模块时会自动启用
  --force-build       忽略成功快照，重新执行全量构建
  --change-base COMMIT 将指定 Git 基线后的变更纳入构建计划
  --settings FILE     指定 Maven settings.xml
  --threads=<num>     并行线程数（默认: 1C，显式参数优先生效）
  --verbose, -v       详细输出模式，实时显示完整 Maven 输出
  --list-modules      列出所有可用模块（默认）；配合 --format 输出可部署服务清单
  --gen-deps          扫描全部可部署模块并生成服务依赖顺序文件 (.service-order.conf)
  --format=<format>   配合 --list-modules 使用，支持 table、tsv
  --dry-run          只显示将要执行的命令，不实际执行
  -h, --help         显示此帮助信息

示例:
  $0                                    # 使用默认配置构建所有模块
  $0 -P prod                              # 使用 prod profile 构建
  $0 -m <module>                       # 构建指定模块
  $0 -P prod --offline -m <module>     # 离线构建指定模块
  $0 --no-clean --with-tests          # 不清理且执行测试
  $0 --list-modules                   # 列出所有可用模块
  $0 --list-modules --format=tsv      # 输出 CI 可解析的可部署服务清单
  $0 --gen-deps                  # 生成服务依赖顺序文件（供 deploy.sh 使用）
  $0 --dry-run prod -m <module>       # 预览构建命令

环境变量:
  JAVA_HOME           Java 安装目录
  MAVEN_OPTS          Maven JVM 选项
  FLATTEN_SKIP        是否跳过 flatten-maven-plugin（默认: true）
  STARTUP_LOG_LEVEL   DEBUG 显示构建命令及日志路径（默认: INFO）
  BUILD_PROGRESS_INTERVAL_SECONDS  慢构建提示间隔（默认: 30 秒）

EOF
}
# --- 2. 颜色定义 ---
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly NC='\033[0m' # No Color

# 日志函数
log_info() {
    echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${GREEN}[INFO]${NC} $*"
}

log_error() {
    echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${RED}[ERROR]${NC} $*" >&2
}

log_warn() {
    echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${YELLOW}[WARN]${NC} $*" >&2
}

log_debug() {
    if [[ "$VERBOSE_MODE" == true || "${STARTUP_LOG_LEVEL:-INFO}" == DEBUG ]]; then
        echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${BLUE}[DEBUG]${NC} $*" >&2
    fi
}

# macOS 的 BSD tar 会在 locale 不存在时返回失败。某些终端环境会注入
# C.UTF-8，但本机 locale 列表未必提供该名称，导致 Maven 已成功后在生成
# 部署包阶段因 tar 退出码 1 误报整次打包失败。
normalize_locale() {
    local configured_locale="${LC_ALL:-}"
    local available_locales=""
    local locale_name=""
    local locale_valid=false

    available_locales=$(locale -a 2>/dev/null || true)
    if [ -n "$configured_locale" ]; then
        while IFS= read -r locale_name; do
            if [ "$locale_name" = "$configured_locale" ]; then
                locale_valid=true
                break
            fi
        done <<< "$available_locales"
    fi

    if [ "$locale_valid" = true ]; then
        return 0
    fi

    for locale_name in en_US.UTF-8 zh_CN.UTF-8 C; do
        while IFS= read -r available_locale; do
            if [ "$available_locale" = "$locale_name" ]; then
                export LC_ALL="$locale_name"
                unset LC_CTYPE
                # 仅当用户显式设置了不可用的 locale 才告警；未设置（自动回退）保持静默。
                if [ -n "$configured_locale" ]; then
                    log_warn "LC_ALL=$configured_locale 不可用，改用 LC_ALL=$locale_name"
                fi
                return 0
            fi
        done <<< "$available_locales"
    done

    unset LC_ALL LC_CTYPE
    log_warn "未找到可用 LC_ALL，已清除无效 locale 环境变量"
}

normalize_locale

# 错误退出函数
die() {
    log_error "$*"
    FAILURE_REPORTED=true
    exit 1
}
# 清理函数
cleanup() {
    local exit_code=$?
    if [ -n "${BUILD_PROGRESS_PID:-}" ]; then kill "$BUILD_PROGRESS_PID" 2>/dev/null || true; fi
    if [ -n "${BUILD_PID:-}" ]; then kill -TERM "$BUILD_PID" 2>/dev/null || true; fi
    if [ $exit_code -ne 0 ] && [[ "${FAILURE_REPORTED:-false}" != true ]]; then
        log_error "构建过程异常退出，退出码: $exit_code"
    fi
    # 构建日志供失败诊断及耗时对比，按日志保留策略清理，不在退出时删除。
}

# 设置信号处理
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM


# 解析命令行参数
parse_arguments() {
    local dry_run=false
    local list_modules=false
    local generate_dep_file=false
    local output_format=""
    local show_help=false

    while [[ $# -gt 0 ]]; do
        case $1 in
            --force-build) BUILD_FORCE=true; shift ;;
            --change-base|--settings|--profile|--module)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || die "参数 $1 缺少值"
                case "$1" in
                    --change-base) CHANGE_BASE="$2" ;;
                    --settings) MAVEN_SETTINGS="$2" ;;
                    --profile) MAVEN_PROFILE="$2" ;;
                    --module) TARGET_MODULE="$2" ;;
                esac
                shift 2 ;;
            -m|--module=*)
                if [[ "$1" == -m ]]; then
                    # 处理 -m module 形式
                    if [ $# -gt 1 ]; then
                        TARGET_MODULE="$2"
                        shift 2
                    else
                        die "选项 -m 需要一个参数"
                    fi
                elif [[ "$1" == -m=* ]]; then
                    # 处理 -m=module 形式
                    TARGET_MODULE="${1#-m=}"
                    shift
                else
                    # 处理 --module=module 形式
                    TARGET_MODULE="${1#--module=}"
                    shift
                fi
                ;;
            -P*)
                # 处理 -Ptest, -P=test 和 -P test 形式
                if [[ "$1" == -P* ]] && [[ "$1" != "-P" ]]; then
                    MAVEN_PROFILE="${1#-P}"
                    # 如果以=开头，提取等号后的值
                    if [[ "$MAVEN_PROFILE" == =* ]]; then
                        MAVEN_PROFILE="${MAVEN_PROFILE#=}"
                        if [[ -z "$MAVEN_PROFILE" ]]; then
                            die "选项 -P 需要一个参数"
                        fi
                    fi
                    shift
                elif [[ "$1" == "-P" ]]; then
                    if [ $# -gt 1 ]; then
                        MAVEN_PROFILE="$2"
                        shift 2
                    else
                        die "选项 -P 需要一个参数"
                    fi
                fi
                ;;
            --profile=*)
                MAVEN_PROFILE="${1#--profile=}"
                shift
                ;;
            --offline)
                OFFLINE_MODE=true
                shift
                ;;
            --no-clean)
                CLEAN_BUILD=false
                shift
                ;;
            --local-run)
                LOCAL_RUN=true
                shift
                ;;
            --with-tests)
                SKIP_TESTS=false
                shift
                ;;
            --install)
                INSTALL_MODE=true
                shift
                ;;
            -v|--verbose)
                VERBOSE_MODE=true
                shift
                ;;
            --threads=*)
                local thread_value="${1#--threads=}"
                # 验证线程参数格式（数字或带C后缀的格式）
                if [[ "$thread_value" =~ ^[1-9][0-9]*C?$ ]]; then
                    PARALLEL_THREADS="$thread_value"
                else
                    die "无效的线程参数: ${thread_value}。应为数字或带C后缀的格式（如 4 或 2C）"
                fi
                shift
                ;;
            --list-modules)
                list_modules=true
                shift
                ;;
            --gen-deps)
                generate_dep_file=true
                shift
                ;;
            --format=*)
                output_format="${1#--format=}"
                shift
                ;;
            --dry-run)
                dry_run=true
                shift
                ;;
            -h|--help)
                show_help=true
                shift
                ;;
            *)
                # 如果参数不是选项，可能是一个 Maven profile
                if [[ "$1" == -* ]]; then
                    die "未知选项: $1。使用 -h 或 --help 查看帮助信息。"
                else
                    MAVEN_PROFILE="$1"
                    shift
                fi
                ;;
        esac
    done
    
    # 处理特殊操作
    if [[ "$show_help" == true ]]; then
        show_help
        exit 0
    fi
    
    if [[ "$list_modules" == true ]]; then
        list_available_modules "$output_format"
        exit 0
    fi

    if [[ "$generate_dep_file" == true ]]; then
        generate_dependency_file "true"
        exit $?
    fi

    if [[ "$dry_run" == true ]]; then
        perform_dry_run
        exit 0
    fi

}

# 从 pom.xml 中提取模块列表到临时文件
extract_modules_from_pom() {
    local pom_file=$1
    local temp_file=$2
    awk '
    BEGIN { in_comment = 0 }
    {
        line = $0
        while (length(line) > 0) {
            if (!in_comment) {
                idx = index(line, "<!--")
                if (idx > 0) {
                    prefix = substr(line, 1, idx - 1)
                    print prefix
                    line = substr(line, idx + 4)
                    in_comment = 1
                } else {
                    print line
                    break
                }
            } else {
                idx = index(line, "-->")
                if (idx > 0) {
                    line = substr(line, idx + 3)
                    in_comment = 0
                } else {
                    break
                }
            }
        }
    }' "$pom_file" 2>/dev/null | grep -oE "<module>[^<]*</module>" | sed -E "s/<module>([^<]+)<\/module>/\1/" > "$temp_file" || true
}

collect_reactor_pom_files() {
    local pom_file=$1
    local target_ref=$2
    local abs_pom
    abs_pom="$(cd "$(dirname "$pom_file")" && pwd)/$(basename "$pom_file")"

    local temp_file
    temp_file=$(mktemp)
    extract_modules_from_pom "$abs_pom" "$temp_file"
    if [ ! -s "$temp_file" ]; then
        rm -f "$temp_file"
        return 0
    fi

    eval "local -a existing_poms=(\"\${${target_ref}[@]:-}\")"
    local existing
    for existing in "${existing_poms[@]}"; do
        if [ "$existing" = "$abs_pom" ]; then
            rm -f "$temp_file"
            return 0
        fi
    done
    eval "${target_ref}+=(\"\$abs_pom\")"

    local pom_dir
    pom_dir=$(dirname "$abs_pom")
    while IFS= read -r module_name; do
        local child_pom="$pom_dir/$module_name/pom.xml"
        if [ -f "$child_pom" ]; then
            collect_reactor_pom_files "$child_pom" "$target_ref"
        fi
    done < "$temp_file"
    rm -f "$temp_file"
}

# 统计可部署模块数量
count_deployable_modules() {
    eval "local -a pom_files_ref=(\"\${${1}[@]:-}\")"
    local count=0
    local temp_file=$(mktemp)
    
    for pom_file in "${pom_files_ref[@]}"; do
        local module_dir=$(dirname "$pom_file")
        local relative_path=""
        if [ "$module_dir" != "$PROJECT_ROOT_DIR" ]; then
            relative_path="${module_dir#"$PROJECT_ROOT_DIR"/}"
        fi
        
        extract_modules_from_pom "$pom_file" "$temp_file"
        while IFS= read -r module_name; do
            local full_module_path
            if [ -z "$relative_path" ]; then
                full_module_path="$module_name"
            else
                full_module_path="$relative_path/$module_name"
            fi
            
            local module_path
            if [ -z "$relative_path" ]; then
                module_path="$PROJECT_ROOT_DIR/$module_name"
            else
                module_path="$PROJECT_ROOT_DIR/$relative_path/$module_name"
            fi
            
            if [ -d "$module_path" ] && is_deployable_module "$module_path"; then
                count=$((count + 1))
            fi
        done < "$temp_file"
    done
    
    rm -f "$temp_file"
    echo $count
}

# 列出模块
# 无 format 参数：输出全量模块列表（含 [✓] 可部署标记）
# format=table：输出可部署模块表格（序号/模块路径/服务名/Helm Key）
# format=tsv：输出可部署模块 TSV（供 CI 解析）
list_available_modules() {
    local output_format="${1:-}"

    # 指定 format 时只输出可部署模块
    if [ -n "$output_format" ]; then
        case "$output_format" in
            table)
                printf '%-5s %-45s %-25s %-25s\n' "序号" "模块路径" "服务名" "Helm Key"
                collect_selected_deployable_module_rows | while IFS=$'\t' read -r order module_path service_name helm_key; do
                    printf '%-5s %-45s %-25s %-25s\n' "$order" "$module_path" "$service_name" "$helm_key"
                done
                ;;
            tsv)
                collect_selected_deployable_module_rows
                ;;
            *)
                die "不支持的输出格式: ${output_format}。支持 table、tsv"
                ;;
        esac
        return
    fi

    log_info "应用服务模块列表:"

    # 查找所有包含模块定义的 pom.xml 文件
    local pom_files=()
    find_pom_files_with_modules pom_files

    # 先统计可部署模块数量
    local deployable_count
    deployable_count=$(count_deployable_modules pom_files)

    local temp_file=$(mktemp)

    # 遍历所有包含模块的 pom.xml 文件并显示
    for pom_file in "${pom_files[@]}"; do
        local module_dir=$(dirname "$pom_file")
        local relative_path=""
        if [ "$module_dir" != "$PROJECT_ROOT_DIR" ]; then
            relative_path="${module_dir#"$PROJECT_ROOT_DIR"/}"
        fi

        extract_modules_from_pom "$pom_file" "$temp_file"
        while IFS= read -r module_name; do
            local full_module_path
            if [ -z "$relative_path" ]; then
                full_module_path="$module_name"
            else
                full_module_path="$relative_path/$module_name"
            fi

            local module_path
            if [ -z "$relative_path" ]; then
                module_path="$PROJECT_ROOT_DIR/$module_name"
            else
                module_path="$PROJECT_ROOT_DIR/$relative_path/$module_name"
            fi

            if [ -d "$module_path" ]; then
                if is_deployable_module "$module_path"; then
                    printf "  %-40s [✓]\n" "$full_module_path"
                else
                    printf "  %-40s [ ]\n" "$full_module_path"
                fi
            fi
        done < "$temp_file"
    done

    rm -f "$temp_file"

    # 显示统计信息
    echo "说明: [✓] = 可部署模块（$deployable_count 个可部署）"
}

helm_key_for_service() {
    local service_name=$1
    echo "$service_name"
}

module_path_from_dir() {
    local module_dir=$1
    printf '%s\n' "${module_dir#"$PROJECT_ROOT_DIR"/}"
}

collect_deployable_module_rows_unsorted() {
    local pom_files=()
    find_pom_files_with_modules pom_files

    local temp_file
    temp_file=$(mktemp)
    local order=0
    if is_deployable_module "$PROJECT_ROOT_DIR"; then
        local root_service
        root_service=$(get_artifact_id_from_pom "$PROJECT_ROOT_DIR/pom.xml")
        printf '1\t.\t%s\t%s\n' "$root_service" "$(helm_key_for_service "$root_service")"
        rm -f "$temp_file"
        return 0
    fi

    for pom_file in "${pom_files[@]}"; do
        local module_dir
        module_dir=$(dirname "$pom_file")
        local relative_path=""
        if [ "$module_dir" != "$PROJECT_ROOT_DIR" ]; then
            relative_path="${module_dir#"$PROJECT_ROOT_DIR"/}"
        fi

        extract_modules_from_pom "$pom_file" "$temp_file"
        while IFS= read -r module_name; do
            local full_module_path
            if [ -z "$relative_path" ]; then
                full_module_path="$module_name"
            else
                full_module_path="$relative_path/$module_name"
            fi

            local module_path="$PROJECT_ROOT_DIR/$full_module_path"
            if [ -d "$module_path" ] && is_deployable_module "$module_path"; then
                local service_name
                service_name=$(get_artifact_id_from_pom "$module_path/pom.xml")
                local helm_key
                helm_key=$(helm_key_for_service "$service_name")
                order=$((order + 1))
                printf '%s\t%s\t%s\t%s\n' "$order" "$full_module_path" "$service_name" "$helm_key"
            fi
        done < "$temp_file"
    done

    rm -f "$temp_file"
}

row_service_name() {
    echo "$1" | awk -F '\t' '{print $3}'
}

row_module_path() {
    echo "$1" | awk -F '\t' '{print $2}'
}

service_api_artifact() {
    local service_name=$1
    if [[ "$service_name" == *-service ]]; then
        echo "${service_name%-service}-api"
    else
        echo "${service_name}-api"
    fi
}

row_runtime_dependencies() {
    local current_row=$1
    shift
    local current_service
    current_service=$(row_service_name "$current_row")
    local module_path
    module_path=$(row_module_path "$current_row")
    local pom_file="$PROJECT_ROOT_DIR/$module_path/pom.xml"
    [ -f "$pom_file" ] || return 0

    local candidate_row
    for candidate_row in "$@"; do
        local candidate_service
        candidate_service=$(row_service_name "$candidate_row")
        [ "$candidate_service" = "$current_service" ] && continue

        local api_artifact
        api_artifact=$(service_api_artifact "$candidate_service")
        if grep -q "<artifactId>${api_artifact}</artifactId>" "$pom_file"; then
            echo "$candidate_service"
        fi
    done
}

collect_deployable_module_rows() {
    local raw_rows=()
    while IFS= read -r row; do
        [ -n "$row" ] && raw_rows+=("$row")
    done < <(collect_deployable_module_rows_unsorted)

    local all_services=" "
    local row
    for row in "${raw_rows[@]}"; do
        all_services+="$(row_service_name "$row") "
    done

    local remaining=("${raw_rows[@]}")
    local emitted_rows=()
    local emitted_services=" "

    while [ ${#remaining[@]} -gt 0 ]; do
        local next_remaining=()
        local progressed=false

        for row in "${remaining[@]}"; do
            local ready=true
            local dep
            while IFS= read -r dep; do
                [ -z "$dep" ] && continue
                if [[ "$all_services" == *" $dep "* ]] && [[ "$emitted_services" != *" $dep "* ]]; then
                    ready=false
                    break
                fi
            done < <(row_runtime_dependencies "$row" "${raw_rows[@]}")

            if [ "$ready" = true ]; then
                emitted_rows+=("$row")
                emitted_services+="$(row_service_name "$row") "
                progressed=true
            else
                next_remaining+=("$row")
            fi
        done

        if [ "$progressed" = false ]; then
            if [ ${#next_remaining[@]} -gt 0 ]; then
                emitted_rows+=("${next_remaining[@]}")
            fi
            break
        fi

        if [ ${#next_remaining[@]} -gt 0 ]; then
            remaining=("${next_remaining[@]}")
        else
            break
        fi
    done

    local order=0
    for row in "${emitted_rows[@]}"; do
        order=$((order + 1))
        printf '%s\t%s\t%s\t%s\n' "$order" "$(row_module_path "$row")" "$(row_service_name "$row")" "$(echo "$row" | awk -F '\t' '{print $4}')"
    done
}

# 预览构建命令
perform_dry_run() {
    PREVIEW_MODE=true
    setup_build_environment true
    local maven_command
    maven_command=$(build_maven_command)

    # 显示配置
    echo "构建配置:"
    echo "  Maven Profile: $MAVEN_PROFILE"
    echo "  目标模块: ${TARGET_MODULE:-"所有模块"}"
    echo "  离线模式: $OFFLINE_MODE"
    echo "  清理构建: $CLEAN_BUILD"
    echo "  跳过测试: $SKIP_TESTS"
    echo "  并行线程: $PARALLEL_THREADS"
    echo "  详细输出: $VERBOSE_MODE"
    echo

    echo "将要执行的命令:"
    echo "  $maven_command"
    echo

    if [ -n "$TARGET_MODULE" ]; then
        echo "匹配的模块:"
        local matched
        matched=$(find_matching_modules "$TARGET_MODULE")
        if [ -n "$matched" ]; then
            echo "$matched" | while read -r module; do
                echo "  - $module"
            done
        else
            echo "(无) 将构建全部模块"
        fi
    fi
}

# 检查 Java 版本
check_java_version() {
    log_debug "检查 Java 环境..."
    local java_command=java
    if [ -n "${JAVA_HOME:-}" ]; then java_command="$JAVA_HOME/bin/java"; fi
    if ! command -v "$java_command" >/dev/null 2>&1; then
        die "未检测到 Java 运行时环境。请确保 Java 已正确安装并配置 PATH。"
    fi

    if ! "$java_command" -version >/dev/null 2>&1; then
        die "未检测到有效的 Java 运行时环境 (或仅存在 macOS 默认存根)。请确保 JDK 已正确安装并配置 PATH。"
    fi

    local current_raw
    current_raw=$("$java_command" -version 2>&1 | grep -E "(openjdk version|java version)" | awk -F'"' '{print $2}' | head -1 || true)

    local current_version
    current_version=$(echo "$current_raw" | awk -F. '{ if ($1 == "1") print $2; else print $1 }')
    BUILD_JAVA_VERSION="$current_raw"

    local required_version=""
    local required_version_property=""
    if [ -f "$PROJECT_ROOT_DIR/pom.xml" ]; then
        # 同时支持 Spring Boot 常用的 java.version 和 Maven 编译属性。
        # 不使用 grep 管道：未匹配时 grep 返回 1，在 pipefail + set -e 下
        # 会让打包在真正执行 Maven 前异常退出。
        required_version=$(awk '
            /<java.version>/ {
                value=$0
                sub(/.*<java.version>/, "", value)
                sub(/<\/java.version>.*/, "", value)
                print value
                exit
            }
        ' "$PROJECT_ROOT_DIR/pom.xml")
        if [ -n "$required_version" ]; then
            required_version_property="java.version"
        fi
        if [ -z "$required_version" ]; then
            required_version=$(awk '
                /<maven.compiler.source>/ {
                    value=$0
                    sub(/.*<maven.compiler.source>/, "", value)
                    sub(/<\/maven.compiler.source>.*/, "", value)
                    print value
                    exit
                }
            ' "$PROJECT_ROOT_DIR/pom.xml")
            if [ -n "$required_version" ]; then
                required_version_property="maven.compiler.source"
            fi
        fi
    fi

    if [ -z "${current_version}" ]; then
        die "无法检测 Java 版本"
    fi

    required_version=$(printf '%s' "$required_version" | awk -F. '{if ($1=="1") print $2; else print $1}')
    if [[ -n "$required_version" && ! "$required_version" =~ ^[0-9]+$ ]]; then
        log_warn "POM Java 版本需要 Maven 解析，交由构建器校验"
        required_version=""
    fi
    if [ -n "${required_version}" ] && [ "${current_version}" -lt "${required_version}" ]; then
        die "Java 版本不匹配: 当前 ${current_version}，需要 ${required_version} 或更高版本"
    fi

    if [ -n "$required_version" ]; then
        log_debug "Java 版本检查通过: 当前 ${current_version}，POM ${required_version_property}=${required_version}"
    else
        # POM 未声明 Java 版本时，以系统 java -version 检测结果作为默认版本。
        log_debug "POM 未声明 java.version 或 maven.compiler.source，使用系统默认 Java 版本: ${current_version}"
    fi

    # 显示 Java 环境信息
    if [[ "$VERBOSE_MODE" == true ]]; then
        log_debug "JAVA_HOME: ${JAVA_HOME:-"未设置"}"
        log_debug "Java 路径: $(command -v "$java_command")"
    fi
}

# 获取操作系统类型
get_os_type() {
    case "$(uname -s)" in
        Darwin) echo 'macos' ;;
        Linux) echo 'linux' ;;
        CYGWIN*|MINGW*|MSYS*) echo 'windows' ;;
        *) echo 'unknown' ;;
    esac
}

is_mvnd_usable() {
    local mvnd_bin=$1
    local probe_log probe_pid probe_status=1
    probe_log=$(mktemp)
    "$mvnd_bin" --version >"$probe_log" 2>&1 &
    probe_pid=$!
    for _probe_wait in {1..5}; do
        kill -0 "$probe_pid" 2>/dev/null || break
        sleep 1
    done
    if kill -0 "$probe_pid" 2>/dev/null; then
        kill -TERM "$probe_pid" 2>/dev/null || true
        sleep 0.2
        kill -KILL "$probe_pid" 2>/dev/null || true
        wait "$probe_pid" 2>/dev/null || true
        probe_status=124
        log_warn "mvnd 版本检测超过 5 秒，停止等待并回退"
    else
        if wait "$probe_pid"; then probe_status=0; else probe_status=$?; fi
    fi
    if [ "$probe_status" -ne 0 ]; then
        log_warn "mvnd 不可用（退出码: $probe_status 或检测超时），诊断日志: $probe_log"
    else
        rm -f "$probe_log"
    fi
    return "$probe_status"
}

# 检查和安装 mvnd
setup_maven_daemon() {
    log_debug "配置 Maven 构建工具..."
    # run.sh 已选择并验证工具路径；不重复探测 mvnd，不重新选择另一套工具。
    if [ -n "${MAVEN_COMMAND:-}" ] && [ "$MAVEN_COMMAND" != auto ]; then
        BUILD_COMMAND=$(command -v "$MAVEN_COMMAND" 2>/dev/null || true)
        [ -n "$BUILD_COMMAND" ] && [ -x "$BUILD_COMMAND" ] || die "MAVEN_COMMAND 不可执行"
        return 0
    fi
    # 优先探测已安装的 mvnd；显式 Maven 选择已在上方处理。
    local candidate global_mvnd seen='|'
    local candidates=("$MVND_DIR/bin/mvnd")
    global_mvnd=$(command -v mvnd 2>/dev/null || true)
    [ -z "$global_mvnd" ] || candidates+=("$global_mvnd")
    [ -z "${MVND_HOME:-}" ] || candidates+=("$MVND_HOME/bin/mvnd")
    for candidate in "${candidates[@]}"; do
        [ -x "$candidate" ] || continue
        [[ "$seen" != *"|$candidate|"* ]] || continue
        seen="$seen$candidate|"
        if is_mvnd_usable "$candidate"; then
            BUILD_COMMAND="$candidate"
            log_debug "使用 mvnd: $BUILD_COMMAND"
            return 0
        fi
    done

    # Maven 可用时不自动安装 mvnd，避免默认打包触发额外下载；显式 USE_MVND=true 时才尝试安装。
    if [[ "${USE_MVND:-false}" == "true" && "$PREVIEW_MODE" != true ]] && [ -f "$MVND_INSTALL_SCRIPT" ]; then
        log_info "尝试安装 mvnd..."
        if bash "$MVND_INSTALL_SCRIPT" --dir "$MVND_DIR" --skip-shell-config --non-interactive; then
            # 重新检查
            if [ -x "$MVND_DIR/bin/mvnd" ] && is_mvnd_usable "$MVND_DIR/bin/mvnd"; then
                BUILD_COMMAND="$MVND_DIR/bin/mvnd"
                return 0
            elif command -v mvnd >/dev/null 2>&1 && is_mvnd_usable "mvnd"; then
                BUILD_COMMAND="mvnd"
                log_info "mvnd 安装成功"
                return 0
            fi
        fi
    fi

    # 回退到 Maven
    if command -v mvn >/dev/null 2>&1; then
        BUILD_COMMAND="mvn"
        log_debug "使用 Maven: $(which mvn)"
        return 0
    fi

    # 终端 PATH 可能只导出了 MAVEN_HOME 而未把 bin 加入 PATH。
    if [ -n "${MAVEN_HOME:-}" ] && [ -x "$MAVEN_HOME/bin/mvn" ]; then
        BUILD_COMMAND="$MAVEN_HOME/bin/mvn"
        log_debug "使用 MAVEN_HOME Maven: $BUILD_COMMAND"
        return 0
    fi

    die "未找到 Maven 或 mvnd，请先安装"
}

# 检查 assembly plugin
has_assembly_plugin() {
    local pom_file=$1
    if [ ! -f "$pom_file" ]; then
        return 1
    fi
    grep -q "<artifactId>maven-assembly-plugin</artifactId>" "$pom_file"
}

# 检查插件
has_spring_boot_plugin() {
    local pom_file=$1
    if [ ! -f "$pom_file" ]; then
        return 1
    fi
    grep -q "<artifactId>spring-boot-maven-plugin</artifactId>" "$pom_file"
}

has_main_class_config() {
    local pom_file=$1
    if [ ! -f "$pom_file" ]; then
        return 1
    fi
    grep -q "<mainClass>" "$pom_file"
}

has_application_entrypoint() {
    local module_dir=$1
    if [ ! -d "$module_dir/src/main/java" ]; then
        return 1
    fi
    find "$module_dir/src/main/java" -type f -name "*Application.java" -print -quit | grep -q .
}

is_deployable_module() {
    local module_dir=$1
    local pom_file="$module_dir/pom.xml"
    if [ ! -f "$pom_file" ]; then
        return 1
    fi
    # 父 POM 的插件管理也可能声明 assembly；聚合模块本身不发布为服务。
    if [ "$(awk -v RS='<' -F'>' '$1=="packaging" {gsub(/[[:space:]]/, "", $2); print $2; exit}' "$pom_file")" = pom ]; then
        return 1
    fi
    if has_assembly_plugin "$pom_file"; then
        return 0
    fi
    if ! has_main_class_config "$pom_file" && ! has_spring_boot_plugin "$pom_file"; then
        return 1
    fi
    has_application_entrypoint "$module_dir"
}

# 变更集合包含公共库模块时必须 install：服务进程可能在另一个 reactor 之外
# 解析 ~/.m2 里的公共库 jar，只跑 package 会让服务继续用旧版本。
build_set_requires_install() {
    local modules_csv=$1
    local module_path
    local module_items=()
    IFS=',' read -ra module_items <<< "$modules_csv"
    for module_path in "${module_items[@]}"; do
        [ -z "$module_path" ] && continue
        if ! is_deployable_module "$PROJECT_ROOT_DIR/$module_path"; then
            return 0
        fi
    done
    return 1
}

# 项目是否存在公共（不可部署）模块：全量构建时若存在，必须 install 才能让
# 本地仓库（~/.m2）具备公共模块 jar，否则服务进程（spring-boot:run）解析不到。
project_has_common_modules() {
    local module_name
    local temp_file
    temp_file=$(mktemp)
    extract_modules_from_pom "$PROJECT_ROOT_DIR/pom.xml" "$temp_file"
    while IFS= read -r module_name; do
        [ -z "$module_name" ] && continue
        [ -d "$PROJECT_ROOT_DIR/$module_name/src" ] || continue
        if ! is_deployable_module "$PROJECT_ROOT_DIR/$module_name"; then
            rm -f "$temp_file"
            return 0
        fi
    done < "$temp_file"
    rm -f "$temp_file"
    return 1
}

get_artifact_id_from_pom() {
    awk 'BEGIN {RS="<"; FS=">"} $1=="parent" {parent=1} $1=="/parent" {parent=0; next} !parent && $1=="artifactId" {print $2; exit}' "$1"
}

# 读取 pom 的 <name>（Reactor Summary 显示的模块名）。未显式声明时 Maven 默认 name=artifactId。
get_name_from_pom() {
    local pom_file=$1
    local name
    name=$(awk '
        /<parent>/ { in_parent=1 }
        /<\/parent>/ { in_parent=0; next }
        !in_parent && match($0, /<name>[^<]+<\/name>/) {
            value=$0
            sub(/.*<name>/, "", value)
            sub(/<\/name>.*/, "", value)
            print value
            exit
        }
    ' "$pom_file")
    if [ -z "$name" ]; then
        get_artifact_id_from_pom "$pom_file"
    else
        echo "$name"
    fi
}

# 查找所有包含模块定义的 pom.xml 文件
find_pom_files_with_modules() {
    collect_reactor_pom_files "$PROJECT_ROOT_DIR/pom.xml" "$1"
    eval "log_debug \"找到所有包含 <module> 的 pom.xml 文件数量: \${#${1}[@]}\""
}

# 处理单个模块的完全匹配
match_module_exact() {
    local module_pattern=$1
    eval "local -a pom_files_ref=(\"\${${2}[@]:-}\")"
    local matched_modules_ref_name=$3
    local found=false
    local temp_file=$(mktemp)

    for pom_file in "${pom_files_ref[@]}"; do
        local module_dir=$(dirname "$pom_file")
        local relative_path=""
        if [ "$module_dir" != "$PROJECT_ROOT_DIR" ]; then
            relative_path="${module_dir#"$PROJECT_ROOT_DIR"/}"
        fi
        
        extract_modules_from_pom "$pom_file" "$temp_file"
        while IFS= read -r module_name; do
            if [[ "$module_name" == "$module_pattern" ]]; then
                local full_module_path
                if [ -z "$relative_path" ]; then
                    full_module_path="$module_name"
                else
                    full_module_path="$relative_path/$module_name"
                fi
                eval "${matched_modules_ref_name}+=(\"\$full_module_path\")"
                found=true
                log_debug "完全匹配到模块: '$module_name'，完整路径: '$full_module_path'"
            fi
        done < "$temp_file"
    done

    rm -f "$temp_file"

    if [[ "$found" == true ]]; then
        return 0  # 成功匹配
    else
        return 1  # 未匹配
    fi
}

# 处理单个模块的模糊匹配
match_module_fuzzy() {
    local module_pattern=$1
    eval "local -a pom_files_ref=(\"\${${2}[@]:-}\")"
    local matched_modules_ref_name=$3

    log_debug "未完全匹配到 '$module_pattern'，尝试模糊匹配..."
    local found=false
    local temp_file=$(mktemp)

    for pom_file in "${pom_files_ref[@]}"; do
        local module_dir=$(dirname "$pom_file")
        local relative_path=""
        if [ "$module_dir" != "$PROJECT_ROOT_DIR" ]; then
            relative_path="${module_dir#"$PROJECT_ROOT_DIR"/}"
        fi
        
        extract_modules_from_pom "$pom_file" "$temp_file"
        while IFS= read -r module_name; do
            # 检查模块名是否包含用户输入的模式（如 service-api 包含 api）
            if [[ "$module_name" == *"$module_pattern"* ]]; then
                local full_module_path
                if [ -z "$relative_path" ]; then
                    full_module_path="$module_name"
                else
                    full_module_path="$relative_path/$module_name"
                fi
                eval "${matched_modules_ref_name}+=(\"\$full_module_path\")"
                log_debug "模块名包含模式匹配到: '$module_name'，完整路径: '$full_module_path'"
                found=true
            # 或者检查完整路径是否包含用户输入的模式（如 services/example/service-api 包含 service-api）
            else
                local full_module_path
                if [ -z "$relative_path" ]; then
                    full_module_path="$module_name"
                else
                    full_module_path="$relative_path/$module_name"
                fi
                if [[ "$full_module_path" == *"$module_pattern"* ]]; then
                    eval "${matched_modules_ref_name}+=(\"\$full_module_path\")"
                    log_debug "完整路径包含模式匹配到: '$module_name'，完整路径: '$full_module_path'"
                    found=true
                fi
            fi
        done < "$temp_file"
    done

    rm -f "$temp_file"

    if [[ "$found" == true ]]; then
        return 0  # 成功匹配
    else
        return 1  # 未匹配
    fi
}

# 查找匹配的模块（支持模糊匹配模块名）
expand_selected_module_path() {
    local relative="$1" visited="${2:-}" absolute child children
    absolute=$(cd "$PROJECT_ROOT_DIR/$relative" && pwd -P) || return 1
    [[ "$visited" != *"|$absolute|"* ]] || { log_error '模块声明存在循环'; return 1; }
    printf '%s\n' "$relative"
    children=$(extract_modules_from_pom "$absolute/pom.xml" /dev/stdout) || return 1
    while IFS= read -r child; do
        [ -n "$child" ] || continue
        [ -f "$absolute/$child/pom.xml" ] || { log_error "模块 POM 不存在: $relative/$child"; return 1; }
        expand_selected_module_path "$relative/$child" "$visited|$absolute|" || return 1
    done <<< "$children"
}

find_matching_modules() {
    local target_modules="$1"
    log_debug "进入 find_matching_modules 函数，目标模块: $target_modules"

    # 1. 判断模块参数是否为空
    if [ -z "$target_modules" ]; then
        log_debug "目标模块参数为空，返回空字符串。"
        return 0  # 无模块参数，直接返回
    fi

    # 2. 处理逗号分隔的模块列表
    IFS=',' read -ra MODULE_ARRAY <<< "$target_modules"
    local matched_modules=()
    log_debug "待匹配的模块模式: ${MODULE_ARRAY[*]}"

    # 3. 获取所有包含 <module> 的 pom.xml 文件（绝对路径）
    local all_pom_files=()
    find_pom_files_with_modules all_pom_files

    # 4. 遍历每个模块名进行匹配
    for module_pattern in "${MODULE_ARRAY[@]}"; do
        module_pattern=$(echo "$module_pattern" | tr -d ' ')
        # 验证模块名不为空
        if [ -z "$module_pattern" ]; then
            log_warn "跳过空模块名"
            continue
        fi
        log_debug "正在处理模块模式: '$module_pattern'"
    
        # 先尝试完全匹配模块名
        if match_module_exact "$module_pattern" all_pom_files matched_modules; then
            continue
        fi
    
        # 若未找到完全匹配，再启用模糊匹配
        if ! match_module_fuzzy "$module_pattern" all_pom_files matched_modules; then
            log_error "⚠️ 未找到模块: $module_pattern"
            log_error "   可使用 --list-modules 查看所有可用模块"
            die "模块匹配失败"
        fi
    done

    # -pl 仅选聚合 POM 不会构建其子模块，必须显式展开声明的 reactor。
    local expanded module
    expanded=$(for module in "${matched_modules[@]}"; do expand_selected_module_path "$module" || exit 1; done) || return 1
    local joined_modules
    joined_modules=$(printf '%s\n' "$expanded" | awk 'NF && !seen[$0]++' | paste -sd ',' -)
    log_debug "最终匹配到的去重模块列表: '$joined_modules'"

    # 7. 输出结果（可用于 mvn -pl 参数）
    echo "$joined_modules"
}

# 构建 Maven 命令
build_maven_command() {
    local maven_args=()

    # 模块选择需要先于 goal 判定：公共库模块参与构建时只能用 install 刷新本地仓库。
    local modules_to_build=""
    if [ -n "$TARGET_MODULE" ]; then
        modules_to_build=$(find_matching_modules "$TARGET_MODULE") || return 1
        [ -n "$modules_to_build" ] || { log_error '所选模块为空'; return 1; }
    else
        # 动态变更模块检测：仅当未显式指定模块时启用。
        # detect_changed_modules 幂等，可安全调用；结果为全局 DYNAMIC_CHANGED_MODULES。
        detect_changed_modules
        if [ "${#DYNAMIC_CHANGED_MODULES[@]}" -gt 0 ]; then
            modules_to_build=$(IFS=,; echo "${DYNAMIC_CHANGED_MODULES[*]}")
            log_debug "检测到变更模块，增量构建: $modules_to_build"
        else
            # 首次运行或无变更：detect_changed_modules 返回 1 表示首次（全量），
            # 返回 0 表示无变更。无变更时 build_maven_command 仍生成全量命令，
            # 由 execute_build 根据 DYNAMIC_CHANGES_SKIP_BUILD 决定是否实际执行。
            if [ "${DYNAMIC_CHANGES_RESULT:-0}" = "0" ]; then
                log_debug "无变更模块，由 execute_build 决定是否跳过构建"
            fi
        fi
    fi

    # 基础命令
    if [[ "$CLEAN_BUILD" == true ]]; then
        maven_args+=("clean")
    fi
    if [[ "$INSTALL_MODE" == true ]]; then
        maven_args+=("install")
        log_debug "显式指定 --install"
    elif [ -n "$modules_to_build" ] && build_set_requires_install "$modules_to_build"; then
        maven_args+=("install")
        log_debug "构建集合包含公共库模块，改用 install 刷新本地仓库"
    elif [ -z "$modules_to_build" ] && project_has_common_modules; then
        # 全量构建（未指定模块/无变更检测的首次）且项目含公共模块：
        # 必须 install 才能让本地仓库具备公共模块 jar，供 spring-boot:run 等服务进程解析。
        maven_args+=("install")
        log_debug "全量构建且项目含公共模块，改用 install 确保本地仓库就绪"
    else
        maven_args+=("package")
    fi
    maven_args+=("-B" "-ntp")

    # 跳过测试
    if [[ "$SKIP_TESTS" == true ]]; then
        maven_args+=("-Dmaven.test.skip=true")
    fi

    # CI/本地打包通常不应改写 .flattened-pom.xml；发布流程需要执行 flatten 时可设置 FLATTEN_SKIP=false。
    if [[ "$FLATTEN_SKIP" == true ]]; then
        maven_args+=("-Dflatten.skip=true")
    fi

    # 并行构建参数
    # mvn 使用 -T 参数，mvnd 使用 --threads 参数
    if [ -n "$PARALLEL_THREADS" ]; then
        if [[ "$BUILD_COMMAND" == *"mvnd"* ]]; then
            maven_args+=("--threads" "$PARALLEL_THREADS")
        elif [[ "$BUILD_COMMAND" == *"mvn"* ]]; then
            maven_args+=("-T" "$PARALLEL_THREADS")
        fi
    fi

    # Maven profile (总是添加，除非是默认的dev profile)
    if [ "$MAVEN_PROFILE" != "$DEFAULT_MAVEN_PROFILE" ]; then
        maven_args+=("-P$MAVEN_PROFILE")
    fi

    # 离线模式
    if [[ "$OFFLINE_MODE" == true ]]; then
        maven_args+=("--offline")
    fi

    # 模块选择
    if [ -n "$modules_to_build" ]; then
        maven_args+=("-pl" "$modules_to_build" "-am")
    elif [ -n "$TARGET_MODULE" ]; then
        log_warn "构建全部模块"
    fi

    if [ -n "$MAVEN_SETTINGS" ]; then
        [ -f "$MAVEN_SETTINGS" ] || die 'Maven settings 文件不存在'
        maven_args+=("--settings" "$MAVEN_SETTINGS")
    fi
    if [ -n "${MAVEN_GLOBAL_SETTINGS:-}" ]; then
        [ -f "$MAVEN_GLOBAL_SETTINGS" ] || die 'Maven global settings 文件不存在'
        maven_args+=("--global-settings" "$MAVEN_GLOBAL_SETTINGS")
    fi
    if [ -n "$MAVEN_EXTRA_PROFILES" ]; then maven_args+=("-P$MAVEN_EXTRA_PROFILES"); fi

    MAVEN_BUILD_ARGS=("${maven_args[@]}")
    printf '%q ' "$BUILD_COMMAND" "${maven_args[@]}"
    printf '\n'
}

# 设置构建环境
setup_build_environment() {
    local quiet_config="${1:-false}"

    # 检查项目根目录
    if [ ! -f "$PROJECT_ROOT_DIR/pom.xml" ]; then
        die "未找到根 pom.xml 文件: $PROJECT_ROOT_DIR/pom.xml"
    fi
    if [ -n "$MAVEN_SETTINGS" ]; then
        [ -f "$MAVEN_SETTINGS" ] || die 'Maven settings 文件不存在'
        MAVEN_SETTINGS="$(cd "$(dirname "$MAVEN_SETTINGS")" && pwd -P)/$(basename "$MAVEN_SETTINGS")"
    fi
    if [ -n "${MAVEN_GLOBAL_SETTINGS:-}" ]; then
        [ -f "$MAVEN_GLOBAL_SETTINGS" ] || die 'Maven global settings 文件不存在'
        export MAVEN_GLOBAL_SETTINGS="$(cd "$(dirname "$MAVEN_GLOBAL_SETTINGS")" && pwd -P)/$(basename "$MAVEN_GLOBAL_SETTINGS")"
    fi
    # 检查 Java 环境
    check_java_version
    # 配置 Maven 工具
    setup_maven_daemon
    # 重新获取CPU核心数以确保准确性
    cpu_cores=$(get_cpu_cores)
	# 计算推荐线程数：1C 是最安全的选择，避免OOM
    # 设置 Maven 环境变量
    export MAVEN_OPTS="${MAVEN_OPTS:-"-Xmx2048m"}"

    log_debug "构建工具: $BUILD_COMMAND"
    log_debug "目标模块: ${TARGET_MODULE:-"所有模块"}"
    log_debug "离线模式: $OFFLINE_MODE"
    log_debug "并行线程: $PARALLEL_THREADS"
}

# 显示构建失败摘要
print_build_failure_excerpt() {
    local log_file=$1

    log_error "=== 构建错误摘要 ==="
    if grep -E "^\[ERROR\]|Exception in thread|BUILD FAILURE|Failed to execute goal|Compilation failure|Could not resolve|Could not transfer|Non-resolvable|No tests matching pattern" "$log_file" >/dev/null 2>&1; then
        grep -E "^\[ERROR\]|Exception in thread|BUILD FAILURE|Failed to execute goal|Compilation failure|Could not resolve|Could not transfer|Non-resolvable|No tests matching pattern" "$log_file" \
            | tail -n 80 >&2 || true
    else
        log_error "未匹配到标准错误行，输出日志末尾:"
        tail -n 80 "$log_file" >&2 || true
    fi
}

print_reactor_summary() {
    local log_file=$1
    local root_artifact
    root_artifact=$(get_artifact_id_from_pom "$PROJECT_ROOT_DIR/pom.xml")

    if [ ! -f "$log_file" ]; then
        return 0
    fi

    local summary
    summary=$(awk '
        /Reactor Summary/ { in_summary=1; next }
        in_summary && /BUILD (SUCCESS|FAILURE)/ { exit }
        in_summary && /^\[INFO\] -+$/ { next }
        in_summary && /^\[INFO\] $/ { next }
        in_summary && /^\[INFO\]/ {
            line=$0
            sub(/^\[INFO\] /, "", line)
            if (match(line, /(SUCCESS|FAILURE|SKIPPED)[[:space:]]+\[[^]]+\][[:space:]]*$/)) {
                status=substr(line, RSTART, RLENGTH)
                name=substr(line, 1, RSTART - 1)
                gsub(/[ .]+$/, "", name)
                gsub(/[[:space:]]+/, " ", status)
                if (name == root_artifact) {
                    print name ": " status
                } else {
                    print "  - " name ": " status
                }
            }
        }
    ' root_artifact="$root_artifact" "$log_file")

    if [ -n "$summary" ]; then
        log_info "模块结果:"
        echo "$summary"
    fi
}

# 构建计划只读检测；成功构建和制品校验后才提交快照。
detect_changed_modules() {
    [ "$DYNAMIC_CHANGES_DETECTED" != true ] || return 0
    DYNAMIC_CHANGES_DETECTED=true
    DYNAMIC_CHANGED_MODULES=()
    DYNAMIC_CHANGES_RESULT=1
    # 无 Python 时仍可构建，只禁用增量跳过，避免引入自动安装行为。
    command -v python3 >/dev/null 2>&1 || return 0
    local plan rest mode module
    plan=$(python3 - "$PROJECT_ROOT_DIR" "$HOME" "$MAVEN_PROFILE" "$BUILD_COMMAND" "$BUILD_JAVA_VERSION" "$SKIP_TESTS" "$FLATTEN_SKIP" "$INSTALL_MODE" "$LOCAL_RUN" "$OFFLINE_MODE" "$MAVEN_SETTINGS" "$MAVEN_EXTRA_PROFILES" "$CHANGE_BASE" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import xml.etree.ElementTree as ET

root = Path(sys.argv[1]).resolve()
home = Path(sys.argv[2]).resolve()
context = list(sys.argv[3:13]) + [os.environ.get('MAVEN_OPTS', '')]
change_base = sys.argv[13]
digest = lambda data: hashlib.sha256(data).hexdigest()
models = {}
def read_pom(folder):
    path = folder / 'pom.xml'
    if not path.is_file() or folder in models:
        return
    tree = ET.parse(path).getroot()
    for item in tree.iter():
        item.tag = item.tag.split('}')[-1]
    models[folder] = tree
    for item in tree.findall('./modules/module'):
        read_pom((folder / (item.text or '')).resolve())
def fingerprint(paths):
    result = hashlib.sha256()
    for path in sorted(set(paths)):
        if path.is_file():
            result.update(str(path.relative_to(root)).encode())
            result.update(b'\0' + path.read_bytes() + b'\0')
    return result.hexdigest()
try:
    read_pom(root)
    if not models:
        raise ValueError('no reactor')
    if any(tree.findall('./profiles/profile/modules/module') for tree in models.values()):
        # 活跃 profile 由 Maven 决定；无法完整建模时不跳过构建。
        raise ValueError('profile-specific reactor')
    config = [folder / 'pom.xml' for folder in models]
    for name in ('.mvn', 'settings.xml', 'package.sh', 'start.sh', 'stop.sh', 'status.sh', 'skywalking-agent.sh', 'scripts/java-app'):
        path = root / name
        config.extend(path.rglob('*') if path.is_dir() else [path])
    signature = digest((json.dumps(context) + fingerprint(config)).encode())
    if sys.argv[11] and Path(sys.argv[11]).is_file():
        signature = digest((signature + digest(Path(sys.argv[11]).read_bytes())).encode())
    for path in (home / '.m2/settings.xml', home / '.m2/toolchains.xml', Path(os.environ.get('MAVEN_GLOBAL_SETTINGS', '/nonexistent'))):
        if path.is_file():
            signature = digest((signature + str(path) + digest(path.read_bytes())).encode())
    tool = Path(sys.argv[4])
    if tool.is_file():
        signature = digest((signature + str(tool.stat().st_mtime_ns) + str(tool.stat().st_size)).encode())
    modules = {}
    ids = {}
    dependencies = {}
    missing = set()
    for folder, tree in models.items():
        if tree.findall('./modules/module') or tree.findtext('packaging', 'jar') == 'pom':
            continue
        name = str(folder.relative_to(root))
        ids[tree.findtext('artifactId', folder.name)] = name
        dependencies[name] = {item.text for item in tree.findall('./dependencies/dependency/artifactId')}
        sources = list((folder / 'src').rglob('*')) + [folder / 'pom.xml']
        modules[name] = fingerprint(sources)
        target = folder / 'target'
        artifacts = [p for pattern in ('*.jar', '*.war') for p in target.glob(pattern) if not p.name.endswith(('-sources.jar', '-javadoc.jar', '.original'))]
        if not artifacts or (sys.argv[9] == 'true' and not (target / 'classes').is_dir()):
            missing.add(name)
    snapshot = {'context': signature, 'modules': modules}
    key = digest(str(root).encode())
    state = home / '.cache/ops/java-build' / key / (digest(json.dumps(context).encode()) + '.json')
    previous = {}
    try:
        previous = json.loads(state.read_text())
    except (OSError, ValueError):
        pass
    changed = {name for name, value in modules.items() if previous.get('modules', {}).get(name) != value} | missing
    full = previous.get('context') != signature or set(previous.get('modules', {})) != set(modules)
    if change_base:
        try:
            if change_base.startswith('-'):
                raise ValueError('invalid base')
            paths = subprocess.check_output(['git', '-C', str(root), 'diff', '--name-only', '-z', change_base, 'HEAD', '--'], stderr=subprocess.DEVNULL).decode().split('\0')
            for path in filter(None, paths):
                owners = [name for name in modules if name == '.' or path.startswith(name + '/')]
                if not owners or path.endswith('pom.xml'):
                    full = True
                changed.update(owners)
        except (OSError, ValueError, subprocess.CalledProcessError):
            full = True
    while True:
        consumers = {name for name, deps in dependencies.items() if any(ids.get(dep) in changed for dep in deps)}
        expanded = changed | consumers
        if expanded == changed:
            break
        changed = expanded
    print(state)
    print(json.dumps(snapshot, sort_keys=True))
    print('all' if full else 'changed' if changed else 'unchanged')
    if not full:
        print('\n'.join(sorted(changed)))
except (OSError, ValueError, ET.ParseError):
    # 不能可靠判断时只回退全量构建，不写状态。
    print('\n\nall')
PY
) || return 0
    BUILD_STATE_FILE="${plan%%$'\n'*}"
    rest="${plan#*$'\n'}"
    BUILD_PENDING_SNAPSHOT="${rest%%$'\n'*}"
    rest="${rest#*$'\n'}"
    mode="${rest%%$'\n'*}"
    if [ "$mode" != all ]; then
        DYNAMIC_CHANGES_RESULT=0
        if [ "$mode" = changed ]; then
            while IFS= read -r module; do
                [ -z "$module" ] || DYNAMIC_CHANGED_MODULES+=("$module")
            done <<< "${rest#*$'\n'}"
        fi
    fi
    return 0
}

commit_build_snapshot() {
    [ "$BUILD_EXECUTED" = true ] && [ -z "$TARGET_MODULE" ] && [ -n "$BUILD_PENDING_SNAPSHOT" ] && [ -n "$BUILD_STATE_FILE" ] || return 0
    local state_dir temp
    state_dir=$(dirname "$BUILD_STATE_FILE")
    mkdir -p "$state_dir" || return 1
    temp=$(mktemp "$state_dir/.snapshot.XXXXXX") || return 1
    if ! printf '%s\n' "$BUILD_PENDING_SNAPSHOT" > "$temp" || ! mv "$temp" "$BUILD_STATE_FILE"; then
        rm -f "$temp"; return 1
    fi
}

# 执行构建
execute_build() {
    [[ "$BUILD_PROGRESS_INTERVAL_SECONDS" =~ ^[1-9][0-9]*$ ]] || die "BUILD_PROGRESS_INTERVAL_SECONDS 必须为正整数"
    # 检测 IDE(Eclipse 编译器)写入 target/classes 的损坏 class：
    # jdt.ls 编译失败时会生成内嵌 "Unresolved compilation problems" 的 class，
    # Maven 增量编译判定其比源码新而跳过重编，坏 class 会被打进 ~/.m2 的 jar，
    # 运行时抛 java.lang.Error 导致应用加载失败。发现即强制 clean 全量重编。
    local bad_class
    bad_class=$(grep -rl "Unresolved compilation" --include="*.class" "$PROJECT_ROOT_DIR"/*/target/classes 2>/dev/null | head -1)
    if [ -n "$bad_class" ]; then
        CLEAN_BUILD=true
        log_warn "检测到损坏 class: ${bad_class}，强制 clean 全量重编"
    fi

    # 动态变更检测先行：detect_changed_modules 幂等，此处首次调用会真正检测。
    # build_maven_command 内部也会调用（幂等），但这里先调用以便提前判断是否跳过。
    if [ -z "$TARGET_MODULE" ]; then detect_changed_modules; fi
    if [ "$BUILD_FORCE" = true ]; then DYNAMIC_CHANGES_RESULT=1; DYNAMIC_CHANGED_MODULES=(); fi

    # 无变更模块（DYNAMIC_CHANGES_RESULT=0 且数组空）→ 跳过 Maven 构建，直接复用现有产物。
    # 首次运行（DYNAMIC_CHANGES_RESULT=1）或变更模块存在时正常构建。
    if [ -z "$TARGET_MODULE" ] && [ "$INSTALL_MODE" != true ] && [ -z "$bad_class" ] && [ "${DYNAMIC_CHANGES_RESULT:-0}" = "0" ] && [ "${#DYNAMIC_CHANGED_MODULES[@]}" -eq 0 ]; then
        log_info "源码无变更模块，跳过 Maven 构建，继续打包"
        return 0
    fi

    local maven_command
    # 在当前 shell 组装参数数组，避免路径含空格时字符串拆分破坏命令。
    local build_log_dir="${LOG_HOME:-$PROJECT_ROOT_DIR/logs}"
    mkdir -p "$build_log_dir"
    build_log_dir=$(cd "$build_log_dir" && pwd -P) || die '无法解析构建日志目录'
    BUILD_LOG_FILE=$(mktemp "$build_log_dir/build-$(date +%Y%m%d-%H%M%S)-XXXXXX")
    build_maven_command > "$BUILD_LOG_FILE"
    maven_command=$(head -n 1 "$BUILD_LOG_FILE")
    log_debug "开始构建: $maven_command"
    log_debug "完整构建日志: $BUILD_LOG_FILE"

    # 切换到项目根目录
    cd "$PROJECT_ROOT_DIR" || die "无法切换到项目目录: $PROJECT_ROOT_DIR"

    # 持久保存日志；正常输出只打印进度，失败时可直接查看完整文件。
    log_debug "构建日志将保存在: $BUILD_LOG_FILE"

    local build_start_time
    build_start_time=$(date +%s)
    local maven_exit_code

    CMD_ARRAY=("$BUILD_COMMAND" "${MAVEN_BUILD_ARGS[@]}")
    set +e
    if [[ "$VERBOSE_MODE" == true ]]; then
        "${CMD_ARRAY[@]}" 2>&1 | tee -a "$BUILD_LOG_FILE"
        maven_exit_code=${PIPESTATUS[0]}
    else
        "${CMD_ARRAY[@]}" >> "$BUILD_LOG_FILE" 2>&1 &
        BUILD_PID=$!
        (
            # 每秒检查存活，但默认每 30 秒才提示；不让长 sleep 延迟日志管道回收。
            progress_ticks=0
            while sleep 1; do
                kill -0 "$BUILD_PID" 2>/dev/null || exit 0
                progress_ticks=$((progress_ticks + 1))
                if [ "$progress_ticks" -ge "$BUILD_PROGRESS_INTERVAL_SECONDS" ]; then
                    log_info "Maven 构建进行中，已耗时 $(($(date +%s) - build_start_time))s"
                    progress_ticks=0
                fi
            done
        ) &
        BUILD_PROGRESS_PID=$!
        wait "$BUILD_PID"
        maven_exit_code=$?
        BUILD_PID=""
        kill "$BUILD_PROGRESS_PID" 2>/dev/null || true
        wait "$BUILD_PROGRESS_PID" 2>/dev/null || true
        BUILD_PROGRESS_PID=""
    fi
    set -e

    local build_end_time
    build_end_time=$(date +%s)
    local build_duration=$((build_end_time - build_start_time))

    if [ $maven_exit_code -ne 0 ] || grep -q "Exception in thread" "$BUILD_LOG_FILE"; then
        if [ "$maven_exit_code" -eq 0 ]; then maven_exit_code=1; fi
        log_error "构建失败（退出码: ${maven_exit_code}，耗时: ${build_duration}s）"
        if [[ "$VERBOSE_MODE" != true ]]; then
            print_build_failure_excerpt "$BUILD_LOG_FILE"
        fi
        log_error "完整构建日志: $BUILD_LOG_FILE"
        FAILURE_REPORTED=true
        return "$maven_exit_code"
    fi

    if [[ "$VERBOSE_MODE" == true ]]; then
        print_reactor_summary "$BUILD_LOG_FILE"
    fi
    BUILD_EXECUTED=true
    log_info "构建成功（耗时: ${build_duration}s）"
    return 0
}

# 分析构建输出并更新依赖配置文件
analyze_build_output() {
    if [ -n "$TARGET_MODULE" ]; then
        log_debug "指定了模块构建，跳过依赖配置文件更新"
        return 0
    fi

    log_debug "分析构建输出并更新依赖配置文件..."
    
    # 跳过构建（复用产物）时无构建日志，直接跳过依赖分析，不打 WARN（预期行为）
    if [ "${BUILD_EXECUTED:-false}" != "true" ]; then
        log_debug "未执行 Maven 构建（跳过构建复用产物），跳过依赖分析"
        return 0
    fi

    if [ ! -f "${BUILD_LOG_FILE:-}" ]; then
        log_warn "找不到构建日志文件，跳过依赖分析"
        return 0
    fi

    # 从构建日志文件中提取构建顺序
    build_order=$(extract_build_order_from_log)

    if [ -n "$build_order" ]; then
        write_dependency_file "$build_order"
    else
        log_warn "未能提取构建顺序"
    fi
}

find_module_dir_by_artifact() {
    local target_artifact=$1
    local reactor_poms=()
    local parent_pom

    collect_reactor_pom_files "$PROJECT_ROOT_DIR/pom.xml" reactor_poms

    for parent_pom in "${reactor_poms[@]}"; do
        local parent_dir temp_file
        parent_dir=$(dirname "$parent_pom")
        temp_file=$(mktemp)
        extract_modules_from_pom "$parent_pom" "$temp_file"

        while IFS= read -r module_name; do
            local child_pom="${parent_dir}/${module_name}/pom.xml"
            if [ -f "$child_pom" ]; then
                local artifact_id
                artifact_id=$(get_artifact_id_from_pom "$child_pom")
                if [ "$artifact_id" = "$target_artifact" ]; then
                    rm -f "$temp_file"
                    dirname "$child_pom"
                    return 0
                fi
            fi
        done < "$temp_file"

        rm -f "$temp_file"
    done

    return 1
}

collect_selected_deployable_module_rows() {
    if [ -z "$TARGET_MODULE" ]; then collect_deployable_module_rows; return; fi
    local selected module_path row prefix _order _service _helm
    selected=$(find_matching_modules "$TARGET_MODULE") || return 1
    [ -n "$selected" ] || { log_error "未匹配到模块: $TARGET_MODULE"; return 1; }
    selected="${selected//,/$'\n'}"
    while IFS= read -r row; do
        IFS=$'\t' read -r _order module_path _service _helm <<< "$row"
        while IFS= read -r prefix; do
            if [[ "$prefix" = . || "$module_path" = "$prefix" || "$module_path" = "$prefix/"* ]]; then
                printf '%s\n' "$row"
                break
            fi
        done <<< "$selected"
    done < <(collect_deployable_module_rows)
}

find_boot_jar_for_module() {
    local module_dir=$1
    local artifact_id=$2

    local properties="$module_dir/target/maven-archiver/pom.properties" version="" candidate
    if [ -f "$properties" ]; then
        version=$(sed -n 's/^version=//p' "$properties" | tr -d '\r' | head -n 1)
        if [ -n "$version" ] && [ -f "$module_dir/target/$artifact_id-$version.jar" ]; then
            printf '%s\n' "$module_dir/target/$artifact_id-$version.jar"
            return 0
        fi
    fi
    local candidates=()
    for candidate in "$module_dir/target/"*.jar; do
        [ -f "$candidate" ] || continue
        case "$(basename "$candidate")" in original-*|*-sources.jar|*-javadoc.jar|*-tests.jar) continue ;; esac
        candidates+=("$candidate")
    done
    if [ -n "$version" ] && command -v python3 >/dev/null 2>&1; then
        local confirmed
        confirmed=$(python3 - "$artifact_id" "$version" "${candidates[@]+"${candidates[@]}"}" <<'PY'
import sys, zipfile
matches = []
for path in sys.argv[3:]:
    try:
        with zipfile.ZipFile(path) as archive:
            for entry in archive.infolist():
                if not entry.filename.endswith('/pom.properties') or entry.file_size > 65536:
                    continue
                values = dict(line.split('=', 1) for line in archive.read(entry).decode('utf-8').splitlines() if '=' in line and not line.startswith('#'))
                if values.get('artifactId') == sys.argv[1] and values.get('version') == sys.argv[2]:
                    matches.append(path)
                    break
    except (OSError, ValueError, UnicodeError, zipfile.BadZipFile):
        pass
if len(matches) == 1:
    print(matches[0])
PY
) || return 1
        if [ -n "$confirmed" ]; then printf '%s\n' "$confirmed"; return 0; fi
    fi
    # 不猜版本或使用文件时间选择旧包；标准构建优先采用 Maven 写出的坐标。
    if [ ${#candidates[@]} -eq 1 ]; then
        if [ -z "$version" ]; then
            printf '%s\n' "${candidates[0]}"
            return 0
        fi
    fi
    log_error "无法唯一确认 $artifact_id 的当前 JAR，请检查 Maven 产物或执行干净构建"
    return 1
}

copy_if_exists() {
    local source_path=$1
    local target_path=$2

    if [ -e "$source_path" ]; then
        mkdir -p "$(dirname "$target_path")"
        cp -R "$source_path" "$target_path"
    fi
}

find_runtime_script() {
    local name="$1" directory
    for directory in "${JAVA_RUNTIME_SCRIPTS_DIR:-$PROJECT_ROOT_DIR/scripts/java-app}" "$PROJECT_ROOT_DIR/scripts" "$PROJECT_ROOT_DIR" "$SCRIPT_DIR"; do
        if [ -f "$directory/$name" ]; then printf '%s\n' "$directory/$name"; return 0; fi
    done
}

create_boot_deploy_package() {
    local service_name=$1
    local module_dir=$2
    local jar_file=$3
    local jar_base version stage_dir package_root package_name package_file

    jar_base=$(basename "$jar_file" .jar)
    version="${jar_base#${service_name}-}"
    if [ -f "$module_dir/target/maven-archiver/pom.properties" ]; then
        local maven_version
        maven_version=$(sed -n 's/^version=//p' "$module_dir/target/maven-archiver/pom.properties" | tr -d '\r' | head -n 1)
        [ -z "$maven_version" ] || version="$maven_version"
    fi
    package_name="${service_name}-${version}-bin"
    package_file="${module_dir}/target/${package_name}.tar.gz"
    local input_signature="" receipt="${package_file}.inputs.sha256" runtime_inputs=() script_name runtime_script
    for script_name in start.sh stop.sh status.sh skywalking-agent.sh; do
        runtime_script=$(find_runtime_script "$script_name")
        [ -z "$runtime_script" ] || runtime_inputs+=("$runtime_script")
    done
    if command -v python3 >/dev/null 2>&1; then
        input_signature=$(python3 - "$jar_file" "$module_dir" "${runtime_inputs[@]+"${runtime_inputs[@]}"}" <<'PY'
import hashlib
from pathlib import Path
import sys
jar, module = Path(sys.argv[1]), Path(sys.argv[2])
paths = [jar, module / '.env'] + [Path(p) for p in sys.argv[3:]]
classes = module / 'target/classes'
paths += [p for p in classes.glob('*') if p.suffix in ('.yaml', '.yml', '.xml', '.properties')]
for directory in (classes / 'mapper', module / 'src/main/resources/fonts', module / 'src/main/resources/images', module / 'src/main/resources/defaultImages'):
    paths += list(directory.rglob('*'))
value = hashlib.sha256()
for path in sorted(set(paths)):
    if path.is_file():
        value.update(str(path).encode() + b'\0' + path.read_bytes() + b'\0')
print(value.hexdigest())
PY
) || return 1
        if [ -f "$package_file" ] && [ -f "$receipt" ] && [ "$(cat "$receipt")" = "$input_signature" ]; then return 0; fi
    fi

    stage_dir=$(mktemp -d)
    package_root="${stage_dir}/${package_name}"
    mkdir -p "${package_root}/bin" "${package_root}/lib"

    for script_name in start.sh stop.sh status.sh skywalking-agent.sh; do
        local runtime_script
        runtime_script=$(find_runtime_script "$script_name")
        if [ -n "$runtime_script" ]; then
            cp "$runtime_script" "${package_root}/bin/" || { rm -rf "$stage_dir"; return 1; }
            chmod +x "${package_root}/bin/${script_name}"
        fi
    done

    cp "$jar_file" "${package_root}/lib/"

    if [ -f "${module_dir}/.env" ]; then
        cp "${module_dir}/.env" "${package_root}/.env"
        log_info "已将 ${module_dir}/.env 打包进部署包"
    fi

    local classes_dir="${module_dir}/target/classes"
    if [ -d "$classes_dir" ]; then
        mkdir -p "${package_root}/conf"
        find "$classes_dir" -maxdepth 1 -type f \( -name "*.yml" -o -name "*.yaml" -o -name "*.xml" -o -name '*.properties' \) \
            -exec cp {} "${package_root}/conf/" \; 2>/dev/null || true

        if [ -d "${classes_dir}/mapper" ]; then
            cp -R "${classes_dir}/mapper" "${package_root}/mapper"
        fi
    fi

    local resources_dir="${module_dir}/src/main/resources"
    if [ -d "$resources_dir" ]; then
        copy_if_exists "${resources_dir}/fonts" "${package_root}/fonts"
        copy_if_exists "${resources_dir}/images" "${package_root}/images"
        copy_if_exists "${resources_dir}/defaultImages" "${package_root}/defaultImages"
    fi

    local pending_package
    pending_package=$(mktemp "${module_dir}/target/.package.XXXXXX") || { rm -rf "$stage_dir"; return 1; }
    if ! tar -czf "$pending_package" -C "$stage_dir" "$package_name" || ! mv "$pending_package" "$package_file"; then
        rm -f "$pending_package"; rm -rf "$stage_dir"; return 1
    fi
    rm -rf "$stage_dir"
    if [ -n "$input_signature" ]; then printf '%s\n' "$input_signature" > "$receipt" || return 1; fi
    local rel_package_file="${package_file#$PROJECT_ROOT_DIR/}"; log_info "已生成部署包: ./$rel_package_file"
}

# 独立生成服务依赖顺序文件（不依赖构建日志，通过扫描全部可部署模块）
# 供 --gen-deps 命令和 create_missing_boot_deploy_packages 复用
generate_dependency_file() {
    local force="${1:-false}"
    if [ -f "$DEP_FILE" ] && [ "$force" != "true" ]; then
        log_info "服务依赖顺序文件已存在，跳过生成: $DEP_FILE"
        return 0
    fi

    # 通用性：单服务时无需依赖顺序文件（与 write_dependency_file 保持一致）
    local deployable_count
    deployable_count=$(collect_deployable_module_rows | wc -l | tr -d ' ')
    if [ "$deployable_count" -le 1 ]; then
        log_debug "仅 ${deployable_count} 个可部署服务，无需生成服务依赖顺序文件"
        return 0
    fi

    log_info "开始扫描项目模块结构生成服务依赖顺序文件..."
    local full_order=""
    while IFS=$'\t' read -r _order _module_path service_name _helm_key; do
        [ -n "$service_name" ] && full_order+="${service_name}"$'\n'
    done < <(collect_deployable_module_rows)
    if [ -n "$full_order" ]; then
        write_dependency_file "$full_order"
    else
        log_warn "未能生成服务依赖顺序文件（无可部署模块）"
        return 1
    fi
}

create_missing_boot_deploy_packages() {
    # 不依赖依赖顺序文件；显式选择模块时只生成所选模块的部署包。
    # 单服务时无 .service-order.conf，此函数仍需能发现服务并打包；
    # 多服务时文件仅用于部署/启动脚本编排顺序，不影响这里打包。
    local service_name
    local module_path
    local selected_rows
    selected_rows=$(collect_selected_deployable_module_rows) || return 1
    while IFS=$'\t' read -r _order module_path service_name _helm_key; do
        [ -z "$service_name" ] && continue
        local module_dir="$PROJECT_ROOT_DIR/$module_path"

        if has_assembly_plugin "${module_dir}/pom.xml"; then
            continue
        fi

        if ! is_deployable_module "$module_dir"; then
            continue
        fi

        local jar_file
        jar_file=$(find_boot_jar_for_module "$module_dir" "$service_name") || return 1
        if [ -z "$jar_file" ]; then
            log_error "未找到 $service_name 的可执行 jar，无法生成部署包"
            return 1
        fi

        create_boot_deploy_package "$service_name" "$module_dir" "$jar_file" || return $?
    done <<< "$selected_rows"
}
# 提取构建顺序
extract_build_order_from_log() {
    # 1. 从构建日志文件中提取模块顺序。
    # Reactor Summary 每行形如 "[INFO] Runner Web API ..... SUCCESS [  0.109 s]"，
    # 显示的模块名是 pom 的 <name>（含空格），不是 <artifactId>。
    local raw_order=$(cat "$BUILD_LOG_FILE" | awk '/Reactor Summary/,/BUILD SUCCESS/' | grep -E '^\[INFO\] ' | sed -E 's/^\[INFO\] //' | awk '{gsub(/[[:space:]]+(SUCCESS|FAILURE|SKIPPED).*/, ""); print}' | grep -v '^$' | grep -Ev '^Reactor|^BUILD' | sed -E 's/[ .]+$//' | grep -v '^---*$')
    
    # 2. 获取父模块名称（第一个模块通常是父模块）
    local parent_module=$(echo "$raw_order" | head -n 1)
    
    # 3. 过滤掉父模块
    local filtered_order=$(echo "$raw_order" | grep -v "^${parent_module}$")
    local filtered_order_plain=$(echo "$filtered_order" | grep -v '^$')

    # 4. 找出可部署应用模块。
    # 显式 <mainClass> 优先；历史模块如只声明 Boot 插件，也必须同时存在 *Application 启动类。
    local pom_files=()
    while IFS= read -r -d '' pom_file; do
        local module_dir
        module_dir=$(dirname "$pom_file")
        if is_deployable_module "$module_dir"; then
            pom_files+=("$pom_file")
        fi
    done < <(find "$PROJECT_ROOT_DIR" -type f -name "pom.xml" ! -path "*/target/*" -print0)

    # 5. 提取部署顺序：按日志中的 <name> 匹配 pom 的 <name>，命中则取该模块的 <artifactId>。
    local deploy_order=()
    local module_name
    while IFS= read -r module_name; do
        [ -z "$module_name" ] && continue
        for pom_file in "${pom_files[@]}"; do
            if [ -n "$pom_file" ] && [ -f "$pom_file" ]; then
                local pom_name
                pom_name=$(get_name_from_pom "$pom_file")
                if [ "$pom_name" = "$module_name" ]; then
                    local artifact_id
                    artifact_id=$(get_artifact_id_from_pom "$pom_file")
                    deploy_order+=("$artifact_id")
                    break
                fi
            fi
        done
    done <<< "$filtered_order_plain"

    # 6. 输出结果
    printf '%s\n' "${deploy_order[@]+"${deploy_order[@]}"}"
}

ensure_dependency_file_ignored() {
    local gitignore_file="$PROJECT_ROOT_DIR/.gitignore"

    if [ ! -f "$gitignore_file" ]; then
        log_warn "未检测到 .gitignore，建议手动忽略 $DEP_FILE_IGNORE_ENTRY"
        return 0
    fi

    if grep -qxF "$DEP_FILE_IGNORE_ENTRY" "$gitignore_file"; then
        return 0
    fi

    {
        printf '\n'
        printf '# package.sh 自动生成的服务依赖顺序文件\n'
        printf '%s\n' "$DEP_FILE_IGNORE_ENTRY"
    } >> "$gitignore_file"
    log_info "已将 $DEP_FILE_IGNORE_ENTRY 添加到 .gitignore"
}

# 生成并写入依赖顺序配置文件
write_dependency_file() {
    local build_order=$1
    ensure_dependency_file_ignored

    # 通用性：单服务时无需依赖顺序文件（部署/启动脚本只需知道服务名，
    # 而单服务场景下可直接动态发现，文件仅用于多服务时的顺序编排）。
    local deployable_count
    deployable_count=$(collect_deployable_module_rows | wc -l | tr -d ' ')
    if [ "$deployable_count" -le 1 ]; then
        log_debug "仅 ${deployable_count} 个可部署服务，无需生成服务依赖顺序文件"
        return 0
    fi

    local built_services=" "
    local built_service
    while IFS= read -r built_service; do
        [ -n "$built_service" ] && built_services+="$built_service "
    done <<< "$build_order"

    local ordered_services=()
    local module_paths=()
    local row
    # Helm Key 与服务名相同（见 helm_key_for_service），无需单独存储
    while IFS=$'\t' read -r _order module_path service_name _helm_key; do
        [ -z "$service_name" ] && continue
        if [[ "$built_services" != *" $service_name "* ]]; then
            continue
        fi
        ordered_services+=("$service_name")
        module_paths+=("$module_path")
    done < <(collect_deployable_module_rows)

    local services="${ordered_services[*]}"
    local module_path_values="${module_paths[*]}"
    # 写入文件
    {
        echo "# 由 package.sh 在 $(date) 自动生成,请勿手动编辑此文件"
        echo "readonly SERVICE_DEPENDENCY_ORDER=(\"${services// /\" \"}\")"
        echo "readonly SERVICE_MODULE_PATHS=(\"${module_path_values// /\" \"}\")"
    } > "$DEP_FILE"
    
    local rel_dep_file="${DEP_FILE#$PROJECT_ROOT_DIR/}"; log_info "已生成服务依赖顺序文件: ./$rel_dep_file"
    log_debug "服务依赖顺序: $services"
}


# 主函数
main() {
    local script_start_time=$(date +%s)
    log_debug "项目根目录: $PROJECT_ROOT_DIR"

    # 解析参数
    parse_arguments "$@"

    # 设置构建环境
    setup_build_environment

    # 执行构建
    if execute_build; then
        analyze_build_output || return $?
        if [ "$LOCAL_RUN" = false ]; then create_missing_boot_deploy_packages || return $?; fi
        commit_build_snapshot || die '保存成功构建快照失败'
        local script_end_time=$(date +%s)
        local script_duration=$((script_end_time - script_start_time))
        log_debug "总耗时: ${script_duration}s"
        exit 0
    else
        exit $?
    fi
}

# 脚本入口
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
