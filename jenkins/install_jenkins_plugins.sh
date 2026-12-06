#!/usr/bin/env bash
# ============================================================================
# Jenkins 插件状态、显式 REST 安装与官方管理器下载
# ============================================================================
# 用途：批量安装本仓库 Jenkinsfile 所需的全部 Jenkins 插件
# 默认只读状态；--install 提交安装，--download 下载到新目录；不自动重启。

set -euo pipefail

# ======================== 配置区 ========================
JENKINS_URL="${JENKINS_URL:-http://localhost:8080}"
JENKINS_USER="${JENKINS_USER:-admin}"
# Jenkins API Token（推荐）或密码；API 不可用时安装失败。
JENKINS_TOKEN="${JENKINS_TOKEN:-}"
JENKINS_PASSWORD="${JENKINS_PASSWORD:-}"
JENKINS_HOME="${JENKINS_HOME:-$HOME/jenkins/home}"
JENKINS_BASE_DIR="${JENKINS_BASE_DIR:-$HOME/jenkins}"
MODE=status
OUTPUT_DIR=""
PLUGIN_MANAGER_JAR=""
AUTH_DIR=""
# ========================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

log_info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
log_success() { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $*"; }
log_header()  { echo -e "\n${CYAN}══════════════════════════════════════════════════════${NC}"; echo -e "${CYAN}  $*${NC}"; echo -e "${CYAN}══════════════════════════════════════════════════════${NC}"; }

# 构建 curl 认证参数
build_curl_auth() {
    [[ -z "$AUTH_DIR" || ! -f "$AUTH_DIR/auth.conf" ]] || printf '%s\n' "--config $AUTH_DIR/auth.conf"
}
prepare_curl_auth() {
    AUTH_DIR=$(mktemp -d /tmp/jenkins-plugins.XXXXXX)
    chmod 700 "$AUTH_DIR"
    trap 'rm -rf -- "$AUTH_DIR"' EXIT
    if [[ -n "${JENKINS_TOKEN:-${JENKINS_PASSWORD:-}}" ]]; then
        export CI_PLUGIN_AUTH_FILE="$AUTH_DIR/auth.conf"
        python3 - <<'PYAUTH'
import os
value = os.environ.get('JENKINS_USER', 'admin') + ':' + (os.environ.get('JENKINS_TOKEN') or os.environ.get('JENKINS_PASSWORD', ''))
if any(c in value for c in '\r\n\0'):
    raise SystemExit('认证信息含不支持的控制字符')
fd = os.open(os.environ['CI_PLUGIN_AUTH_FILE'], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
with os.fdopen(fd, 'w') as stream:
    stream.write('user = "' + value.replace('\\', '\\\\').replace('"', '\\"') + '"\n')
PYAUTH
    fi
}

# 获取 Jenkins crumb。使用 API token 时 Jenkins 通常不需要 crumb，但密码认证或部分安全配置需要。
get_jenkins_crumb_header() {
    local auth_args
    auth_args=$(build_curl_auth)
    # shellcheck disable=SC2086
    curl --connect-timeout 5 --max-time 30 -fsSL $auth_args "${JENKINS_URL}/crumbIssuer/api/json" 2>/dev/null \
        | python3 -c "
import json, sys
try:
    data = json.load(sys.stdin)
    field = data.get('crumbRequestField')
    crumb = data.get('crumb')
    if field and crumb:
        print(f'{field}: {crumb}')
except Exception:
    pass
" 2>/dev/null || true
}



# API 不可用时，从 Jenkins home 插件目录读取 shortName。
get_installed_plugins_from_home() {
    local plugins_dir="${JENKINS_HOME}/plugins"
    [[ -d "$plugins_dir" ]] || return 0

    find "$plugins_dir" -maxdepth 1 -type f \( -name '*.jpi' -o -name '*.hpi' -o -name '*.jpi.disabled' -o -name '*.hpi.disabled' \) -print 2>/dev/null \
        | sed -E 's#.*/##; s#\.(jpi|hpi)(\.disabled)?$##' \
        | sort -u
}



# 插件清单（已去重）
# 格式: "插件ID|插件名称|用途|来源"
# 仅列直接依赖；传递依赖交由 Jenkins 或官方插件管理器解析。
ALL_REQUIRED=(
    "workflow-aggregator|workflow-aggregator|流水线配套|直接依赖"
    "git|git|流水线配套|直接依赖"
    "credentials-binding|credentials-binding|流水线配套|直接依赖"
    "ssh-credentials|ssh-credentials|流水线配套|直接依赖"
    "build-user-vars-plugin|build-user-vars-plugin|流水线配套|直接依赖"
    "ansicolor|ansicolor|流水线配套|直接依赖"
    "timestamper|timestamper|流水线配套|直接依赖"
    "htmlpublisher|htmlpublisher|流水线配套|直接依赖"
    "junit|junit|流水线配套|直接依赖"
    "ws-cleanup|ws-cleanup|流水线配套|直接依赖"
    "sonar|sonar|流水线配套|直接依赖"
    "allure-jenkins-plugin|allure-jenkins-plugin|流水线配套|直接依赖"
    "jacoco|jacoco|流水线配套|直接依赖"
    "generic-webhook-trigger|generic-webhook-trigger|流水线配套|直接依赖"
    "pipeline-utility-steps|pipeline-utility-steps|流水线配套|直接依赖"
)

# ======================== 函数 ========================

# 获取已安装插件的 shortName 列表（通过 REST API）
get_installed_plugins() {
    local auth_args
    auth_args=$(build_curl_auth)
    # shellcheck disable=SC2086
    local api_plugins
    api_plugins=$(curl --connect-timeout 5 --max-time 30 -fsSL $auth_args "${JENKINS_URL}/pluginManager/api/json?depth=1" 2>/dev/null \
        | python3 -c "
import json, sys
data = json.load(sys.stdin)
for p in data.get('plugins', []):
    print(p['shortName'])
" 2>/dev/null || true)

    if [[ -n "$api_plugins" ]]; then
        echo "$api_plugins"
        return 0
    fi

    # API 不可用（未认证/重定向到登录页/全新实例）→ 从 Jenkins home 插件目录读取
    get_installed_plugins_from_home
}

# 检测 REST API 是否可用；不可用时仅允许只读目录检查。
api_available() {
    local auth_args
    auth_args=$(build_curl_auth)
    # shellcheck disable=SC2086
    local http_code
    http_code=$(curl --connect-timeout 5 --max-time 30 -s -o /dev/null -w "%{http_code}" $auth_args "${JENKINS_URL}/pluginManager/api/json?depth=1" 2>/dev/null)
    [[ "$http_code" == "200" ]]
}

# 安装单个插件。REST API 失败时明确返回失败。
install_plugin_api() {
    local plugin_id="$1"
    local plugin_name="$2"
    local plugin_version=latest
    if [[ "$plugin_id" == *@* ]]; then plugin_version="${plugin_id#*@}"; plugin_id="${plugin_id%%@*}"; fi
    local auth_args
    auth_args=$(build_curl_auth)

    log_info "安装: ${plugin_name} (${plugin_id})..."

    local http_code
    local crumb_header
    crumb_header=$(get_jenkins_crumb_header)

    local curl_headers=(-H "Content-Type: text/xml")
    if [[ -n "$crumb_header" ]]; then
        curl_headers+=(-H "$crumb_header")
    fi

    http_code=$(curl --connect-timeout 5 --max-time 30 -sSL -o /dev/null -w "%{http_code}" -X POST \
        $auth_args \
        "${JENKINS_URL}/pluginManager/installNecessaryPlugins" \
        "${curl_headers[@]}" \
        -d "<jenkins><install plugin=\"${plugin_id}@${plugin_version}\" /></jenkins>" 2>/dev/null)

    if [[ "$http_code" == "200" || "$http_code" == "302" ]]; then
        log_success "安装请求已提交: ${plugin_name} (${plugin_id}) [HTTP ${http_code}]"
        return 0
    else
        log_error "REST API 安装请求失败 [HTTP ${http_code}]；不自动修改本地插件目录"
        return 1
    fi
}

# 重启 Jenkins


# ======================== 主流程 ========================

main() {
    command -v python3 >/dev/null || { log_error '缺少 python3'; return 2; }
    export JENKINS_URL
    python3 - <<'PYURL'
import os
import urllib.parse
value = os.environ['JENKINS_URL']
parsed = urllib.parse.urlsplit(value)
if parsed.scheme not in ('http', 'https') or not parsed.hostname or parsed.username or parsed.password or parsed.query or parsed.fragment or any(ord(c) < 32 for c in value):
    raise SystemExit('JENKINS_URL 必须为不含用户信息、查询参数或控制字符的 HTTP(S) 地址')
PYURL
    log_header "Jenkins 插件批量安装脚本 (REST API)"
    log_info "Jenkins URL: $JENKINS_URL"
    log_info "所需插件总数: ${#ALL_REQUIRED[@]}"
    local installed_new_count=0
    local failed_count=0
    echo ""

    if [[ "$MODE" == plan ]]; then
        printf '%s\n' "${ALL_REQUIRED[@]}"
        return 0
    fi
    prepare_curl_auth
    # 0. 检测 REST API 可用性；安装失败不写入本地插件目录。
    local use_api=false
    if api_available; then
        use_api=true
        log_info "REST API 可用，使用 API 安装插件"
    else
        log_warn "REST API 不可用；状态模式可只读检查插件目录，安装模式将返回失败"
        [[ "$MODE" != install ]] || return 1
    fi

    # 1. 获取已安装插件列表
    log_info "正在获取已安装插件列表..."
    local installed_plugins
    installed_plugins=$(get_installed_plugins)

    if [[ -z "$installed_plugins" ]]; then
        log_warn "无法获取已安装插件列表，将尝试安装全部插件"
        installed_plugins=""
    else
        local installed_count
        installed_count=$(echo "$installed_plugins" | grep -c . || true)
        log_info "当前检出的插件数量: $installed_count（目录存在不代表已启用或加载）"
    fi

    # 2. 分类检查
    local already_installed=()
    local need_install=()

    for entry in "${ALL_REQUIRED[@]}"; do
        plugin_id="${entry%%|*}"
        if [[ "$MODE" != install || "$plugin_id" != *@* ]] && echo "$installed_plugins" | grep -Fxq "${plugin_id%%@*}"; then
            already_installed+=("$entry")
        else
            need_install+=("$entry")
        fi
    done

    # 3. 输出状态总览
    log_header "插件状态总览"

    if [[ ${#already_installed[@]} -gt 0 ]]; then
        echo ""
        log_success "已安装 (${#already_installed[@]})："
        for entry in "${already_installed[@]}"; do
            IFS='|' read -r plugin_id plugin_name purpose source <<< "$entry"
            printf "  ${GREEN}✓${NC} %-30s %-25s [%s]\n" "$plugin_name" "($plugin_id)" "$source"
        done
    fi

    if [[ ${#need_install[@]} -gt 0 ]]; then
        echo ""
        log_warn "未安装 (${#need_install[@]})："
        for entry in "${need_install[@]}"; do
            IFS='|' read -r plugin_id plugin_name purpose source <<< "$entry"
            printf "  ${RED}✗${NC} %-30s %-25s [%s]\n" "$plugin_name" "($plugin_id)" "$source"
            echo "       用途: $purpose"
        done
    fi

    [[ "$MODE" != status ]] || return 0

    # 4. 安装缺失插件
    if [[ ${#need_install[@]} -eq 0 ]]; then
        echo ""
        log_success "所有必需插件均已安装！无需额外操作。"
    else
        echo ""
        log_header "开始安装缺失插件"

        local failed_plugins=()

        for entry in "${need_install[@]}"; do
            IFS='|' read -r plugin_id plugin_name purpose source <<< "$entry"
            local ok=false
            if [[ "$use_api" == true ]]; then
                if install_plugin_api "$plugin_id" "$plugin_name"; then
                    ok=true
                fi
            else
                log_error "REST API 不可用，拒绝隐式修改本地插件目录"
            fi
            if $ok; then
                installed_new_count=$((installed_new_count + 1))
            else
                failed_count=$((failed_count + 1))
                failed_plugins+=("$plugin_id|$plugin_name")
            fi
            echo ""
        done

        # 5. 安装结果汇总
        log_header "安装结果"
        log_info "成功提交安装请求: $installed_new_count"
        if [[ $failed_count -gt 0 ]]; then
            log_error "安装失败: $failed_count"
            for fp in "${failed_plugins[@]}"; do
                IFS='|' read -r fid fname <<< "$fp"
                log_error "  - ${fname} (${fid})"
            done
            return 1
        fi

        # 请求已提交；插件加载与重启由实例管理员另行核对。
    fi

    # 7. 后续步骤提示
    echo ""
    log_header "后续步骤"
    log_info "1. 验证插件状态: ${JENKINS_URL}/manage/pluginManager/installed"
    log_info "2. 安装请求与插件加载状态请在 Jenkins 插件页面复核；本脚本不自动重启"
    log_info "3. 需要重启时使用 Jenkins 管理入口或实例管理脚本"
    echo ""
}

usage() {
    cat <<'HELP'
用法: install_jenkins_plugins.sh [--status|--dry-run|--install|--download --output-dir DIR]
       [--plugins id,id@version] [--plugin-manager-jar FILE]
默认只读状态；--dry-run 不联网；--install 显式提交 REST 安装请求，不重启。
--download 使用已安装的 jenkins-plugin-cli 或指定官方插件管理器 JAR 解析依赖，输出到新目录。
认证使用环境变量 JENKINS_USER/JENKINS_TOKEN；不可用时不会自动写入 Jenkins home。
HELP
}
while (($#)); do
    case "$1" in
        --status) MODE=status; shift ;; --dry-run|--plan) MODE=plan; shift ;;
        --install) MODE=install; shift ;; --download) MODE=download; shift ;;
        --output-dir|--plugins|--plugin-manager-jar)
            [[ $# -ge 2 && -n "$2" ]] || { echo "参数 $1 缺少值" >&2; exit 2; }
            case "$1" in
                --output-dir) OUTPUT_DIR="$2" ;; --plugin-manager-jar) PLUGIN_MANAGER_JAR="$2" ;;
                --plugins) IFS=',' read -r -a selected <<< "$2"; ALL_REQUIRED=(); for item in "${selected[@]}"; do
                    [[ "$item" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*(@[A-Za-z0-9_.-]+)?$ ]] || { echo '插件标识无效' >&2; exit 2; }
                    ALL_REQUIRED+=("$item|$item|显式选择|参数")
                done ;;
            esac; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
done
if [[ "$MODE" == download ]]; then
    [[ -n "$OUTPUT_DIR" && ! -e "$OUTPUT_DIR" && -f "$JENKINS_BASE_DIR/jenkins.war" ]] || { echo '下载需要全新输出目录和实例 jenkins.war' >&2; exit 2; }
    if [[ -n "$PLUGIN_MANAGER_JAR" && -f "$PLUGIN_MANAGER_JAR" ]]; then manager=(java -jar "$PLUGIN_MANAGER_JAR")
    elif command -v jenkins-plugin-cli >/dev/null; then manager=(jenkins-plugin-cli)
    else echo '需要已安装的官方插件管理器，不自动下载执行工具' >&2; exit 2; fi
    specs=(); for entry in "${ALL_REQUIRED[@]}"; do specs+=("${entry%%|*}"); done
    "${manager[@]}" --war "$JENKINS_BASE_DIR/jenkins.war" --plugin-download-directory "$OUTPUT_DIR" --plugins "${specs[@]/@/:}"
else
    main
fi
