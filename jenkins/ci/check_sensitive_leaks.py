#!/usr/bin/env python3
"""Lightweight local CI checks; findings never contain the matched secret."""
import argparse
import fnmatch
import os
from pathlib import Path
import re
import subprocess
import sys

PATTERNS = [
    ('private-key', re.compile(r'-----BEGIN (?:RSA |EC |OPENSSH |DSA )?PRIVATE KEY-----')),
    ('aws-access-key', re.compile(r'\bAKIA[0-9A-Z]{16}\b')),
    ('slack-token', re.compile(r'\bxox[baprs]-[A-Za-z0-9-]+')),
    ('feishu-webhook', re.compile(r'https://(?:open\.feishu\.cn|open\.larksuite\.com)/open-apis/bot/v2/hook/[A-Za-z0-9-]+')),
    ('literal-secret', re.compile(r'''(?im)^\s*(?:password|secret|api[_-]?key|access[_-]?token)\s*[:=]\s*["']?([A-Za-z0-9_@#%+=./-]{12,})["']?\s*[,;]?\s*$''')),
]
EXCLUDES = ['**/node_modules/**', '**/target/**', '**/dist/**', '**/.git/**', '*.png', '*.jpg', '*.jpeg', '*.gif', '*.svg', '*.jar', '*.gz', '*.zip']


def findings(root, excludes=()):
    result = subprocess.run(['git', '-C', str(root), 'ls-files', '-z', '--cached', '--others', '--exclude-standard'], capture_output=True)
    if result.returncode:
        raise ValueError('需要 Git 项目；拒绝静默跳过检查')
    skipped = []
    for raw in sorted(set(result.stdout.split(b'\0')) - {b''}):
        relative = os.fsdecode(raw)
        if any(fnmatch.fnmatch(relative, pattern) or fnmatch.fnmatch('/' + relative, pattern) for pattern in EXCLUDES + list(excludes)):
            continue
        path = root / relative
        if path.is_symlink() or not path.is_file():
            continue
        if path.stat().st_size > 5 * 1024 * 1024:
            skipped.append(relative)
            continue
        data = path.read_bytes()
        if b'\0' in data:
            continue
        text = data.decode('utf-8', errors='replace')
        for label, expression in PATTERNS:
            for match in expression.finditer(text):
                yield (relative, text.count('\n', 0, match.start()) + 1, label)
    if skipped:
        raise ValueError(f'{len(skipped)} 个文本候选超过 5 MiB；请显式排除或拆分，避免误报检查完成')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--project-dir', default='.')
    parser.add_argument('--exclude', action='append', default=[])
    args = parser.parse_args()
    try:
        root = Path(args.project_dir).resolve()
        items = list(findings(root, args.exclude))
    except (OSError, ValueError):
        print('本地配置检查无法完成：检查 Git 项目、文件权限或大文件排除规则', file=sys.stderr)
        return 2
    for path, line, rule in items[:100]:
        print(f'{path!r}:{line}: {rule}（内容已隐藏）', file=sys.stderr)
    if items:
        print(f'配置检查失败：共 {len(items)} 处命中；请人工复核', file=sys.stderr)
        return 1
    print('本地配置检查通过；本工具为有限规则检查')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
