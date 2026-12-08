#!/usr/bin/env bash

# 通用打包脚本
# 支持指定 Maven profile，并自动分析服务依赖顺序，更新部署脚本。

set -euo pipefail  # 严格错误处理模式

# --- 全局变量定义 ---
readonly SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
# 脚本自身的绝对路径，用于把排序算法版本纳入结构指纹。
readonly SCRIPT_SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")"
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
readonly BUILD_METADATA_SCRIPT="${BUILD_METADATA_SCRIPT:-$SCRIPT_DIR/build-metadata.py}"
readonly DEP_FILE="$PROJECT_ROOT_DIR/.service-order.conf"
readonly DEP_FILE_OVERRIDE="$PROJECT_ROOT_DIR/.service-order.override"
readonly DEP_FILE_IGNORE_ENTRY=".service-order.conf"
readonly DEP_FILE_OVERRIDE_ENTRY=".service-order.override"
# 服务顺序文件的格式/算法版本，纳入结构指纹；调整排序逻辑时递增。
readonly SERVICE_ORDER_FORMAT_VERSION="2"
# 读取人工顺序文件时区分两个数组的标记行；artifactId 不可能包含 '#'，不会与真实服务名冲突。
readonly OVERRIDE_PATHS_MARKER="#--module-paths--#"
# 全局变量
MAVEN_PROFILE="${DEFAULT_MAVEN_PROFILE}"
TARGET_MODULE=""
BUILDER_CHOICE=""  # "mvnd" 或 "mvn"，空=自动探测
OFFLINE_MODE=false
UPDATE_SNAPSHOTS=false
CLEAN_BUILD=true
SKIP_TESTS=true
FLATTEN_SKIP="${FLATTEN_SKIP:-true}"
PARALLEL_THREADS="1C"
LOCAL_RUN=false
BUILD_COMMAND=""
BUILD_LOG_FILE=""
VERBOSE_MODE=false
BUILD_PROGRESS_INTERVAL_SECONDS="${BUILD_PROGRESS_INTERVAL_SECONDS:-30}"
INSTALL_MODE=false
FAILURE_REPORTED=false
# 缺少 Python 3 或 build-metadata.py 时只提示一次降级
METADATA_FALLBACK_NOTIFIED=false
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
# 部署包生成统计，用于在无实际产出时给出明确提示
DEPLOY_PACKAGE_CREATED=0
DEPLOY_PACKAGE_REUSED=0
DEPLOY_ASSEMBLY_SKIPPED=0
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
  --update-snapshots  强制检查依赖更新并重新构建（不能与 --offline 同用）
  --package-format=<default|fatjar|zip|tar.gz|all>  选择项目 package-* profile
  --no-clean          跳过清理阶段
  --local-run         本地启动构建，不生成部署包（通常配合 -m、--install、--no-clean）
  --with-tests        执行测试
  --install           强制使用 install 目标；指定模块中含公共库模块时会自动启用
  --force-build       忽略成功快照，重新执行全量构建
  --change-base COMMIT 将指定 Git 基线后的变更纳入构建计划
  --settings FILE     指定 Maven settings.xml
  --builder=<mvnd|mvn> 强制使用指定构建工具（默认: 自动探测，优先 mvnd）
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
    echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${GREEN}[INFO]${NC} $*" >&2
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
metadata_available() { command -v python3 >/dev/null 2>&1 && [ -f "$BUILD_METADATA_SCRIPT" ]; }

# 缺少 Python 3 或 build-metadata.py 时只降级、不中断；提示一次避免静默退化。
warn_metadata_fallback() {
    [ "${METADATA_FALLBACK_NOTIFIED:-false}" = true ] && return 0
    METADATA_FALLBACK_NOTIFIED=true
    if ! command -v python3 >/dev/null 2>&1; then
        log_debug "未找到 python3，已降级为 Bash 依赖排序与全量构建"
    elif [ ! -f "$BUILD_METADATA_SCRIPT" ]; then
        log_debug "未找到构建元数据脚本 ${BUILD_METADATA_SCRIPT}，已降级为 Bash 依赖排序与全量构建"
    fi
}

# 清理函数
cleanup() {
    local exit_code=$?
    if [ -n "${BUILD_PROGRESS_PID:-}" ]; then kill "$BUILD_PROGRESS_PID" 2>/dev/null || true; fi
    if [ -n "${BUILD_PID:-}" ]; then kill -TERM "$BUILD_PID" 2>/dev/null || true; fi
    if [ $exit_code -ne 0 ] && [[ "${FAILURE_REPORTED:-false}" != true ]]; then
        log_error "构建过程异常退出，退出码: $exit_code"
    fi
    # 临时输出仅供本次构建分析；完整结果由调用方控制台保留。
    if [ -n "${BUILD_LOG_FILE:-}" ] && [ -f "$BUILD_LOG_FILE" ]; then rm -f -- "$BUILD_LOG_FILE"; fi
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
            --update-snapshots) UPDATE_SNAPSHOTS=true; shift ;;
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
            --builder=*)
                BUILDER_CHOICE="${1#--builder=}"
                if [[ "$BUILDER_CHOICE" != "mvnd" && "$BUILDER_CHOICE" != "mvn" ]]; then
                    die "无效的 --builder 值: ${BUILDER_CHOICE}。应为 mvnd 或 mvn"
                fi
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
# 去掉 XML 注释，避免注释中的 <module>/<dependency> 被误判为真实配置。
strip_xml_comments() {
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
    }' "$1" 2>/dev/null
}

extract_modules_from_pom() {
    local pom_file=$1
    local temp_file=$2
    strip_xml_comments "$pom_file" | grep -oE "<module>[^<]*</module>" | sed -E "s/<module>([^<]+)<\/module>/\1/" > "$temp_file" || true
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
    for pom_file in ${pom_files[@]+"${pom_files[@]}"}; do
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

    for pom_file in ${pom_files[@]+"${pom_files[@]}"}; do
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
    local row=$1
    row=${row#*$'\t'}; row=${row#*$'\t'}
    printf '%s' "${row%%$'\t'*}"
}

row_module_path() {
    local row=$1
    row=${row#*$'\t'}
    printf '%s' "${row%%$'\t'*}"
}

service_api_artifact() {
    local service_name=$1
    if [[ "$service_name" == *-service ]]; then
        echo "${service_name%-service}-api"
    else
        echo "${service_name}-api"
    fi
}

# 读取 POM 的 groupId（含从 parent 继承的常见写法）
pom_group_id() {
    [ -f "$1" ] || return 0
    awk 'BEGIN { RS="<"; FS=">" } $1=="groupId" { print $2; exit }' "$1"
}

# 提取真正参与编译/运行的直接依赖，输出 groupId|artifactId。
# 排除 dependencyManagement（仅版本声明）、插件依赖，以及 test/provided/system 等 scope。
pom_dependencies() {
    local pom_file=$1
    [ -f "$pom_file" ] || return 0
    # 以 "<" 为记录分隔符，单行/多行 POM 都能正确切出 dependency 块。
    # 先剥离 XML 注释，避免注释掉的依赖参与排序。
    strip_xml_comments "$pom_file" | awk '
        BEGIN { RS="<"; FS=">"; in_dm=0; in_plugin=0; in_dep=0; g=""; a=""; s="" }
        {
            tag=$1
            if (tag == "dependencyManagement") { in_dm=1; next }
            if (tag == "/dependencyManagement") { in_dm=0; next }
            if (tag == "plugin") { in_plugin=1; next }
            if (tag == "/plugin") { in_plugin=0; next }
            if (in_dm || in_plugin) next
            if (tag == "dependency") { in_dep=1; g=""; a=""; s=""; next }
            if (tag == "/dependency") {
                if (in_dep && a != "" && (s == "" || s == "compile" || s == "runtime")) print g "|" a
                in_dep=0; next
            }
            if (!in_dep) next
            val=$2; gsub(/[ \t\r\n]/, "", val)
            if (tag == "groupId") g=val
            else if (tag == "artifactId") a=val
            else if (tag == "scope") s=val
        }
    '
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

    local deps
    deps=$(pom_dependencies "$pom_file") || return 0
    [ -n "$deps" ] || return 0

    local candidate_row
    for candidate_row in "$@"; do
        local candidate_service
        candidate_service=$(row_service_name "$candidate_row")
        [ "$candidate_service" = "$current_service" ] && continue

        local api_artifact
        api_artifact=$(service_api_artifact "$candidate_service")
        local candidate_pom="$PROJECT_ROOT_DIR/$(row_module_path "$candidate_row")/pom.xml"
        local candidate_group=""
        [ -f "$candidate_pom" ] && candidate_group=$(pom_group_id "$candidate_pom")

        # 既识别 ${service}-api，也识别直接依赖对方服务 jar（与 Python 坐标匹配对齐）
        local dep_group dep_artifact
        while IFS='|' read -r dep_group dep_artifact; do
            [ -n "$dep_artifact" ] || continue
            if [ "$dep_artifact" != "$api_artifact" ] && [ "$dep_artifact" != "$candidate_service" ]; then
                continue
            fi
            # groupId 显式声明且非 ${属性} 时须与候选服务一致，避免跨 group 同名误判
            if [ -n "$dep_group" ] && [ -n "$candidate_group" ] && [[ "$dep_group" != \$\{* ]] && [ "$dep_group" != "$candidate_group" ]; then
                continue
            fi
            echo "$candidate_service"
            break
        done <<< "$deps"
    done
}

# Bash 兜底排序：识别 compile/runtime 的 ${service}-api 与同坐标服务 jar，
# 校验 groupId 并排除 dependencyManagement / 插件依赖 / test / provided。
# 能力仍弱于 build-metadata.py（无传递闭包、不解析动态 profile 与属性），
# 用于 Python 3 或 build-metadata.py 缺失、以及 Python 排序失败时保证仍可打包。
sort_deployable_module_rows_bash() {
    local raw_rows=()
    local row
    while IFS= read -r row; do
        [ -n "$row" ] && raw_rows+=("$row")
    done
    [ ${#raw_rows[@]} -gt 0 ] || return 0

    local all_services=" "
    for row in "${raw_rows[@]}"; do
        all_services+="$(row_service_name "$row") "
    done

    # 每个服务的 POM 只解析一次，避免每轮拓扑迭代重复启动 awk/grep。
    local dep_cache=()
    for row in "${raw_rows[@]}"; do
        dep_cache+=("$(row_runtime_dependencies "$row" "${raw_rows[@]}" | tr '\n' ' ')")
    done

    local remaining=()
    local idx
    for idx in "${!raw_rows[@]}"; do remaining+=("$idx"); done
    local emitted_rows=()
    local emitted_services=" "

    while [ ${#remaining[@]} -gt 0 ]; do
        local next_remaining=()
        local progressed=false

        for idx in "${remaining[@]}"; do
            row="${raw_rows[$idx]}"
            local ready=true
            local dep
            for dep in ${dep_cache[$idx]}; do
                if [[ "$all_services" == *" $dep "* ]] && [[ "$emitted_services" != *" $dep "* ]]; then
                    ready=false
                    break
                fi
            done

            if [ "$ready" = true ]; then
                emitted_rows+=("$row")
                emitted_services+="$(row_service_name "$row") "
                progressed=true
            else
                next_remaining+=("$idx")
            fi
        done

        if [ "$progressed" = false ]; then
            local cycle_services=""
            for idx in "${next_remaining[@]}"; do
                cycle_services+="$(row_service_name "${raw_rows[$idx]}") "
            done
            log_error "服务依赖存在环（涉及: ${cycle_services% }），无法生成安全的启动顺序"
            return 1
        fi

        if [ ${#next_remaining[@]} -gt 0 ]; then
            remaining=(${next_remaining[@]+"${next_remaining[@]}"})
        else
            break
        fi
    done

    local order=0
    for row in "${emitted_rows[@]}"; do
        order=$((order + 1))
        printf '%s\t%s\t%s\t%s\n' "$order" "$(row_module_path "$row")" "$(row_service_name "$row")" "${row##*$'\t'}"
    done
}

collect_deployable_module_rows() {
    if metadata_available; then
        local unsorted sorted sort_err
        unsorted=$(collect_deployable_module_rows_unsorted) || return 1
        sort_err=$(mktemp)
        if sorted=$(printf '%s\n' "$unsorted" | python3 -B "$BUILD_METADATA_SCRIPT" sort "$PROJECT_ROOT_DIR" "$MAVEN_PROFILE" "$MAVEN_EXTRA_PROFILES" 2>"$sort_err"); then
            rm -f "$sort_err"
            printf '%s\n' "$sorted"
            return 0
        fi
        # Python 的 traceback 对用户没有价值，只保留最后一条错误信息用于排查。
        local sort_reason
        sort_reason=$(grep -v '^[[:space:]]*$' "$sort_err" | tail -n 1 || true)
        rm -f "$sort_err"
        # 工具可用时，数据与排序错误必须中止，避免降级掩盖依赖环或坐标冲突。
        log_error "无法计算服务依赖顺序: ${sort_reason:-元数据排序失败}"
        return 1
    fi

    warn_metadata_fallback
    collect_deployable_module_rows_unsorted | sort_deployable_module_rows_bash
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

    local version_output
    if ! version_output=$("$java_command" -version 2>&1); then
        die "未检测到有效的 Java 运行时环境 (或仅存在 macOS 默认存根)。请确保 JDK 已正确安装并配置 PATH。"
    fi

    local current_raw="" java_version_pattern='(openjdk|java) version "([^"]+)"'
    if [[ "$version_output" =~ $java_version_pattern ]]; then current_raw="${BASH_REMATCH[2]}"; fi
    local current_version="${current_raw%%.*}"
    if [ "$current_version" = 1 ]; then current_version="${current_raw#*.}"; current_version="${current_version%%.*}"; fi
    BUILD_JAVA_VERSION="$current_raw"

    local required_version=""
    local required_version_property=""
    if ! metadata_available && [ -f "$PROJECT_ROOT_DIR/pom.xml" ]; then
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

    if [[ "$required_version" = 1.* ]]; then required_version="${required_version#*.}"; fi
    if metadata_available && [ -f "$PROJECT_ROOT_DIR/pom.xml" ]; then
        local requirements boot_version
        requirements=$(python3 -B "$BUILD_METADATA_SCRIPT" java-requirements "$PROJECT_ROOT_DIR/pom.xml" "$MAVEN_PROFILE" "$MAVEN_EXTRA_PROFILES" "$MAVEN_SETTINGS") || die '无法解析项目的 Java / Spring Boot 兼容性配置'
        IFS=$'\t' read -r required_version boot_version <<< "$requirements"
        [ "$required_version" != 0 ] || required_version=""
        required_version_property='POM / Spring Boot 最低 JDK'
        [ "$boot_version" = - ] || log_debug "Spring Boot: ${boot_version}；构建 JDK: ${current_raw}"
    fi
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

# 检查和安装 mvnd
setup_maven_daemon() {
    log_debug "配置 Maven 构建工具..."

    # --builder 显式指定时跳过自动探测
    if [ -n "$BUILDER_CHOICE" ]; then
        case "$BUILDER_CHOICE" in
            mvnd)
                local candidate
                for candidate in "$MVND_DIR/bin/mvnd" "${MVND_HOME:-}/bin/mvnd"; do
                    [ -x "$candidate" ] && { BUILD_COMMAND="$candidate"; log_debug "使用 mvnd (--builder): $BUILD_COMMAND"; return 0; }
                done
                command -v mvnd >/dev/null 2>&1 && { BUILD_COMMAND="mvnd"; log_debug "使用 mvnd (--builder): $BUILD_COMMAND"; return 0; }
                die "--builder=mvnd 但未找到 mvnd，请先安装或改用 --builder=mvn"
                ;;
            mvn)
                if command -v mvn >/dev/null 2>&1; then
                    BUILD_COMMAND="mvn"
                    log_debug "使用 Maven (--builder): $BUILD_COMMAND"
                    return 0
                fi
                if [ -n "${MAVEN_HOME:-}" ] && [ -x "$MAVEN_HOME/bin/mvn" ]; then
                    BUILD_COMMAND="$MAVEN_HOME/bin/mvn"
                    log_debug "使用 MAVEN_HOME Maven (--builder): $BUILD_COMMAND"
                    return 0
                fi
                die "--builder=mvn 但未找到 mvn，请先安装或改用 --builder=mvnd"
                ;;
        esac
    fi

    # 调用方已通过 MAVEN_COMMAND 指定工具时，直接校验并使用该工具。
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
        BUILD_COMMAND="$candidate"
        log_debug "使用 mvnd: $BUILD_COMMAND"
        return 0
    done

    # Maven 可用时不自动安装 mvnd，避免默认打包触发额外下载；显式 USE_MVND=true 时才尝试安装。
    if [[ "${USE_MVND:-false}" == "true" && "$PREVIEW_MODE" != true ]] && [ -f "$MVND_INSTALL_SCRIPT" ]; then
        log_info "尝试安装 mvnd..."
        if bash "$MVND_INSTALL_SCRIPT" --dir "$MVND_DIR" --skip-shell-config --non-interactive; then
            # 重新检查
            if [ -x "$MVND_DIR/bin/mvnd" ]; then
                BUILD_COMMAND="$MVND_DIR/bin/mvnd"
                return 0
            elif command -v mvnd >/dev/null 2>&1; then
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
    expanded=$(for module in ${matched_modules[@]+"${matched_modules[@]}"}; do expand_selected_module_path "$module" || exit 1; done) || return 1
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
    else
        maven_args+=("package")
    fi
    maven_args+=("-B" "-ntp" "-e")
    if [ "$UPDATE_SNAPSHOTS" = true ]; then maven_args+=("-U"); fi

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
    if [ "$OFFLINE_MODE" = true ] && [ "$UPDATE_SNAPSHOTS" = true ]; then die '--offline 不能与 --update-snapshots 同用'; fi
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

# 显示完整失败输出，保留异常上下文及所有原因链。
print_build_failure_output() {
    local log_file=$1

    log_error "=== 完整构建输出 ==="
    cat "$log_file" >&2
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
    detect_changed_modules_bash
    return 0
}

# bash 版变更模块检测：基于文件内容 hash（与 python fingerprint 逻辑一致），
# 依赖传递展开交给 Maven -am 处理。
detect_changed_modules_bash() {
    # 从根 pom.xml 提取模块列表（兼容 macOS BSD grep，不用 -P）
    local module_list
    module_list=$(sed -n 's/.*<module>\([^<]*\)<\/module>.*/\1/p' "$PROJECT_ROOT_DIR/pom.xml" 2>/dev/null | sed 's|^\./||' || true)
    [ -n "$module_list" ] || return 1

    # 快照文件（按项目路径 hash 区分，避免不同项目模块名重名覆盖）
    local project_hash
    project_hash=$(printf '%s' "$PROJECT_ROOT_DIR" | shasum -a 256 | awk '{print substr($1,1,16)}')
    local snapshot_file="$HOME/.cache/java-build-snapshot-${project_hash}.txt"
    mkdir -p "$(dirname "$snapshot_file")" 2>/dev/null || true

    # 读取上次快照（module:fingerprint 逐行）
    declare -A prev_fingerprints=()
    if [ -f "$snapshot_file" ]; then
        while IFS=: read -r m fp; do
            [ -n "$m" ] && prev_fingerprints["$m"]="$fp"
        done < "$snapshot_file"
    fi

    # 计算每个模块的文件内容 hash 指纹 + 依赖关系
    declare -A curr_fingerprints=()
    declare -A module_deps=()   # module -> space-separated dependency MODULE names
    declare -A artifact_to_module=()  # artifactId -> module name
    local changed_modules=()
    local all_modules=()
    local module module_dir fingerprint

    # 第一遍：计算指纹 + 建 artifactId→module 映射
    for module in $module_list; do
        module_dir="$PROJECT_ROOT_DIR/$module"
        [ -d "$module_dir/src" ] || continue
        all_modules+=("$module")
        fingerprint=$( { find "$module_dir/src/main" -type f -exec shasum -a 256 {} + 2>/dev/null; shasum -a 256 "$module_dir/pom.xml" 2>/dev/null; } | sort | shasum -a 256 | awk '{print $1}' )
        curr_fingerprints["$module"]="$fingerprint"
        if [ "${prev_fingerprints[$module]+x}" != x ] || [ "${prev_fingerprints[$module]}" != "$fingerprint" ]; then
            changed_modules+=("$module")
        fi
        # 提取模块自身 artifactId（先删 parent 块再取第一个 artifactId）
        local own_artifact
        own_artifact=$(sed '/<parent>/,/<\/parent>/d' "$module_dir/pom.xml" 2>/dev/null | grep '<artifactId>' | head -1 | sed 's/.*<artifactId>\([^<]*\)<\/artifactId>.*/\1/')
        [ -n "$own_artifact" ] && artifact_to_module["$own_artifact"]="$module"
    done

    # 第二遍：提取依赖（此时 artifact_to_module 已完整）
    for module in "${all_modules[@]}"; do
        module_dir="$PROJECT_ROOT_DIR/$module"
        local deps artifact dep_module
        deps=$(grep -A2 '<dependency>' "$module_dir/pom.xml" 2>/dev/null | grep '<artifactId>' | sed 's/.*<artifactId>\([^<]*\)<\/artifactId>.*/\1/')
        for artifact in $deps; do
            dep_module="${artifact_to_module[$artifact]:-}"
            [ -n "$dep_module" ] && module_deps["$module"]="${module_deps["$module"]:-}$dep_module "
        done
    done

    if [ "${#changed_modules[@]}" -eq 0 ]; then
        DYNAMIC_CHANGES_RESULT=0
        : > "$snapshot_file"
        for module in "${!curr_fingerprints[@]}"; do
            printf '%s:%s\n' "$module" "${curr_fingerprints[$module]}" >> "$snapshot_file"
        done
        return 0
    fi

    # 依赖展开：changed 模块的依赖者也要构建（迭代到不动点）
    local -A changed_set=()
    for module in "${changed_modules[@]}"; do
        changed_set["$module"]=1
    done
    local expanded=true
    while [ "$expanded" = true ]; do
        expanded=false
        for module in "${all_modules[@]}"; do
            [ -n "${changed_set[$module]+x}" ] && continue
            # 检查 module 的依赖是否在 changed_set 中
            local dep
            for dep in ${module_deps["$module"]:-}; do
                if [ -n "${changed_set[$dep]+x}" ]; then
                    changed_set["$module"]=1
                    expanded=true
                    break
                fi
            done
        done
    done

    # 展开后收集变更模块
    DYNAMIC_CHANGED_MODULES=()
    for module in "${!changed_set[@]}"; do
        DYNAMIC_CHANGED_MODULES+=("$module")
    done

    # 展开后所有模块都变了 → 全量构建
    local changed_count=${#DYNAMIC_CHANGED_MODULES[@]}
    local total_count=${#all_modules[@]}
    if [ "$changed_count" -ge "$total_count" ] && [ "$total_count" -gt 0 ]; then
        DYNAMIC_CHANGED_MODULES=()
        DYNAMIC_CHANGES_RESULT=1
    else
        DYNAMIC_CHANGES_RESULT=0
    fi

    : > "$snapshot_file"
    for module in "${!curr_fingerprints[@]}"; do
        printf '%s:%s\n' "$module" "${curr_fingerprints[$module]}" >> "$snapshot_file"
    done
}

commit_build_snapshot() {
    metadata_available || return 0
    [ "$BUILD_EXECUTED" = true ] && [ -z "$TARGET_MODULE" ] && [ -n "$BUILD_PENDING_SNAPSHOT" ] && [ -n "$BUILD_STATE_FILE" ] || return 0
    local state_dir temp
    state_dir=$(dirname "$BUILD_STATE_FILE")
    mkdir -p "$state_dir" || return 1
    temp=$(mktemp "$state_dir/.snapshot.XXXXXX") || return 1
    if ! printf '%s\n' "$BUILD_PENDING_SNAPSHOT" | python3 -B "$BUILD_METADATA_SCRIPT" snapshot "$PROJECT_ROOT_DIR" > "$temp" || ! mv "$temp" "$BUILD_STATE_FILE"; then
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
    if [ "$BUILD_FORCE" = true ] || [ "$UPDATE_SNAPSHOTS" = true ]; then DYNAMIC_CHANGES_RESULT=1; DYNAMIC_CHANGED_MODULES=(); fi

    # 无变更模块（DYNAMIC_CHANGES_RESULT=0 且数组空）→ 跳过 Maven 构建，直接复用现有产物。
    # 首次运行（DYNAMIC_CHANGES_RESULT=1）或变更模块存在时正常构建。
    if [ -z "$TARGET_MODULE" ] && [ "$INSTALL_MODE" != true ] && [ -z "$bad_class" ] && [ "${DYNAMIC_CHANGES_RESULT:-0}" = "0" ] && [ "${#DYNAMIC_CHANGED_MODULES[@]}" -eq 0 ]; then
        log_info "源码无变更，无需构建"
        return 0
    fi

    local maven_command
    # 在当前 shell 组装参数数组，避免路径含空格时字符串拆分破坏命令。
    BUILD_LOG_FILE=$(mktemp "${TMPDIR:-/tmp}/java-build.XXXXXX") || die '无法创建构建临时文件'
    build_maven_command > "$BUILD_LOG_FILE"
    maven_command=$(head -n 1 "$BUILD_LOG_FILE")
    log_debug "开始构建: $maven_command"

    # 切换到项目根目录
    cd "$PROJECT_ROOT_DIR" || die "无法切换到项目目录: $PROJECT_ROOT_DIR"

    # 安静模式输出进度，失败时完整回放；详细模式直接实时输出。

    local build_start_time
    build_start_time=$(date +%s)
    local maven_exit_code

    CMD_ARRAY=("$BUILD_COMMAND" "${MAVEN_BUILD_ARGS[@]}")
    log_info "执行构建命令: ${CMD_ARRAY[*]}"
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
            print_build_failure_output "$BUILD_LOG_FILE"
        fi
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
    # 服务顺序只由项目结构决定，与本次是否真正执行 Maven、是否指定模块无关：
    # 复用产物、命中成功快照或增量构建时同样校验，避免启停脚本读到过期顺序。
    log_debug "校验服务依赖顺序文件（与是否执行 Maven 无关）..."
    generate_dependency_file false || {
        local status=$?
        log_error "服务依赖顺序校验失败，保留现有文件并停止打包"
        return "$status"
    }
}

find_module_dir_by_artifact() {
    local target_artifact=$1
    local reactor_poms=()
    local parent_pom

    collect_reactor_pom_files "$PROJECT_ROOT_DIR/pom.xml" reactor_poms

    for parent_pom in ${reactor_poms[@]+"${reactor_poms[@]}"}; do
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
    if [ -n "$version" ] && metadata_available; then
        local confirmed
        confirmed=$(python3 -B "$BUILD_METADATA_SCRIPT" jar "$artifact_id" "$version" "${candidates[@]+"${candidates[@]}"}") || return 1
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
    if metadata_available; then
        input_signature=$(python3 -B "$BUILD_METADATA_SCRIPT" signature "$jar_file" "$module_dir" "${runtime_inputs[@]+"${runtime_inputs[@]}"}") || return 1
        if [ -f "$package_file" ] && [ -f "$receipt" ] && [ "$(cat "$receipt")" = "$input_signature" ]; then
            DEPLOY_PACKAGE_REUSED=$((DEPLOY_PACKAGE_REUSED + 1))
            log_debug "部署包输入未变化，复用现有产物: ${package_file#"$PROJECT_ROOT_DIR"/}"
            return 0
        fi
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
    DEPLOY_PACKAGE_CREATED=$((DEPLOY_PACKAGE_CREATED + 1))
    local rel_package_file="${package_file#$PROJECT_ROOT_DIR/}"; log_info "已生成部署包: ./$rel_package_file"
}

# 删除过期的依赖顺序文件（服务数不足或已无部署需求时）
remove_dependency_file() {
    [ -f "$DEP_FILE" ] || return 0
    if rm -f "$DEP_FILE"; then
        log_info "已删除过期的服务依赖顺序文件: ${DEP_FILE#"$PROJECT_ROOT_DIR"/}"
    else
        log_warn "删除过期服务依赖顺序文件失败: $DEP_FILE"
        return 1
    fi
}

# 项目结构指纹：全部 POM 内容 + 模块目录清单 + 排序算法/脚本内容。不依赖 Python，
# 缺 build-metadata.py 时同样能判断顺序文件是否已过期。脚本或算法更新后旧文件自动失效。
structure_fingerprint() {
    if [ -n "${STRUCTURE_FINGERPRINT_CACHE:-}" ]; then
        printf '%s\n' "$STRUCTURE_FINGERPRINT_CACHE"
        return 0
    fi
    local hash_cmd=() f
    if command -v shasum >/dev/null 2>&1; then hash_cmd=(shasum -a 256)
    elif command -v sha256sum >/dev/null 2>&1; then hash_cmd=(sha256sum)
    else hash_cmd=(cksum); fi
    STRUCTURE_FINGERPRINT_CACHE=$({
        printf '\n--- order-format: %s ---\n' "$SERVICE_ORDER_FORMAT_VERSION"
        for f in "$SCRIPT_SELF" "$BUILD_METADATA_SCRIPT"; do
            [ -f "$f" ] || continue
            printf '\n--- algorithm: %s ---\n' "$(basename "$f")"
            cat "$f" 2>/dev/null
        done
        find "$PROJECT_ROOT_DIR" -type f -name pom.xml ! -path '*/target/*' -print 2>/dev/null | sort | while IFS= read -r f; do
            printf '\n--- %s ---\n' "${f#"$PROJECT_ROOT_DIR"/}"
            cat "$f" 2>/dev/null
        done
        find "$PROJECT_ROOT_DIR" -mindepth 1 -maxdepth 3 -type d ! -path '*/target*' ! -path '*/.git*' -print 2>/dev/null | sort
    } | "${hash_cmd[@]}" | awk '{print $1}')
    printf '%s\n' "$STRUCTURE_FINGERPRINT_CACHE"
}

dependency_file_is_current() {
    [ -f "$DEP_FILE" ] || return 1
    local recorded current
    recorded=$(awk -F ': ' '/^# structure-fingerprint: / { print $2; exit }' "$DEP_FILE")
    [ -n "$recorded" ] || return 1
    current=$(structure_fingerprint) || return 1
    [ "$recorded" = "$current" ]
}

# 在子 shell 中加载人工顺序文件，避免污染当前 shell。
# 输出两段文本：先每行一个服务名，遇到标记行后每行一个模块路径。
read_override_arrays() {
    (
        # shellcheck disable=SC1090
        . "$DEP_FILE_OVERRIDE" >/dev/null 2>&1 || exit 1
        printf '%s\n' "${SERVICE_DEPENDENCY_ORDER[@]+"${SERVICE_DEPENDENCY_ORDER[@]}"}"
        printf '%s\n' "$OVERRIDE_PATHS_MARKER"
        printf '%s\n' "${SERVICE_MODULE_PATHS[@]+"${SERVICE_MODULE_PATHS[@]}"}"
    )
}

# 数组是否包含指定元素（bash 3.2 无关联数组，线性查找足够）。
array_contains() {
    local needle=$1
    shift
    local item
    for item in "$@"; do
        [ "$item" = "$needle" ] && return 0
    done
    return 1
}

# 人工覆盖：存在 .service-order.override 时优先采用，用于静态分析
# 无法识别的运行时依赖（HTTP / 网关 / 注册中心调用）。
# 采用前会校验服务名合法性、重复项和模块路径，避免 start.sh --all 运行期才报错。
apply_service_order_override() {
    [ -f "$DEP_FILE_OVERRIDE" ] || return 1
    local rel_override="${DEP_FILE_OVERRIDE#"$PROJECT_ROOT_DIR"/}"
    if ! grep -q 'SERVICE_DEPENDENCY_ORDER' "$DEP_FILE_OVERRIDE"; then
        log_error "人工顺序文件未定义 SERVICE_DEPENDENCY_ORDER: $rel_override"
        return 1
    fi
    if ! bash -n "$DEP_FILE_OVERRIDE" 2>/dev/null; then
        log_error "人工顺序文件存在语法错误: $rel_override"
        return 1
    fi

    local loaded
    if ! loaded=$(read_override_arrays); then
        log_error "人工顺序文件无法加载（请确认使用 bash 数组语法）: $rel_override"
        return 1
    fi

    local override_services=() override_paths=()
    local state=order line
    while IFS= read -r line; do
        if [ "$line" = "$OVERRIDE_PATHS_MARKER" ]; then
            state=paths
            continue
        fi
        [ -n "$line" ] || continue
        if [ "$state" = order ]; then
            override_services+=("$line")
        else
            override_paths+=("$line")
        fi
    done <<< "$loaded"

    if [ ${#override_services[@]} -eq 0 ]; then
        log_error "人工顺序文件的 SERVICE_DEPENDENCY_ORDER 为空: $rel_override"
        return 1
    fi

    # 对照实际可部署模块校验服务名；使用未排序版本，避免 POM 存在环时无法校验。
    local known_rows _order known_path known_service _helm
    if ! known_rows=$(collect_deployable_module_rows_unsorted); then
        log_error "无法枚举可部署服务，暂不能校验人工顺序文件: $rel_override"
        return 1
    fi
    local known_services=()
    while IFS=$'\t' read -r _order known_path known_service _helm; do
        [ -n "$known_service" ] || continue
        known_services+=("$known_service")
    done <<< "$known_rows"

    local svc
    local checked=()
    for svc in "${override_services[@]}"; do
        if array_contains "$svc" "${checked[@]+"${checked[@]}"}"; then
            log_error "人工顺序文件存在重复服务: $svc ($rel_override)"
            return 1
        fi
        checked+=("$svc")
        if ! array_contains "$svc" "${known_services[@]+"${known_services[@]}"}"; then
            log_error "人工顺序文件包含未知服务: ${svc}（不在可部署模块中）: $rel_override"
            return 1
        fi
    done

    local known
    for known in "${known_services[@]+"${known_services[@]}"}"; do
        if ! array_contains "$known" "${override_services[@]}"; then
            log_warn "人工顺序文件未包含服务 ${known}，start.sh --all 将不会启动它: $rel_override"
        fi
    done

    if [ ${#override_paths[@]} -eq 0 ]; then
        log_warn "人工顺序文件未定义 SERVICE_MODULE_PATHS（仅影响可读性，不影响启停）: $rel_override"
    else
        if [ ${#override_paths[@]} -ne ${#override_services[@]} ]; then
            log_warn "人工顺序文件的 SERVICE_MODULE_PATHS 数量(${#override_paths[@]})与服务数量(${#override_services[@]})不一致: $rel_override"
        fi
        local p
        for p in "${override_paths[@]}"; do
            [ -d "$PROJECT_ROOT_DIR/$p" ] || log_warn "人工顺序文件的模块路径不存在: $p ($rel_override)"
        done
    fi

    ensure_dependency_file_ignored
    local temp_file
    temp_file=$(mktemp)
    {
        echo "# 由 package.sh 依据人工覆盖文件生成，请勿手动编辑此文件"
        echo "# 来源: $rel_override"
        cat "$DEP_FILE_OVERRIDE"
    } > "$temp_file"

    # 内容未变化时不重写，避免每次构建都刷新 mtime。
    if [ -f "$DEP_FILE" ] && cmp -s "$temp_file" "$DEP_FILE"; then
        rm -f "$temp_file"
        log_debug "人工服务启动顺序未变化，跳过写入: ${DEP_FILE#"$PROJECT_ROOT_DIR"/}"
        return 0
    fi
    if ! mv "$temp_file" "$DEP_FILE"; then
        rm -f "$temp_file"
        log_error "写入服务依赖顺序文件失败: $DEP_FILE"
        return 1
    fi
    log_info "已采用人工服务启动顺序: $rel_override"
}

# 独立生成服务依赖顺序文件（不依赖构建日志，通过扫描全部可部署模块）
# 供 --gen-deps 命令和构建后的结构校验复用
generate_dependency_file() {
    local force="${1:-false}"
    # 每次生成流程重新计算结构指纹（同一次运行内复用，避免重复遍历 POM）
    STRUCTURE_FINGERPRINT_CACHE=""

    # 人工覆盖优先于自动指纹判断：即使 .service-order.conf 已是“当前结构”，
    # 新增/更新的 override 也必须生效；否则用户只有 --gen-deps(force) 才会采纳。
    if [ -f "$DEP_FILE_OVERRIDE" ]; then
        apply_service_order_override || return 1
        return 0
    fi

    if [ "$force" != "true" ] && dependency_file_is_current; then
        log_debug "服务依赖顺序文件与当前项目结构一致，跳过生成: ${DEP_FILE#"$PROJECT_ROOT_DIR"/}"
        return 0
    fi

    local rows
    if ! rows=$(collect_deployable_module_rows); then
        log_error "无法计算服务依赖顺序（可能存在依赖环或 POM 解析失败），保留现有文件"
        return 1
    fi

    local service_count=0
    local _order _module_path service_name _helm_key
    while IFS=$'\t' read -r _order _module_path service_name _helm_key; do
        [ -n "$service_name" ] || continue
        service_count=$((service_count + 1))
    done <<< "$rows"

    # 通用性：单服务时无需依赖顺序文件，并清理历史遗留文件。
    if [ "$service_count" -le 1 ]; then
        log_debug "仅 ${service_count} 个可部署服务，无需服务依赖顺序文件"
        remove_dependency_file
        return 0
    fi

    log_info "开始扫描项目模块结构生成服务依赖顺序文件..."
    write_dependency_file "$rows"
}

create_missing_boot_deploy_packages() {
    # 不依赖依赖顺序文件；显式选择模块时只生成所选模块的部署包。
    # 单服务时无 .service-order.conf，此函数仍需能发现服务并打包；
    # 多服务时文件仅用于部署/启动脚本编排顺序，不影响这里打包。
    local service_name
    local module_path
    local selected_rows
    local boot_candidates=0
    DEPLOY_PACKAGE_CREATED=0
    DEPLOY_PACKAGE_REUSED=0
    DEPLOY_ASSEMBLY_SKIPPED=0
    selected_rows=$(collect_selected_deployable_module_rows) || return 1
    while IFS=$'\t' read -r _order module_path service_name _helm_key; do
        [ -z "$service_name" ] && continue
        local module_dir="$PROJECT_ROOT_DIR/$module_path"

        if has_assembly_plugin "${module_dir}/pom.xml"; then
            DEPLOY_ASSEMBLY_SKIPPED=$((DEPLOY_ASSEMBLY_SKIPPED + 1))
            continue
        fi

        if ! is_deployable_module "$module_dir"; then
            continue
        fi

        boot_candidates=$((boot_candidates + 1))
        local jar_file
        jar_file=$(find_boot_jar_for_module "$module_dir" "$service_name") || return 1
        if [ -z "$jar_file" ]; then
            log_error "未找到 $service_name 的可执行 jar，无法生成部署包"
            return 1
        fi

        create_boot_deploy_package "$service_name" "$module_dir" "$jar_file" || return $?
    done <<< "$selected_rows"

    # 没有任何实际产出时给出明确原因，避免“跳过 Maven 后无输出”被误认为卡住或失败。
    if [ "$DEPLOY_PACKAGE_CREATED" -eq 0 ] && [ "$BUILD_EXECUTED" != true ]; then
        if [ "$boot_candidates" -eq 0 ] && [ "$DEPLOY_ASSEMBLY_SKIPPED" -gt 0 ]; then
            log_info "无需额外生成部署包"
        elif [ "$boot_candidates" -gt 0 ]; then
            log_info "部署包输入未变化，复用现有产物，无需重新打包"
        else
            log_debug "未发现需要生成部署包的可部署模块，跳过"
        fi
    fi
}
ensure_dependency_file_ignored() {
    local gitignore_file="$PROJECT_ROOT_DIR/.gitignore"

    if [ ! -f "$gitignore_file" ]; then
        log_warn "未检测到 .gitignore，建议手动忽略 $DEP_FILE_IGNORE_ENTRY 与 $DEP_FILE_OVERRIDE_ENTRY"
        return 0
    fi

    local changed=0 entry
    for entry in "$DEP_FILE_IGNORE_ENTRY" "$DEP_FILE_OVERRIDE_ENTRY"; do
        if grep -qxF "$entry" "$gitignore_file"; then continue; fi
        if [ "$changed" -eq 0 ]; then
            printf '\n# package.sh 服务依赖顺序文件\n' >> "$gitignore_file"
            changed=1
        fi
        printf '%s\n' "$entry" >> "$gitignore_file"
        log_info "已将 $entry 添加到 .gitignore"
    done
}

# 生成并写入依赖顺序配置文件；入参是已按依赖顺序排列好的模块行。
write_dependency_file() {
    local rows=$1
    ensure_dependency_file_ignored

    local ordered_services=()
    local module_paths=()
    local _order module_path service_name _helm_key
    # Helm Key 与服务名相同（见 helm_key_for_service），无需单独存储
    while IFS=$'\t' read -r _order module_path service_name _helm_key; do
        [ -n "$service_name" ] || continue
        ordered_services+=("$service_name")
        module_paths+=("$module_path")
    done <<< "$rows"

    if [ ${#ordered_services[@]} -le 1 ]; then
        log_debug "仅 ${#ordered_services[@]} 个可部署服务，无需服务依赖顺序文件"
        remove_dependency_file
        return 0
    fi

    local services="${ordered_services[*]}"
    local module_path_values="${module_paths[*]}"
    local fingerprint
    fingerprint=$(structure_fingerprint) || fingerprint="unknown"
    # 写入文件
    {
        echo "# 由 package.sh 在 $(date) 自动生成,请勿手动编辑此文件"
        echo "# 如需人工固定顺序，请创建 ${DEP_FILE_OVERRIDE#"$PROJECT_ROOT_DIR"/}（格式见 README）"
        echo "# structure-fingerprint: $fingerprint"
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
        analyze_build_output || { local status=$?; log_error "解析构建结果失败（退出码: ${status}）"; return "$status"; }
        if [ "$LOCAL_RUN" = false ] && [ "$BUILD_EXECUTED" = true ]; then
            create_missing_boot_deploy_packages || { local status=$?; log_error "生成部署包失败（退出码: ${status}）"; df -h "$PROJECT_ROOT_DIR" "${TMPDIR:-/tmp}" >&2 || true; return "$status"; }
        fi
        local script_end_time=$(date +%s)
        local script_duration=$((script_end_time - script_start_time))
        log_debug "总耗时: ${script_duration}s"
        exit 0
    else
        exit $?
    fi
}

resolve_package_profile() {
    python3 -B "$BUILD_METADATA_SCRIPT" profile "$PROJECT_ROOT_DIR/pom.xml" "$@"
}

# 版本由项目 POM 定义；格式选择只激活项目已声明的打包 profile。
package_main() {
    local format=default help=false profile
    local args=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --package-format=*) format="${1#*=}"; shift ;;
            --package-format)
                [ "$#" -ge 2 ] || die '--package-format 需要参数'
                format="$2"; shift 2 ;;
            *) [ "$1" != -h ] && [ "$1" != --help ] || help=true; args+=("$1"); shift ;;
        esac
    done
    case "$format" in default|fatjar|zip|tar.gz|all) ;; *) die "无效的打包格式: $format" ;; esac
    if [ "$help" = true ]; then main ${args[@]+"${args[@]}"}; return; fi
    if [ "$format" != default ]; then
        if metadata_available; then
            profile=$(resolve_package_profile "package-${format//./-}") || return 1
            export MAVEN_EXTRA_PROFILES="${MAVEN_EXTRA_PROFILES:+$MAVEN_EXTRA_PROFILES,}$profile"
        else
            warn_metadata_fallback
            log_warn "缺少构建元数据配套，无法解析 package-${format//./-} profile，已回退到默认打包格式"
        fi
    fi
    main ${args[@]+"${args[@]}"}
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then package_main "$@"; fi
