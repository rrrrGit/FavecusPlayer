"""Check local UI resources, version consistency and public-source exclusions."""
from pathlib import Path
from html.parser import HTMLParser
import argparse, json, re

ROOT = Path(__file__).resolve().parent.parent

def require(cond, message='audit failed'):
    if not cond:
        raise RuntimeError(str(message))

class Page(HTMLParser):
    def __init__(self):
        super().__init__(); self.ids = []; self.refs = []; self.csp = None
    def handle_starttag(self, tag, attributes):
        attrs = dict(attributes)
        if 'id' in attrs: self.ids.append(attrs['id'])
        if tag in {'script', 'link', 'img', 'use'}:
            ref = attrs.get('src') or attrs.get('href')
            if ref: self.refs.append(ref)
        if tag == 'meta' and attrs.get('http-equiv', '').lower() == 'content-security-policy': self.csp = attrs.get('content', '')

def main():
    parser = argparse.ArgumentParser(description=__doc__); parser.add_argument('--output', type=Path); args = parser.parse_args()
    pkg = json.loads((ROOT/'package.json').read_text(encoding='utf-8')); version = pkg['version']; lock = json.loads((ROOT/'package-lock.json').read_text(encoding='utf-8'))
    require(version == lock['version'] == lock['packages']['']['version'], 'package version mismatch')
    require(f'id="version">{version}<' in (ROOT/'src/ui/index.html').read_text(encoding='utf-8'), 'index.html version mismatch')
    require(f'MARKETING_VERSION: "{version}"' in (ROOT/'ios/project.yml').read_text(encoding='utf-8'), 'ios/project.yml version mismatch')
    require(f'static let stage = "v{version}"' in (ROOT/'ios/FavecusPlayer/AppInfo.swift').read_text(encoding='utf-8'), 'AppInfo.swift version mismatch')
    pages = []
    for source in sorted((ROOT/'src/ui').glob('*.html')):
        page = Page(); page.feed(source.read_text(encoding='utf-8')); require(len(page.ids) == len(set(page.ids)), source)
        require(page.csp and re.search(r"(?:^|;\s*)default-src '(?:none|self)'(?:;|$)", page.csp), source)
        require("script-src 'self'" in page.csp and "base-uri 'none'" in page.csp and 'unsafe-eval' not in page.csp, source)
        for ref in page.refs:
            file = ref.split('#')[0]
            if not file: continue
            require(not re.match(r'^[a-z]+:', file), (source, ref))
            require((source.parent/file).is_file() or (ROOT/'build'/file).is_file(), (source, ref))
        pages.append({'file':source.relative_to(ROOT).as_posix(), 'ids':len(page.ids), 'references':len(page.refs)})
    guide = (ROOT/'docs/GUIDE.html').read_text(encoding='utf-8')
    require(not re.search(r'0\.\d+\.\d+\s*(?:で実装|で追加|から実装|で導入)', guide), 'guide contains version phrase')
    secret = re.compile(r'gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|sbp_[A-Za-z0-9]{20,}|sb_secret_[A-Za-z0-9_-]{16,}|BEGIN [A-Z0-9 ]*PRIVATE KEY|AIza[A-Za-z0-9_-]{30,}')
    checked = 0
    for source in ROOT.rglob('*'):
        rel_parts = source.relative_to(ROOT).parts
        if not source.is_file() or {'dist','node_modules','release-validation','build-input','qa','.git','__pycache__'}.intersection(rel_parts): continue
        if len(rel_parts) >= 2 and rel_parts[0] == 'ios' and (rel_parts[1] in {'build','Config','out','Payload'} or rel_parts[1].endswith('.xcodeproj')): continue
        require(source.suffix.lower() not in {'.dmp','.jsonl','.pem','.p12'} and source.name not in {'.env','Cookies','playlists.json','download-settings.json','auto-downloads.json','play-counts.json','library.json','library.json.bak','play-ledger.json','favorites.json','play-history.json','play-time.json','song-notes.json','playback-resume.json','trash.json','list-views.json','loudness.json','output-device.json','playback-speed.json','auto-list-settings.json','session.bin','config.json','state.json'}, source)
        if source.suffix.lower() in {'.js','.cjs','.py','.ps1','.c','.h','.md','.html','.json','.txt','.yml','.yaml','.swift','.sql','.plist','.xcconfig','.sh','.cmd','.bat'}:
            require(not secret.search(source.read_text(encoding='utf-8', errors='replace')), f'secret-shaped content: {source.relative_to(ROOT)}')
        checked += 1
    result = {'version':version,'status':'pass','pages':pages,'guideFeatureVersionPhrases':'absent','publicSourceFilesChecked':checked,'knownCredentialPatterns':'absent','windowsVisualReview':'not tested'}
    text = json.dumps(result,ensure_ascii=False,indent=2)+'\n'
    if args.output: args.output.write_text(text, encoding='utf-8')
    print(text, end='')

if __name__ == '__main__': main()
