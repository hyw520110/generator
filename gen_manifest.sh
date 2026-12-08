#!/usr/bin/env bash
# 文件级部署清单工具：生成交付物 hash 清单并对比差异。
# 用途：docker cp / rsync 只传输实际变化的文件，实现细粒度增量部署。
#
# 关键点：app jar（lib/<serviceName>.jar）使用内容 hash——按 jar 内
# 条目名+条目内容排序哈希，忽略 ZIP 条目时间戳。同源码重打的 jar
# 字节不同但内容相同，内容 hash 一致，不会产生假差异、不会重复传输。
# 其余文件（依赖 jar、conf 配置、脚本）本身是稳定产物，文件 hash 即可。
#
# 清单格式：relpath<TAB>hash，按路径排序，可直接 diff。
#
# 用法:
#   gen_manifest.sh --dir <解压目录> --service-name <服务名> [--output FILE]
#       扫描目录生成清单（stdout 或 --output 指定文件）
#   gen_manifest.sh --diff <旧清单> <新清单>
#       输出新清单中 hash 不同或新增的相对路径（每行一个）；
#       旧清单中已删除的路径不输出（由 rsync --delete 处理）
set -euo pipefail

usage() {
    cat <<'EOF'
用法:
  gen_manifest.sh --dir DIR --service-name NAME [--output FILE]
      生成交付物 hash 清单（relpath<TAB>hash，排序输出）
  gen_manifest.sh --diff OLD NEW
      输出发生变化或新增的文件相对路径，每行一个

说明:
  lib/<service-name>.jar 采用内容 hash（忽略 jar 条目时间戳），
  同源码重打不产生假差异；其余文件使用文件级 sha256。
EOF
}

# 哈希命令探测（与 deploy.sh 保持一致的回退顺序）
HASH_CMD=""
if command -v sha256sum >/dev/null 2>&1; then
    HASH_CMD="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
    HASH_CMD="shasum -a 256"
elif command -v md5sum >/dev/null 2>&1; then
    HASH_CMD="md5sum"
elif command -v md5 >/dev/null 2>&1; then
    HASH_CMD="md5 -q"
else
    echo '[ERROR] 未找到支持的哈希命令 (sha256sum/shasum/md5sum/md5)' >&2
    exit 1
fi

hash_file() {
    # stdin 读取内容，输出 hash（避免依赖路径拼接）
    $HASH_CMD | awk '{print $1}'
}

content_hash_jar() {
    # jar 内容 hash：排序条目名 + 各条目内容 hash 的组合。
    # 忽略 ZIP 时间戳，同源码重打结果稳定。
    local jar="$1"
    if ! command -v python3 >/dev/null 2>&1; then
        # 无 python3 时回退文件 hash（安全方向：可能多传不会漏传）
        printf '[WARN] python3 不可用，%s 回退文件 hash\n' "$jar" >&2
        $HASH_CMD "$jar" | awk '{print $1}'
        return 0
    fi
    python3 - "$jar" <<'PY'
import sys, zipfile, hashlib
path = sys.argv[1]
h = hashlib.sha256()
with zipfile.ZipFile(path) as z:
    for name in sorted(z.namelist()):
        h.update(name.encode('utf-8'))
        h.update(b'\0')
        h.update(hashlib.sha256(z.read(name)).digest())
        h.update(b'\0')
print(h.hexdigest())
PY
}

gen_manifest() {
    local dir="$1" service="$2" app_jar=""
    [[ -d "$dir" ]] || { echo "[ERROR] 目录不存在: $dir" >&2; exit 1; }
    app_jar="$dir/lib/${service}.jar"
    [[ -f "$app_jar" ]] || app_jar=""
    # 遍历交付物，跳过清单自身与部署状态文件
    find "$dir" -type f \
        ! -path '*/.deploy-files/*' ! -name '.deploy-files.manifest' \
        ! -name '.deploy.manifest' \
        -print0 | sort -z | while IFS= read -r -d '' f; do
        local rel="${f#"$dir"/}"
        local h
        if [[ -n "$app_jar" && "$f" == "$app_jar" ]]; then
            h=$(content_hash_jar "$f")
        else
            h=$($HASH_CMD "$f" | awk '{print $1}')
        fi
        printf '%s\t%s\n' "$rel" "$h"
    done
}

diff_manifests() {
    # 输出新清单中 hash 不同或新增的路径（旧清单缺失的删除项不输出）
    awk '
        NR == FNR { old[$1] = $2; next }
        {
            if (!($1 in old) || old[$1] != $2) print $1
        }
    ' "$1" "$2"
}

MODE="${1:-}"; [[ $# -eq 0 ]] || shift
case "$MODE" in
    --diff)
        [[ $# -eq 2 ]] || { usage >&2; exit 1; }
        diff_manifests "$1" "$2"
        ;;
    --dir)
        [[ $# -ge 1 ]] || { usage >&2; exit 1; }
        DIR="$1"; shift
        SERVICE=""
        OUTPUT=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --service-name) [[ $# -ge 2 ]] || { usage >&2; exit 1; }; SERVICE="$2"; shift 2 ;;
                --output) [[ $# -ge 2 ]] || { usage >&2; exit 1; }; OUTPUT="$2"; shift 2 ;;
                *) usage >&2; exit 1 ;;
            esac
        done
        [[ -n "$SERVICE" ]] || { usage >&2; exit 1; }
        [[ "$SERVICE" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || { echo "[ERROR] 服务名格式无效: $SERVICE" >&2; exit 1; }
        tmp=$(mktemp)
        gen_manifest "$DIR" "$SERVICE" > "$tmp"
        if [[ -n "$OUTPUT" ]]; then
            sort "$tmp" > "$OUTPUT"
            rm -f "$tmp"
        else
            sort "$tmp"
            rm -f "$tmp"
        fi
        ;;
    -h|--help|help) usage; exit 0 ;;
    *) usage >&2; exit 1 ;;
esac
