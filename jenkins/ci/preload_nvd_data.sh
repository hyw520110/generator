#!/usr/bin/env bash
# 维护项目依赖检查缓存；默认增量更新，清空和扫描需要显式选择。
set -euo pipefail
PROJECT_DIR="$PWD"
DATA_DIRECTORY="${DATA_DIRECTORY:-${XDG_CACHE_HOME:-$HOME/.cache}/dependency-check}"
DC_VERSION="${DEPENDENCY_CHECK_VERSION:-13.0.0}"
ACTION=update-only
DRY_RUN=false
CVSS=7
SUPPRESSIONS=''
OUTPUT_DIR=''
usage() {
    cat <<'EOF'
用法: preload_nvd_data.sh [--project-dir DIR] [--data-dir DIR] [--version VERSION]
       [--scan --cvss NUMBER --suppressions FILE --output-dir DIR | --purge] [--dry-run]
默认只更新缓存；--scan 聚合扫描依赖；--purge 仅清空指定缓存。失败返回非零。
NVD_API_KEY 只通过环境变量读取，不写入命令参数或输出。
MAVEN_COMMAND 可指定已安装的 Maven/mvnd；不自动下载构建工具。
EOF
}
while (($#)); do
    case "$1" in
        --project-dir|--data-dir|--version|--cvss|--suppressions|--output-dir)
            [[ $# -ge 2 && -n "$2" ]] || { echo "参数 $1 缺少值" >&2; exit 2; }
            case "$1" in
                --project-dir) PROJECT_DIR="$2" ;; --data-dir) DATA_DIRECTORY="$2" ;;
                --version) DC_VERSION="$2" ;; --cvss) CVSS="$2" ;;
                --suppressions) SUPPRESSIONS="$2" ;; --output-dir) OUTPUT_DIR="$2" ;;
            esac; shift 2 ;;
        --scan) [[ "$ACTION" == update-only ]] || { echo '不能组合多个动作' >&2; exit 2; }; ACTION=aggregate; shift ;;
        --purge) [[ "$ACTION" == update-only ]] || { echo '不能组合多个动作' >&2; exit 2; }; ACTION=purge; shift ;;
        --dry-run) DRY_RUN=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
done
[[ "$DC_VERSION" =~ ^[0-9]+(\.[0-9]+)*([-A-Za-z0-9.]+)?$ ]] || { echo '插件版本无效' >&2; exit 2; }
PROJECT_DIR=$(cd "$PROJECT_DIR" && pwd -P)
[[ -f "$PROJECT_DIR/pom.xml" ]] || { echo '项目目录缺少 pom.xml' >&2; exit 2; }
[[ -z "$SUPPRESSIONS" || -f "$SUPPRESSIONS" ]] || { echo '抑制模板不存在' >&2; exit 2; }
python3 - "$DATA_DIRECTORY" "$PROJECT_DIR" "$CVSS" <<'PY'
import os, pathlib, sys
cache, project = map(lambda p: pathlib.Path(p).resolve(), sys.argv[1:3])
if cache == pathlib.Path('/') or cache == pathlib.Path.home().resolve() or cache == project or cache in project.parents:
    raise SystemExit('拒绝使用根目录、用户主目录或项目目录及其祖先作为缓存')
try:
    value = float(sys.argv[3])
    assert 0 <= value <= 10
except (ValueError, AssertionError):
    raise SystemExit('CVSS 必须介于 0 和 10')
PY
tool="${MAVEN_COMMAND:-auto}"
if [[ "$tool" == auto ]]; then tool=$(command -v mvn || command -v mvnd || true); fi
tool=$(command -v "$tool" 2>/dev/null || true)
[[ -n "$tool" && -x "$tool" ]] || { echo '需要已安装的 Maven 或 mvnd' >&2; exit 2; }
args=(-B -ntp "org.owasp:dependency-check-maven:$DC_VERSION:$ACTION" "-DdataDirectory=$DATA_DIRECTORY" -Dflatten.skip=true -DnvdApiKeyEnvironmentVariable=NVD_API_KEY -DnvdMaxRetryCount=3 -DfailOnError=true)
if [[ "$ACTION" == aggregate ]]; then
    args+=("-DfailBuildOnCVSS=$CVSS" -Dformat=ALL -DskipTestScope=true)
    [[ -z "$SUPPRESSIONS" ]] || args+=("-DsuppressionFile=$SUPPRESSIONS")
    [[ -z "$OUTPUT_DIR" ]] || args+=("-Dodc.outputDirectory=$OUTPUT_DIR")
fi
if [[ "$DRY_RUN" == true ]]; then printf '计划: '; printf '%q ' "$tool" "${args[@]}"; printf '\n'; exit 0; fi
cd "$PROJECT_DIR"
printf '执行依赖检查动作: %s；缓存: %s\n' "$ACTION" "$DATA_DIRECTORY"
if "$tool" "${args[@]}"; then
    echo '依赖检查动作完成'
else
    result=$?
    printf '依赖检查失败，退出码: %s\n' "$result" >&2
    exit "$result"
fi
