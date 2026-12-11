"""Exercise both release profiles with fake executables in a disposable source tree."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[2]


class ReleaseMaterials(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name)
        self.src = self.base / 'source'
        self.verify = self.base / 'verify'
        self.windows = self.base / 'windows'
        for folder in (self.src / 'scripts', self.verify, self.windows):
            folder.mkdir(parents=True)
        shutil.copy(ROOT / 'scripts/package-release.py', self.src / 'scripts')
        shutil.copy(ROOT / 'package.json', self.src)
        shutil.copytree(ROOT / 'docs', self.src / 'docs', ignore=shutil.ignore_patterns('archive'))
        self.version = json.loads((self.src / 'package.json').read_text(encoding='utf-8'))['version']
        self.status = self.src / 'docs/DEVELOPMENT-STATUS.md'
        self.status.write_text(f'<!-- release:v{self.version} -->\n## v{self.version} 検証\n公開部分\n'
                               '<!-- /release -->\n非公開部分\n', encoding='utf-8')
        (self.src / 'docs/CHANGELOG.md').write_text(f'# {self.version}\n\nChanges\n# old\nOld notes', encoding='utf-8')
        pe, startup = [], []
        for name in ('Patch.exe', 'Setup.exe', 'FavecusPlayer.exe', 'FavecusPlayerTaskbar.exe'):
            data = f'mock {name}'.encode()
            (self.windows / name).write_bytes(data)
            pe.append(dict(file=name, version=self.version, sha256=hashlib.sha256(data).hexdigest()))
            startup.append(dict(file=name, exit=0))
        reports = {
            'pe-verification.json': json.dumps(pe), 'windows-entry-test.txt': json.dumps(startup),
            'ui-resource-audit.json': json.dumps(dict(version=self.version, status='pass')),
            'node-tests.txt': 'ℹ tests 1\nℹ pass 1\nℹ fail 0\nℹ cancelled 0\nℹ skipped 0\n',
            'syntax.txt': '1 JavaScript files: syntax OK', 'native-tests.txt': 'mock OK',
            'unrelated.txt': 'not for publication',
        }
        for name, text in reports.items():
            (self.verify / name).write_text(text, encoding='utf-8')

    def package(self, profile, error=None):
        out = self.base / profile
        result = subprocess.run([sys.executable, '-X', 'utf8', self.src / 'scripts/package-release.py',
                                 '--windows', self.windows, '--verification', self.verify, '--output', out,
                                 '--profile', profile], capture_output=True, encoding='utf-8')
        if error:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
            self.assertFalse(list(out.glob('*-Materials.zip')))
            return
        self.assertEqual(result.returncode, 0, result.stderr)
        return out

    def test_materials_are_standalone_and_bundled(self):
        for profile in ('patch', 'full'):
            with self.subTest(profile=profile):
                out = self.package(profile)
                materials = out / f'Favecus-Player-{self.version}-Materials.zip'
                with zipfile.ZipFile(materials) as archive:
                    record = archive.read('docs/DEVELOPMENT-STATUS.md').decode()
                    self.assertIn('公開部分', record)
                    self.assertNotIn('非公開部分', record)
                    self.assertNotIn(b'Old notes', archive.read('docs/CHANGES.md'))
                    self.assertNotIn('verification/unrelated.txt', archive.namelist())
                    self.assertEqual(json.loads(archive.read('verification/Validation.json'))['profile'], profile)
                    manifest = archive.read('SHA256SUMS.txt').decode().splitlines()
                    self.assertEqual(len(manifest), len(archive.namelist()) - 1)
                    for line in manifest:
                        digest, name = line.split('  ', 1)
                        self.assertEqual(hashlib.sha256(archive.read(name)).hexdigest(), digest)
                with zipfile.ZipFile(next(out.glob('FavecusPlayer_v*.zip'))) as bundle:
                    name = f'{Path(bundle.filename).stem}/materials/{materials.name}'
                    self.assertEqual(bundle.read(name), materials.read_bytes())
                    digest = hashlib.sha256(materials.read_bytes()).hexdigest()
                    self.assertIn(f'{digest}  materials/{materials.name}', bundle.read(f'{Path(bundle.filename).stem}/SHA256SUMS.txt').decode())

    def test_rejects_stale_record(self):
        self.status.write_text('<!-- release:v0.0.0 -->\n## v0.0.0 old\n<!-- /release -->', encoding='utf-8')
        self.package('patch', 'release section')

    def test_rejects_private_report(self):
        (self.verify / 'native-tests.txt').write_text('Cookie: dummy', encoding='utf-8')
        self.package('patch', 'review release input')


if __name__ == '__main__':
    unittest.main()
