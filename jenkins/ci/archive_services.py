#!/usr/bin/env python3
"""Stage the selected current Maven service packages and a SHA256 manifest."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile


def stage(workspace, services, output):
    workspace = workspace.resolve()
    output = output.resolve()
    if output == workspace or workspace not in output.parents:
        raise ValueError('制品目录必须位于当前工作区的独立子目录')
    if output.exists() and (not output.is_dir() or any(output.iterdir())):
        raise ValueError('制品目标已存在且非空，拒绝混入旧制品')
    selected = []
    for line in services.read_text().splitlines():
        if not line.strip():
            continue
        parts = line.split('\t')
        if len(parts) != 4 or not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.-]*', parts[2]):
            raise ValueError('服务清单格式无效')
        target = (workspace / parts[1] / 'target').resolve()
        if workspace not in target.parents:
            raise ValueError('模块路径超出工作区')
        properties = target / 'maven-archiver/pom.properties'
        values = dict(row.split('=', 1) for row in properties.read_text().splitlines() if '=' in row and not row.startswith('#')) if properties.is_file() else {}
        version = values.get('version', '')
        candidates = list(target.glob(parts[2] + '-*-bin.tar.gz'))
        if version:
            candidates = [path for path in candidates if path.name == parts[2] + '-' + version + '-bin.tar.gz']
        if len(candidates) != 1 or not candidates[0].is_file() or workspace not in candidates[0].resolve().parents:
            raise ValueError('无法唯一确认服务当前发布包: ' + parts[2])
        if not re.fullmatch(r'[A-Za-z0-9_.+-]+', candidates[0].name):
            raise ValueError('制品文件名无效')
        selected.append(candidates[0])
    if not selected or len({p.name for p in selected}) != len(selected):
        raise ValueError('服务清单为空或制品名称重复')
    output.parent.mkdir(parents=True, exist_ok=True)
    pending = Path(tempfile.mkdtemp(prefix='.artifacts-', dir=output.parent))
    try:
        checksums = []
        for path in selected:
            destination = pending / path.name
            shutil.copy2(path, destination)
            value = hashlib.sha256()
            with destination.open('rb') as stream:
                for block in iter(lambda: stream.read(1024 * 1024), b''):
                    value.update(block)
            checksums.append(value.hexdigest() + '  ' + destination.name)
        (pending / 'SHA256SUMS').write_text('\n'.join(checksums) + '\n')
        shutil.copyfile(services, pending / 'services.tsv')
        os.replace(pending, output)
    finally:
        if pending.exists():
            shutil.rmtree(pending)
    return len(selected)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--workspace', default='.')
    parser.add_argument('--services', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    try:
        count = stage(Path(args.workspace), args.services, args.output)
    except (OSError, ValueError) as exc:
        print('制品归档失败: ' + str(exc), file=sys.stderr)
        return 1
    print(f'已准备 {count} 个当前服务制品及 SHA256 清单')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
