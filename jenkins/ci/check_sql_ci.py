#!/usr/bin/env python3
import argparse
import re
import sys
from pathlib import Path


ERROR_PATTERNS = [
    ("SELECT *", re.compile(r"\bSELECT\s+\*", re.IGNORECASE)),
    ("ORDER BY RAND()", re.compile(r"\bORDER\s+BY\s+RAND\s*\(", re.IGNORECASE)),
    ("TRUNCATE TABLE", re.compile(r"\bTRUNCATE\s+TABLE\b", re.IGNORECASE)),
    ("DROP TABLE", re.compile(r"\bDROP\s+TABLE\b", re.IGNORECASE)),
    ("CHARSET=utf8", re.compile(r"\bCHARSET\s*=\s*utf8\b", re.IGNORECASE)),
]


def strip_comments(sql: str) -> str:
    pattern = r"'(?:''|\\.|[^'\\])*'|\"(?:\"\"|\\.|[^\"\\])*\"|`(?:``|[^`])*`|/\*.*?\*/|--[^\n]*"
    def replace(match):
        value = match.group()
        return ''.join('\n' if char == '\n' else ' ' for char in value) if value.startswith(('/*', '--')) else value
    return re.sub(pattern, replace, sql, flags=re.DOTALL)


def mask_literals(sql: str) -> str:
    return re.sub(r"'(?:''|\\.|[^'\\])*'|\"(?:\"\"|\\.|[^\"\\])*\"|`(?:``|[^`])*`", lambda match: ''.join('\n' if char == '\n' else ' ' for char in match.group()), sql, flags=re.DOTALL)


def split_statements(sql: str) -> list[str]:
    statements = []
    current = []
    in_single = False
    in_double = False
    escaped = False

    for ch in sql:
        current.append(ch)
        if escaped:
            escaped = False
            continue
        if ch == "\\":
            escaped = True
            continue
        if ch == "'" and not in_double:
            in_single = not in_single
        elif ch == '"' and not in_single:
            in_double = not in_double
        elif ch == ";" and not in_single and not in_double:
            statements.append("".join(current))
            current = []

    tail = "".join(current).strip()
    if tail:
        statements.append(tail)
    return statements


def line_for_offset(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def validate_sql_file(path: Path, strict_comments: bool) -> list[str]:
    raw = path.read_text(encoding="utf-8")
    sql = strip_comments(raw)
    findings = []

    for label, pattern in ERROR_PATTERNS:
        for match in pattern.finditer(mask_literals(sql)):
            findings.append(f"{path}:{line_for_offset(sql, match.start())}: forbidden pattern: {label}")

    for statement in split_statements(sql):
        normalized = re.sub(r"\s+", " ", mask_literals(statement).strip())
        if re.match(r"^(UPDATE|DELETE\s+FROM)\b", normalized, re.IGNORECASE):
            if not re.search(r"\bWHERE\b", normalized, re.IGNORECASE):
                first_line = statement.splitlines()[0] if statement.splitlines() else normalized
                findings.append(f"{path}: UPDATE/DELETE without WHERE: {first_line[:120]}")

    if strict_comments:
        for match in re.finditer(r"\bCREATE\s+TABLE\b.*?;", sql, re.IGNORECASE | re.DOTALL):
            ddl = match.group(0)
            if not re.search(r"\)\s*(ENGINE|COMMENT|DEFAULT|CHARSET|COLLATE|;)", ddl, re.IGNORECASE):
                continue
            if not re.search(r"\bCOMMENT\s*=\s*'[^']+'", ddl, re.IGNORECASE):
                findings.append(f"{path}:{line_for_offset(sql, match.start())}: table missing COMMENT")
            for line_no, line in enumerate(ddl.splitlines(), start=line_for_offset(sql, match.start())):
                stripped = line.strip()
                if stripped.startswith("`") and " COMMENT " not in stripped.upper():
                    findings.append(f"{path}:{line_no}: column missing COMMENT: {stripped[:120]}")

    return findings


def main() -> int:
    parser = argparse.ArgumentParser(description="Lightweight CI SQL review gate")
    parser.add_argument("--sql-dir", default="sql", help="SQL directory")
    parser.add_argument("--strict-comments", action="store_true", help="enforce table/column COMMENT coverage")
    args = parser.parse_args()

    sql_dir = Path(args.sql_dir)
    files = sorted(p for p in sql_dir.rglob("*.sql") if p.is_file())
    if not files:
        print(f"No SQL files found under {sql_dir}", file=sys.stderr)
        return 1

    findings = []
    for path in files:
        findings.extend(validate_sql_file(path, args.strict_comments))

    if findings:
        print("SQL CI review failed:", file=sys.stderr)
        for finding in findings[:200]:
            print(f"  - {finding}", file=sys.stderr)
        if len(findings) > 200:
            print(f"  ... {len(findings) - 200} more findings", file=sys.stderr)
        return 1

    print(f"SQL CI review passed: {len(files)} files")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
