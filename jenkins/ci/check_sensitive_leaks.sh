#!/usr/bin/env bash
# 只打印命中文件、行号和规则名；不输出匹配内容。
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
exec python3 "$SCRIPT_DIR/check_sensitive_leaks.py" "$@"
