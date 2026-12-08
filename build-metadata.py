#!/usr/bin/env python3
"""Local Maven metadata operations; invoked by package.sh, with no network access."""
import sys

def java_requirements():
    from pathlib import Path
    import os
    import re
    import shlex
    import sys
    import xml.etree.ElementTree as ET
    
    path = Path(sys.argv[1]).resolve()
    selectors = (sys.argv[2] if sys.argv[2] != 'dev' else '') + ',' + sys.argv[3]
    settings = Path(sys.argv[4]).expanduser() if sys.argv[4] else Path.home() / '.m2/settings.xml'
    def xml(file):
        tree = ET.parse(file).getroot()
        for item in tree.iter():
            item.tag = item.tag.split('}')[-1]
        return tree
    if settings.is_file():
        selectors += ',' + ','.join(p.text or '' for p in xml(settings).findall('./activeProfiles/activeProfile'))
    tokens = shlex.split(os.environ.get('MAVEN_ARGS', ''))
    config = path.parent / '.mvn/maven.config'
    if config.is_file():
        tokens += shlex.split(config.read_text(), comments=True)
    for index, token in enumerate(tokens):
        if token == '-P' and index + 1 < len(tokens): selectors += ',' + tokens[index + 1]
        elif token.startswith('-P'): selectors += ',' + token[2:]
    active = {p.strip().lstrip('?') for p in selectors.split(',') if p.strip() and not p.strip().startswith(('!', '-'))}
    inactive = {p.strip()[1:] for p in selectors.split(',') if p.strip().startswith(('!', '-'))}
    properties = {}
    models = []
    seen = set()
    uncertain = False
    def load(file):
        nonlocal uncertain
        if file in seen: raise ValueError('POM parent cycle')
        seen.add(file)
        tree = xml(file)
        parent = tree.find('parent')
        if parent is not None:
            relative = parent.findtext('relativePath', '../pom.xml')
            candidate = (file.parent / relative).resolve() if relative else None
            if candidate and candidate.is_file(): load(candidate)
        for item in tree.findall('./properties/*'): properties[item.tag] = item.text or ''
        profiles = tree.findall('./profiles/profile')
        explicit = any(p.findtext('id') in active - inactive for p in profiles)
        for profile in profiles:
            name = profile.findtext('id')
            activation = profile.find('activation')
            selected = name in active - inactive or (not explicit and name not in inactive and profile.findtext('./activation/activeByDefault') == 'true')
            if activation is not None and name not in active and any(p.tag != 'activeByDefault' for p in activation): uncertain = True
            if selected:
                for item in profile.findall('./properties/*'): properties[item.tag] = item.text or ''
                models.append(profile)
        models.append(tree)
    load(path)
    for token in tokens + shlex.split(os.environ.get('MAVEN_OPTS', '')):
        if token.startswith('-D') and '=' in token: key, value = token[2:].split('=', 1); properties[key] = value
    def resolve(value):
        for _ in range(10):
            replaced = re.sub(r'\$\{([^}]+)\}', lambda m: properties.get(m[1], m[0]), value or '')
            if replaced == value: break
            value = replaced
        return value or ''
    versions = []
    for tree in models:
        parent = tree.find('parent')
        if parent is not None and resolve(parent.findtext('groupId')) == 'org.springframework.boot': versions.append(resolve(parent.findtext('version')))
        for dependency in tree.findall('./dependencyManagement/dependencies/dependency'):
            if resolve(dependency.findtext('groupId')) == 'org.springframework.boot' and resolve(dependency.findtext('artifactId')) == 'spring-boot-dependencies': versions.append(resolve(dependency.findtext('version')))
        for dependency in tree.findall('./dependencies/dependency') + tree.findall('./build/plugins/plugin'):
            if resolve(dependency.findtext('groupId')) == 'org.springframework.boot': versions.append(resolve(dependency.findtext('version')))
    minimum = 0
    for name in ('java.version', 'maven.compiler.release', 'maven.compiler.source', 'maven.compiler.target'):
        value = resolve(properties.get(name, ''))
        if re.fullmatch(r'(?:1\.)?\d+', value): minimum = max(minimum, int(value[2:] if value.startswith('1.') else value))
    if uncertain:
        # 无法在不执行 Maven 的前提下完整判断动态 activation，不猜测其有效版本。
        versions = []
    for value in versions:
        if value.startswith('2.'): minimum = max(minimum, 8)
        elif value.startswith(('3.', '4.')): minimum = max(minimum, 17)
    print(str(minimum) + '\t' + (','.join(sorted(set(versions))) or '-'))


def plan():
    import hashlib
    import json
    import os
    from pathlib import Path
    import subprocess
    import sys
    import xml.etree.ElementTree as ET
    
    root = Path(sys.argv[1]).resolve()
    home = Path(sys.argv[2]).resolve()
    context = list(sys.argv[3:13]) + [sys.argv[14], os.environ.get('MAVEN_OPTS', '')]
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
        for folder in models:
            for pattern in ('*.sh', '*.bat', '*.md', 'assembly.xml'):
                config.extend(folder.glob(pattern))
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
            # 包括资源复制插件明确声明的输入，例如 frontend 启停脚本；不把 target 当源输入。
            for resource in tree.findall('.//resource'):
                value = resource.findtext('directory', '').replace('${project.basedir}', str(folder)).replace('${basedir}', str(folder)).replace('${project.build.directory}', str(folder / 'target'))
                if not value:
                    continue
                if '${' in value:
                    raise ValueError('dynamic resource directory')
                directory = (folder / value).resolve()
                if directory == folder / 'target' or folder / 'target' in directory.parents:
                    continue
                if directory != root and root not in directory.parents:
                    raise ValueError('external resource directory')
                patterns = [p.text for p in resource.findall('./includes/include')] or ['**/*']
                for pattern in patterns:
                    sources.extend(p for p in directory.glob(pattern) if p.is_file())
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
        # 成功快照列出的任一制品缺失或被替换，都需要重新构建所属模块。
        for name in modules:
            target = (root / name / 'target').resolve()
            for record in previous.get('artifacts', {}).get(name, []):
                path = (root / record['path']).resolve()
                try:
                    stat = path.stat()
                    if target not in path.parents or not path.is_file() or [stat.st_size, stat.st_mtime_ns] != record['stat']:
                        missing.add(name)
                except OSError:
                    missing.add(name)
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
    except (OSError, ValueError, ET.ParseError, KeyError, TypeError, AttributeError):
        # 不能可靠判断时只回退全量构建，不写状态。
        print('\n\nall')


def snapshot():
    import json
    from pathlib import Path
    import sys
    root = Path(sys.argv[1])
    snapshot = json.load(sys.stdin)
    snapshot["artifacts"] = {}
    for name in snapshot["modules"]:
        target = root / name / "target"
        files = sorted({p for pattern in ("*.jar", "*.war", "*.zip", "*.tar.gz") for p in target.glob(pattern) if p.is_file()})
        snapshot["artifacts"][name] = [{"path": str(p.relative_to(root)), "stat": [p.stat().st_size, p.stat().st_mtime_ns]} for p in files]
    json.dump(snapshot, sys.stdout, sort_keys=True)


def jar():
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


def signature():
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


def profile():
    import sys
    import xml.etree.ElementTree as ET
    root = ET.parse(sys.argv[1]).getroot()
    for item in root.iter():
        item.tag = item.tag.split('}')[-1]
    ids = {p.findtext('id') for p in root.findall('./profiles/profile')}
    matches = [name for name in sys.argv[2:] if name in ids]
    if len(matches) != 1:
        raise SystemExit('POM 必须明确声明一个对应 profile: ' + ', '.join(sys.argv[2:]))
    print(matches[0])


def sort_modules():
    from pathlib import Path
    import re
    import xml.etree.ElementTree as ET
    root = Path(sys.argv[1]).resolve()
    active = {p for p in (('' if sys.argv[2] == 'dev' else sys.argv[2]) + ',' + sys.argv[3]).split(',') if p}
    rows = [line.split('\t') for line in sys.stdin.read().splitlines() if line.strip()]
    models, coordinates, properties = {}, {}, {}
    def expand(value, props):
        for _ in range(10):
            replaced = re.sub(r'\$\{([^}]+)\}', lambda m: props.get(m[1], m[0]), value or '')
            if replaced == value: break
            value = replaced
        return value or ''
    def read(folder, inherited):
        folder = folder.resolve()
        if folder in models: return
        if folder != root and root not in folder.parents: raise ValueError('模块路径超出项目')
        tree = ET.parse(folder / 'pom.xml').getroot()
        for item in tree.iter(): item.tag = item.tag.split('}')[-1]
        props = dict(inherited)
        props.update({p.tag: p.text or '' for p in tree.findall('./properties/*')})
        profile_nodes = tree.findall('./profiles/profile')
        explicit = any(p.findtext('id') in active for p in profile_nodes)
        selected = [p for p in profile_nodes if p.findtext('id') in active or (not explicit and p.findtext('./activation/activeByDefault') == 'true')]
        for p in selected: props.update({v.tag:v.text or '' for v in p.findall('./properties/*')})
        group = expand(tree.findtext('groupId') or tree.findtext('./parent/groupId'), props)
        artifact = expand(tree.findtext('artifactId'), props)
        props.update({'project.groupId':group,'project.artifactId':artifact})
        key = (group, artifact)
        if key in coordinates: raise ValueError('模块坐标重复: ' + ':'.join(key))
        coordinates[key] = folder
        models[folder] = (tree, selected)
        properties[folder] = props
        for node in [tree] + selected:
            for item in node.findall('./modules/module'): read(folder / expand(item.text, props), props)
    read(root, {})
    services = {}
    for row in rows:
        if len(row) < 4 or len(row) > 5 or not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.-]*', row[2]): raise ValueError('服务清单格式无效')
        folder = (root / row[1]).resolve()
        if folder not in models or row[2] in services: raise ValueError('服务清单模块不存在或名称重复')
        services[row[2]] = (folder, row)
    graph = {folder:set() for folder in models}
    api_providers = {}
    for name, (folder, _) in services.items():
        props = properties[folder]
        api = (name[:-8] if name.endswith('-service') else name) + '-api'
        api_providers[(props['project.groupId'],api)] = folder
    for folder, (tree, selected) in models.items():
        props = properties[folder]
        for node in [tree] + selected:
            for dependency in node.findall('./dependencies/dependency'):
                if dependency.findtext('scope','compile') not in ('compile','runtime'): continue
                key = (expand(dependency.findtext('groupId'), props),expand(dependency.findtext('artifactId'), props))
                for target in (coordinates.get(key), api_providers.get(key)):
                    if target is not None and target != folder: graph[folder].add(target)
    def closure(node, visiting, done):
        if node in visiting: raise ValueError('模块/服务依赖存在环: ' + str(node.relative_to(root)))
        if node in done: return done[node]
        result=set()
        for dependency in graph[node]: result.add(dependency); result.update(closure(dependency,visiting|{node},done))
        done[node]=result
        return result
    done={}
    dependencies={name:{other for other,(path,_) in services.items() if path in closure(folder,set(),done)} for name,(folder,_) in services.items()}
    emitted=set()
    while len(emitted)<len(services):
        ready=[name for name in services if name not in emitted and dependencies[name] <= emitted]
        if not ready: raise ValueError('服务依赖存在环')
        for name in ready:
            emitted.add(name)
            print(str(len(emitted))+'\t'+'\t'.join(services[name][1][1:]))


def main():
    actions = {"java-requirements": java_requirements, "plan": plan, "snapshot": snapshot, "jar": jar, "signature": signature, "profile": profile, "sort": sort_modules}
    if len(sys.argv) < 2 or sys.argv[1] not in actions:
        raise SystemExit("unknown metadata operation")
    action = sys.argv.pop(1)
    actions[action]()


if __name__ == "__main__":
    main()
