"""Create the release deliverables, Discord icon and combined ZIP after verification."""
from pathlib import Path
import argparse
import base64
from datetime import datetime, timezone
import hashlib
import json
import os
import re
import subprocess
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parent.parent


def sha(file):
    h = hashlib.sha256()
    with file.open('rb') as stream:
        while chunk := stream.read(1024 * 1024):
            h.update(chunk)
    return h.hexdigest()


def copy_verified(source, destination):
    temporary = destination.with_name(destination.name + '.tmp')
    with source.open('rb') as stream, temporary.open('wb', buffering=0) as target:
        while chunk := stream.read(1024 * 1024):
            remaining = memoryview(chunk)
            while remaining:
                written = target.write(remaining)
                if not written:
                    raise OSError('short write made no progress')
                remaining = remaining[written:]
        os.fsync(target.fileno())
    require_cond(temporary.stat().st_size == source.stat().st_size, 'copied file size mismatch')
    require_cond(sha(temporary) == sha(source), 'copied file hash mismatch')
    os.replace(temporary, destination)


def require_cond(cond, message='packaging check failed'):
    if not cond:
        raise RuntimeError(str(message))


REPORTS = ('node-tests.txt', 'syntax.txt', 'native-tests.txt', 'pe-verification.json',
           'windows-entry-test.txt', 'ui-resource-audit.json')
REFERENCE_DOCS = ('DESIGN.md', 'BUILD.md', 'SECURITY.md', 'ERROR-CODES.md')
PRIVATE_DATA = re.compile(
    r'(?i)(?:[a-z]:[\\/]Users[\\/]|/(?:Users|home)/[^/\s]+/|'
    r'gh[pousr]_[a-z0-9]{30,}|github_pat_[\w]{30,}|sb_secret_[\w-]{16,}|'
    r'-----BEGIN [A-Z ]*PRIVATE KEY|(?:authorization|cookie):\s*\S+|'
    r'https?://[^/\s]+:[^/\s]+@|[\w.+-]+@[\w.-]+\.[a-z]{2,})'
)


def write_materials(destination, verification, validation, changes, guide):
    """Publish only the reviewed version section, reference manuals and named test reports."""
    version = validation['version']
    status = (ROOT / 'docs/DEVELOPMENT-STATUS.md').read_text(encoding='utf-8')
    marker = f'<!-- release:v{version} -->'
    end = '<!-- /release -->'
    require_cond(status.count('<!-- release:') == status.count(marker) == status.count(end) == 1, 'missing or duplicate release section')
    record, closing, _ = status.split(marker)[1].partition(end)
    require_cond(closing and record.strip() and changes.startswith(f'# {version}\n'), 'missing release records')
    headings = re.findall(r'^## v(\d+\.\d+\.\d+)\b', record, re.M)
    require_cond(headings and set(headings) == {version}, 'mixed release versions')
    require_cond(validation['nativeMock'], 'missing native test results')
    tests = validation['nodeTests']
    index = f"""# Favecus Player v{version} 開発資料・検証記録

対象は {validation['platform']} の {validation['profile']} 版です。
生成元コミットは {validation['sourceCommit'] or 'Git情報なし'} です。

- [この版の変更点](docs/CHANGES.md) と [開発・確認記録](docs/DEVELOPMENT-STATUS.md)
- [設計](docs/DESIGN.md)・[ビルド手順](docs/BUILD.md)・[セキュリティ](docs/SECURITY.md)・[エラー一覧](docs/ERROR-CODES.md)
- [操作ガイド](docs/GUIDE.html)
- [検証結果とソースのハッシュ](verification/Validation.json) と [Nodeテストの詳細](verification/node-tests.txt)

Node テスト {tests['tests']} 件中 {tests['pass']} 件成功、{tests['fail']} 件失敗、{tests['skipped']} 件スキップ。
verification/ には構文、画面リソース、Windows 実行ファイル、模擬起動とネイティブ処理の結果を収録しています。
iOS、実機、外部サービスの確認範囲は開発・確認記録を参照してください。記載のない項目は未確認です。
"""
    entries = {
        'README.md': index.encode(),
        'docs/CHANGES.md': (changes + '\n').encode(),
        'docs/DEVELOPMENT-STATUS.md': (f'# v{version} 開発・確認記録\n\n' + record.strip() + '\n').encode(),
        'docs/GUIDE.html': guide.read_bytes(),
        'verification/Validation.json': (json.dumps(validation, ensure_ascii=False, indent=2) + '\n').encode(),
    }
    for folder, parent, names in (('docs', ROOT / 'docs', REFERENCE_DOCS), ('verification', verification, REPORTS)):
        for name in names:
            file = parent / name
            require_cond(not file.is_symlink() and file.is_file(), f'invalid release input: {name}')
            entries[f'{folder}/{name}'] = file.read_bytes()
    for name, data in entries.items():
        require_cond(data.strip() and not PRIVATE_DATA.search(data.decode('utf-8')), f'review release input: {name}')
    entries['SHA256SUMS.txt'] = ''.join(
        f'{hashlib.sha256(data).hexdigest()}  {name}\n' for name, data in sorted(entries.items())
    ).encode()
    with tempfile.TemporaryDirectory(dir=destination.parent) as tmp:
        staged = Path(tmp) / destination.name
        with zipfile.ZipFile(staged, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
            for name, data in entries.items():
                archive.writestr(name, data)
        with zipfile.ZipFile(staged) as archive:
            require_cond(archive.namelist() == list(entries) and all(
                archive.read(name) == data for name, data in entries.items()), 'materials ZIP mismatch')
        os.replace(staged, destination)



def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--windows', type=Path, required=True)
    parser.add_argument('--verification', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--profile', choices=('full', 'patch'), default='full')
    parser.add_argument('--platform', choices=('windows-x64',), default='windows-x64')
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    version = json.loads((ROOT / 'package.json').read_text(encoding='utf-8'))['version']
    source_commit = source_tree = None
    if (ROOT / '.git').exists():
        require_cond(not subprocess.check_output(['git', 'status', '--porcelain', '--untracked-files=all'], cwd=ROOT).strip(), 'Commit the release source before packaging')
        source_commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
        source_tree = subprocess.check_output(['git', 'rev-parse', 'HEAD^{tree}'], cwd=ROOT, text=True).strip()
    pe = json.loads((args.verification / 'pe-verification.json').read_text(encoding='utf-8'))
    expected = {'FavecusPlayer.exe', 'FavecusPlayerTaskbar.exe', 'Patch.exe', 'Setup.exe'}
    require_cond({item['file'] for item in pe} == expected, 'unexpected PE verification files')
    for item in pe:
        require_cond(item['version'] == version, f"version mismatch: {item['file']}")
        require_cond(item['sha256'] == sha(args.windows / item['file']), f"sha256 mismatch: {item['file']}")
    startup = json.loads((args.verification / 'windows-entry-test.txt').read_text(encoding='utf-8'))
    require_cond({item['file'] for item in startup} == expected, 'unexpected startup verification files')
    require_cond(all(item['exit'] == 0 for item in startup), 'startup verification failed')
    test_text = (args.verification / 'node-tests.txt').read_text(encoding='utf-8')
    tests = {}
    for key in ('tests', 'pass', 'fail', 'cancelled', 'skipped'):
        m = re.search(rf'^ℹ {key} (\d+)$', test_text, re.M)
        require_cond(m is not None, f'missing node test metric: {key}')
        tests[key] = int(m[1])
    require_cond(tests['tests'] > 0 and tests['fail'] == tests['cancelled'] == 0, 'node tests failed')
    syntax = (args.verification / 'syntax.txt').read_text(encoding='utf-8').strip()
    require_cond(re.fullmatch(r'\d+ JavaScript files: syntax OK', syntax), 'syntax check failed')
    audit = json.loads((args.verification / 'ui-resource-audit.json').read_text(encoding='utf-8'))
    require_cond(audit['version'] == version and audit['status'] == 'pass', 'ui resource audit failed')

    outputs = {}
    for kind in (('Patch',) if args.profile == 'patch' else ('Patch', 'Setup')):
        outputs[kind.lower()] = args.output / f'Favecus-Player-{version}-{kind}.exe'
        copy_verified(args.windows / f'{kind}.exe', outputs[kind.lower()])

    html = (ROOT / 'docs/GUIDE.html').read_text(encoding='utf-8')
    sections = []
    for name, anchor in (('TASKBAR', 'taskbar-guide'), ('DISCORD', 'discord-guide')):
        html = html.replace(f'href="{name}.html"', f'href="#{anchor}"')
        page = (ROOT / f'docs/{name}.html').read_text(encoding='utf-8')
        body_match = re.search(r'<body>(.*)</body>', page, re.S)
        require_cond(body_match is not None, f'missing body in {name}.html')
        body = body_match[1]
        body = re.sub(r'src="([^":]+\.png)"', lambda m: 'src="data:image/png;base64,' + base64.b64encode((ROOT / 'docs' / m[1]).read_bytes()).decode() + '"', body)
        sections.append(f'<hr><section id="{anchor}">{body}</section>')
    html = html.replace("img-src 'self'", "img-src 'self' data:").replace('</body>', ''.join(sections) + '</body>')
    for link in re.findall(r'(?:href|src)="([^"]+)"', html):
        require_cond(link.startswith(('https:', 'http:', '#', 'data:')), link)
    outputs['guide'] = args.output / f'Favecus-Player-{version}-Guide.html'
    outputs['guide'].write_text(html, encoding='utf-8')

    excluded = {'node_modules', 'dist', '__pycache__', 'qa', '.git', 'release-validation', 'build-input'}
    def is_excluded(p):
        rel = p.relative_to(ROOT)
        if excluded.intersection(rel.parts): return True
        if p.name == '.env' or p.name.startswith('.env.'): raise RuntimeError(f'Secret file found in source tree: {rel}')
        if p.suffix.lower() == '.ipa': return True
        if len(rel.parts) >= 2 and rel.parts[0] == 'ios' and (rel.parts[1] in {'build', 'Config', 'out', 'Payload'} or rel.parts[1].endswith('.xcodeproj')): return True
        if len(rel.parts) >= 2 and rel.parts[0] == 'shared' and rel.parts[1] == 'dist': return True
        return False
    files = sorted(p for p in ROOT.rglob('*') if p.is_file() and not is_excluded(p))
    validation = {
        'version': version, 'created': datetime.now(timezone.utc).isoformat(),
        'platform': args.platform, 'profile': args.profile, 'sourceCommit': source_commit, 'sourceTree': source_tree,
        'nodeTests': tests, 'javascriptSyntax': syntax, 'uiResources': audit,
        'sourceFiles': len(files), 'windowsPE': pe, 'windowsEntryMock': startup,
        'nativeMock': (args.verification / 'native-tests.txt').read_text(encoding='utf-8').strip(),
        'windowsRealGUI': 'not tested', 'browserVisualReview': 'See docs/DEVELOPMENT-STATUS.md in Materials.zip for manual checks',
        'bilibiliDiscordLive': 'not tested',
        'guideStandaloneLinks': 'pass',
        'sourceHashes': {p.relative_to(ROOT).as_posix(): sha(p) for p in files},
    }
    if args.profile == 'full':
        outputs['source'] = args.output / f'Favecus-Player-{version}-source.zip'
        with zipfile.ZipFile(outputs['source'], 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
            for file in files:
                archive.write(file, 'favecus-player/' + file.relative_to(ROOT).as_posix())
            archive.writestr('favecus-player/release-validation/completion.json', json.dumps(validation, ensure_ascii=False, indent=2) + '\n')
            for name in REPORTS:
                archive.write(args.verification / name, 'favecus-player/release-validation/' + name)
        with zipfile.ZipFile(outputs['source']) as archive:
            require_cond(archive.testzip() is None, 'corrupt source.zip')
            for name, value in validation['sourceHashes'].items():
                require_cond(hashlib.sha256(archive.read('favecus-player/' + name)).hexdigest() == value, f'source.zip hash mismatch: {name}')

    if args.profile == 'full':
        outputs['icon'] = args.output / 'favecus_player_music.png'
        copy_verified(ROOT / 'docs/favecus_player_music.png', outputs['icon'])
    changelog = (ROOT / 'docs/CHANGELOG.md').read_text(encoding='utf-8')
    heading = f'# {version}\n'
    require_cond(changelog.startswith(heading), 'Changelog version mismatch')
    changes = changelog.split('\n# ', 1)[0].strip()
    outputs['materials'] = args.output / f'Favecus-Player-{version}-Materials.zip'
    write_materials(outputs['materials'], args.verification, validation, changes, outputs['guide'])
    notes = f'''{changes}

開発資料・検証記録は {outputs['materials'].name} の README.md から参照できます。

対象：{args.platform}
生成元コミット：{source_commit or 'Git情報なし（ソースアーカイブからの生成）'}
生成元ツリー：{source_tree or 'Git情報なし'}

更新方法：アプリを終了し（×ボタンでは通知領域に残ります。通知領域のアイコンを右クリックして「終了」を選びます）、Patch.exeを更新先の外から実行して、FavecusPlayer.exe・app・runtimeがある最上位フォルダーを選びます。
設定・プレイリスト・DLデータは保持し、旧保存配置の移行は更新後のアプリが管理情報を確認して行います。

検証：Nodeテスト {tests['pass']}/{tests['tests']} 成功、失敗 {tests['fail']}、スキップ {tests['skipped']}。{syntax}
Windows EXEの構造・内包ハッシュ・模擬Win32の起動入口・ネイティブ処理を確認しています。
未確認：Windows実機でのインストール/更新/再生、Bilibili実通信、Discord実表示。
'''
    outputs['notes'] = args.output / f'Favecus-Player-{version}-Release-Notes.txt'
    outputs['notes'].write_text(notes, encoding='utf-8')
    outputs['validation'] = args.output / f'Favecus-Player-{version}-Validation.json'
    outputs['validation'].write_text(json.dumps(validation, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    relative_paths = {kind: ('guide' if kind == 'icon' else kind) + '/' + file.name for kind, file in outputs.items()}
    checksums = args.output / f'Favecus-Player-{version}-SHA256SUMS.txt'
    checksums.write_text(''.join(f'{sha(file)}  {relative_paths[kind]}\n' for kind, file in outputs.items()), encoding='utf-8')
    label = f'FavecusPlayer_v{version}' + ('_Patch' if args.profile == 'patch' else '')
    bundle = args.output / f'{label}.zip'
    prefix = f'{label}/'
    with tempfile.TemporaryDirectory(prefix='favecus-release-') as temporary:
        staged_bundle = Path(temporary) / bundle.name
        with staged_bundle.open('w+b', buffering=0) as stream:
            with zipfile.ZipFile(stream, 'w', zipfile.ZIP_DEFLATED, compresslevel=7) as archive:
                for kind, file in outputs.items():
                    archive.write(file, prefix + relative_paths[kind])
                archive.write(checksums, prefix + 'SHA256SUMS.txt')
            os.fsync(stream.fileno())
        copy_verified(staged_bundle, bundle)
    with zipfile.ZipFile(bundle) as archive:
        require_cond(archive.testzip() is None, 'corrupt bundle zip')
        for kind, file in outputs.items():
            require_cond(hashlib.sha256(archive.read(prefix + relative_paths[kind])).hexdigest() == sha(file), f'bundle hash mismatch: {file.name}')
    outputs['bundle'] = bundle
    outputs['checksums'] = checksums
    records = [{'kind': kind, 'name': file.name, 'path': str(file.resolve()), 'bytes': file.stat().st_size, 'sha256': sha(file)} for kind, file in outputs.items()]
    result = {'version': version, 'status': 'complete', 'platform': args.platform, 'profile': args.profile, 'sourceCommit': source_commit, 'sourceTree': source_tree, 'nodeTests': tests, 'sourceFiles': len(files), 'outputs': records}
    (args.verification / 'completion.json').write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == '__main__':
    main()
