# platform: host-agnostic
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
# A freestanding x86-64 ELF entry point, with one empty PT_LOAD segment.
# Build the real binary in the test so neither a Linux toolchain nor Docker is required.
ELF = bytes.fromhex(
    '7f454c46020101000000000000000000'
    '02003e0001000000000040000000000040000000000000000000000000000000'
    '00000000400038000100000000000000'
    '0100000005000000000000000000000000004000000000000000400000000000'
    '000000000000000000000000000000000010000000000000'
)


class PresetInspectorTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)

    def cli(self, *args, success=True):
        result = subprocess.run([str(ROOT / 'bin/porthole'), *map(str, args)],
                                cwd=self.directory, text=True, capture_output=True)
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0)
        return result

    def make_deb(self, name='Draft Mail'):
        package = self.directory / 'draft-mail.deb'
        data = {
            'usr/bin/draft-mail': ELF,
            'usr/share/applications/draft-mail.desktop':
                f'[Desktop Entry]\nType=Application\nName={name}\nExec=draft-mail %U\nIcon=draft-mail\n'.encode(),
            'usr/share/icons/hicolor/256x256/apps/draft-mail.png': b'icon fixture',
        }
        archives = {
            'control.tar.xz': {
                'control': b'Package: draft-mail\nVersion: 4.2-1\nArchitecture: amd64\nDepends: libgtk-3-0t64\n',
            },
            'data.tar.xz': data,
        }
        with tempfile.TemporaryDirectory(dir=self.directory) as members:
            members = Path(members)
            (members / 'debian-binary').write_bytes(b'2.0\n')
            for archive, entries in archives.items():
                with tarfile.open(members / archive, 'w:xz') as tar:
                    for path, contents in entries.items():
                        entry = tarfile.TarInfo('./' + path)
                        entry.size = len(contents)
                        entry.mode = 0o755 if path.startswith('usr/bin/') else 0o644
                        tar.addfile(entry, io.BytesIO(contents))
            subprocess.run(['ar', 'rc', str(package), 'debian-binary', *archives],
                           cwd=members, check=True, capture_output=True)
        return package

    def test_deb_suggests_gtk_and_generates_a_preset_for_the_real_generator(self):
        package = self.make_deb()
        report_path = self.directory / 'report.json'
        self.cli('inspect', package, '--report', report_path)
        report = json.loads(report_path.read_text())
        self.assertEqual(report['artifact']['sha256'], hashlib.sha256(package.read_bytes()).hexdigest())
        self.assertEqual(report['elf'][0]['path'], 'usr/bin/draft-mail')
        self.assertEqual(report['elf'][0]['architecture'], 'x86-64')
        chooser = next(entry for entry in report['checks'] if entry['id'] == 'open-save')
        self.assertEqual(chooser['status'], 'static-candidate')
        self.assertIn('gtk3', {hint['id'] for hint in report['toolkits']})
        self.assertEqual(report['launchers'][0]['icon_path'],
                         '/usr/share/icons/hicolor/256x256/apps/draft-mail.png')
        menus = next(entry for entry in report['checks'] if entry['id'] == 'menus')
        self.assertIn('MENU_PRODUCER=atspi', menus['next_step'])

        draft = self.directory / 'draft'
        self.cli('draft-preset', report_path, '--out', draft)
        self.assertEqual(list(draft.glob('*.conf')), [])
        self.cli('draft-preset', report_path, '--out', self.directory / 'complete',
                 '--source', 'distro-apt', '--update', 'pin', '--lifecycle', 'ondemand',
                 '--port', 14973, '--profile', '.config/draft-mail')
        complete = self.directory / 'complete' / 'draft-mail.conf'
        recipe = self.directory / 'recipe'
        subprocess.run([str(ROOT / 'bin/generate-viewer'), str(complete), '--out', str(recipe)],
                       check=True, capture_output=True)
        self.assertIn('draft-mail=4.2-1', (recipe / 'draft-mail/Dockerfile').read_text())
        self.assertIn('exec draft-mail', (recipe / 'draft-mail/draft-mail-child.sh').read_text())
        self.assertIn('/usr/share/icons/hicolor/256x256/apps/draft-mail.png',
                      (recipe / 'bin/draft-mail').read_text())

    def test_launcher_metadata_cannot_inject_into_generated_shell(self):
        report = self.directory / 'report.json'
        self.cli('inspect', self.make_deb('Mail $(touch injected)'), '--report', report)
        output = self.directory / 'draft'
        self.cli('draft-preset', report, '--out', output, '--source', 'distro-apt',
                 '--update', 'float', '--lifecycle', 'ondemand', '--port', 14973,
                 '--profile', '.config/mail')
        self.assertEqual(list(output.glob('*.conf')), [])
        self.assertFalse((self.directory / 'injected').exists())

    def test_reserved_slug_cannot_overwrite_bundle_helpers(self):
        report = self.directory / 'report.json'
        self.cli('inspect', self.make_deb(), '--report', report)
        for slug in ('bin', 'porthole', 'porthole-recover-watch'):
            output = self.directory / slug
            self.cli('draft-preset', report, '--out', output, '--slug', slug,
                     '--source', 'distro-apt', '--update', 'float', '--lifecycle', 'ondemand',
                     '--port', 14973, '--profile', '.config/mail')
            self.assertEqual(list(output.glob('*.conf')), [])

    def test_elf_magic_takes_precedence_over_metadata_filename(self):
        artifact = self.directory / 'demo.png'
        artifact.write_bytes(ELF)
        report = json.loads(self.cli('inspect', artifact).stdout)
        self.assertEqual(report['elf'][0]['architecture'], 'x86-64')

    def test_rejects_non_x86_selected_launcher_even_in_mixed_tree(self):
        tree = self.directory / 'mixed'
        tree.mkdir()
        arm = ELF[:18] + bytes.fromhex('b700') + ELF[20:]
        (tree / 'arm-launcher').write_bytes(arm)
        (tree / 'x86-helper').write_bytes(ELF)
        (tree / 'arm-launcher').chmod(0o755)
        report = self.directory / 'report.json'
        self.cli('inspect', tree, '--report', report)
        output = self.directory / 'draft'
        self.cli('draft-preset', report, '--out', output, '--slug', 'mixed', '--name', 'Mixed',
                 '--source', 'tarball', '--tarball-url', 'https://example.org/demo.tar.gz',
                 '--tarball-bin', 'arm-launcher', '--app-bin', 'mixed',
                 '--update', 'float', '--lifecycle', 'ondemand', '--port', 14973, '--profile', '.mixed')
        result = json.loads((output / 'draft.json').read_text())
        self.assertIsNone(result['preset'])
        self.assertTrue(any('Linux x86' in issue for issue in result['decisions_needed']))

    def test_distro_preset_rejects_cwd_relative_launcher(self):
        report = self.directory / 'report.json'
        self.cli('inspect', self.make_deb(), '--report', report)
        output = self.directory / 'draft'
        self.cli('draft-preset', report, '--out', output, '--app-bin', 'bin/draft-mail',
                 '--source', 'distro-apt', '--update', 'float', '--lifecycle', 'ondemand',
                 '--port', 14973, '--profile', '.config/mail')
        self.assertEqual(list(output.glob('*.conf')), [])

    def test_probe_keeps_unexercised_flows_unknown_and_records_evidence(self):
        artifact = self.directory / 'demo'
        artifact.write_bytes(ELF)
        report = self.directory / 'report.json'
        self.cli('inspect', artifact, '--report', report)
        result = self.directory / 'observed.json'
        self.cli('probe', report, '--scenario', 'open-save', '--observe', 'adapter-required',
                 '--base', 'base:trial', '--viewer', 'viewer-1',
                 '--evidence', 'Custom composer dialog bypassed the chooser hook.', '--report', result)
        checks = {entry['id']: entry for entry in json.loads(result.read_text())['checks']}
        self.assertEqual(checks['open-save']['status'], 'needs-adapter')
        self.assertEqual(checks['open-save']['observations'][0]['base'], 'base:trial')
        self.assertEqual(checks['menus']['status'], 'unknown')

    def test_toolkit_fixture_does_not_mark_app_behavior_verified(self):
        report = self.directory / 'report.json'
        self.cli('inspect', self.make_deb(), '--report', report)
        result = self.directory / 'observed.json'
        self.cli('probe', report, '--scenario', 'dialogs', '--scope', 'toolkit',
                 '--observe', 'native', '--base', 'base:trial', '--viewer', 'synthetic-xpra-peer',
                 '--evidence', 'GTK 3 fixture returned a native response.', '--report', result)
        checks = {item['id']: item for item in json.loads(result.read_text())['checks']}
        self.assertEqual(checks['dialogs']['status'], 'static-candidate')
        self.assertEqual(checks['dialogs']['observations'][0]['scope'], 'toolkit')

    def test_automatic_probe_records_guest_menu_evidence_and_uses_isolation(self):
        inspected = self.directory / 'report.json'
        self.cli('inspect', self.make_deb(), '--report', inspected)
        self.make_docker_stub()
        output = self.directory / 'observed.json'
        self.cli('probe', inspected, '--scenario', 'menus', '--image', 'draft:trial',
                 '--app-bin', '/usr/bin/draft-mail', '--menu-label', 'File',
                 '--report', output)
        checks = {item['id']: item for item in json.loads(output.read_text())['checks']}
        result = checks['menus']['observations'][0]
        self.assertEqual(checks['menus']['status'], 'static-candidate')
        self.assertEqual(result['scope'], 'guest')
        self.assertEqual(result['image'], 'sha256:' + 'a' * 64)
        self.assertEqual(result['evidence']['submenu_items'], 4)
        run = json.loads((self.directory / 'docker-run.json').read_text())
        self.assertEqual(run[run.index('--network') + 1], 'none')
        self.assertEqual(run[run.index('--cap-drop') + 1], 'ALL')
        self.assertIn('--read-only', run)
        self.assertIn('--rm', run)
        self.assertNotIn('--volume', run)
        self.assertNotIn('--mount', run)
        self.assertEqual(json.loads(run[-1])['package'], ['draft-mail', '4.2-1'])

    def test_automatic_probe_refuses_to_overwrite_before_starting_docker(self):
        inspected = self.directory / 'report.json'
        self.cli('inspect', self.make_deb(), '--report', inspected)
        self.make_docker_stub()
        self.cli('probe', inspected, '--scenario', 'launch', '--image', 'draft:trial',
                 '--app-bin', 'draft-mail', '--report', inspected, success=False)
        self.assertFalse((self.directory / 'docker-run.json').exists())

    def test_automation_gate_keeps_the_report_when_a_probe_is_unreproduced(self):
        inspected = self.directory / 'report.json'
        self.cli('inspect', self.make_deb(), '--report', inspected)
        self.make_docker_stub()
        output = self.directory / 'observed.json'
        result = self.cli('probe', inspected, '--scenario', 'launch', '--image', 'draft:trial',
                          '--app-bin', 'missing', '--require-observed', '--report', output,
                          success=False)
        self.assertIn('guest probe did not observe', result.stderr)
        checks = {item['id']: item for item in json.loads(output.read_text())['checks']}
        self.assertEqual(checks['launch']['observations'][0]['outcome'], 'unreproduced')

    def make_docker_stub(self):
        docker = self.directory / 'docker'
        docker.write_text("""#!/usr/bin/env python3
import json, sys
from pathlib import Path
args = sys.argv[1:]
if args[:2] == ['image', 'inspect']:
    print('sha256:' + 'a' * 64)
elif args[0] == 'run':
    assert 'def main(' in sys.stdin.read()
    Path('docker-run.json').write_text(json.dumps(args))
    print('A desktop service wrote to stdout.')
    if json.loads(args[-1])['command'][0] == 'missing':
        result = {'outcome': 'unreproduced', 'evidence': {'reason': 'command missing'}}
    else:
        result = {'outcome': 'observed', 'evidence': {'submenu_items': 4}}
    print('PORTHOLE_PROBE_RESULT ' + json.dumps(result))
else:
    raise RuntimeError(args)
""")
        docker.chmod(0o755)
        original = os.environ.get('PATH', '')
        os.environ['PATH'] = str(self.directory) + os.pathsep + original
        self.addCleanup(os.environ.__setitem__, 'PATH', original)

    def test_vendor_tree_ignores_outside_symlinks_and_detects_java_metadata(self):
        bundle = self.directory / 'demo-ide'
        (bundle / 'bin').mkdir(parents=True)
        (bundle / 'bin/demo').write_bytes(ELF)
        (bundle / 'product-info.json').write_text(
            '{"name":"Demo IDE","version":"2026.1","buildNumber":"261.10","launch":[{"os":"Linux","arch":"amd64","launcherPath":"bin/demo","javaExecutablePath":"jbr/bin/java"}]}')
        os.symlink(self.make_deb(), bundle / 'unrelated')
        report = json.loads(self.cli('inspect', bundle).stdout)
        self.assertEqual(report['artifact']['kind'], 'tree')
        self.assertEqual(report['launchers'][0]['command'], 'bin/demo')
        self.assertEqual(report['launchers'][0]['version'], '2026.1')
        self.assertEqual(report['launchers'][0]['java_executable'], 'jbr/bin/java')
        self.assertIn('jetbrains', {hint['id'] for hint in report['toolkits']})
        self.assertEqual({entry['path'] for entry in report['elf']}, {'bin/demo'})


if __name__ == '__main__':
    unittest.main()
