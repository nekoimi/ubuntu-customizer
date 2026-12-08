"""Unattended authorization, write gates and success-only shutdown; no disks accessed."""
from contextlib import ExitStack, contextmanager
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('unattended_installer', ROOT / 'installer/installer.py')
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)

from scripts.build_env import unattended_install
from image_builder.packaging import AlpineISO

BASH = shutil.which('bash') if os.name != 'nt' else shutil.which('bash', path=r'C:\Program Files\Git\bin')


class BuildSwitch(unittest.TestCase):
    def test_opt_in_and_environment_precedence(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'local.env'
            self.assertFalse(unattended_install({}, path))
            path.write_text('UNATTENDED_INSTALL=true\n')
            self.assertTrue(unattended_install({}, path))
            self.assertFalse(unattended_install({'UNATTENDED_INSTALL': 'false'}, path))
            path.write_text('UNATTENDED_INSTALL=false\n')
            self.assertTrue(unattended_install({'UNATTENDED_INSTALL': 'true'}, path))
            for value in ('', 'yes', '1', 'treu', ' true', 'true\n'):
                with self.subTest(value=value), self.assertRaisesRegex(ValueError, 'true or false'):
                    unattended_install({'UNATTENDED_INSTALL': value}, path)


@unittest.skipUnless(BASH, 'Bash required to exercise the Live console launcher')
class LiveConsole(unittest.TestCase):
    def test_mode_is_baked_into_launcher_and_respawn_never_repeats_installation(self):
        for unattended in (False, True):
            for status in (0, 1):
                with self.subTest(unattended=unattended, status=status), tempfile.TemporaryDirectory() as folder:
                    root = Path(folder)
                    build = AlpineISO()
                    build.unattended_install = unattended
                    build.configure_installer_console(root)
                    text = (root / 'usr/local/sbin/installer-console').read_text()
                    text = text.replace('/run/ubuntu-customizer-installer-started',
                                        (root / 'started').as_posix())
                    calls = root / 'calls'
                    env = {**os.environ, 'TEST_CALLS': calls.as_posix(), 'TEST_STATUS': str(status)}
                    stub = 'python3() { printf "%s\\n" "$*" >> "$TEST_CALLS"; return "$TEST_STATUS"; }\n'
                    for _ in range(2):
                        result = subprocess.run([BASH, '-c', stub + text], env=env, stdin=subprocess.DEVNULL,
                                                capture_output=True, text=True, encoding='utf-8', timeout=10)
                        self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn('Automatic retry disabled', result.stdout)
                    self.assertEqual(calls.read_text().splitlines(), [
                        '/usr/local/lib/ubuntu-customizer/installer.py' + (' --unattended' if unattended else '')])


class UnattendedInstallation(unittest.TestCase):
    @contextmanager
    def installation(self, *, unattended=True, fault=None):
        with tempfile.TemporaryDirectory() as folder, ExitStack() as stack:
            media = Path(folder)
            payload = media / 'payload'
            payload.mkdir()
            manifest = {'format': 2, 'architecture': 'amd64', 'distro': 'debian', 'version': '13',
                        'username': 'debian', 'payload': 'system.img.zst', 'root_filesystem': 'ext4',
                        'finalizer': 'debian-family-v1', 'sector_size': 512, 'root_partition': 3,
                        'esp_partition': 2, 'raw_bytes': 1024, 'raw_sha256': '0' * 64,
                        'compressed_sha256': '0' * 64, 'build_id': 'unattended-test'}
            (payload / 'manifest.json').write_text(json.dumps(manifest))
            (media / 'UBUNTU_CUSTOMIZER_MEDIA').write_text(manifest['build_id'])
            nodes = [dict(path='/dev/sda', type='disk', size=128 * 1024**3, ro=False, rm=False,
                          tran='sata', **{'log-sec': 512, 'maj:min': '8:0'}),
                     dict(path='/dev/sdb', type='disk', size=256 * 1024**3, ro=False, rm=False,
                          tran='sata', **{'log-sec': 512, 'maj:min': '8:16'}),
                     dict(path='/dev/sdc', type='disk', size=1024 * 1024**3, ro=False, rm=False,
                          tran='usb', **{'log-sec': 512, 'maj:min': '8:32'})]
            candidates = installer.eligible_disks(nodes, set(), set(), 1024, lambda d: (d['path'],))
            events = []
            report = Mock(capture_error=None, log_path=media / 'installation.log')

            @contextmanager
            def capture():
                events.append('capture-start')
                yield
                events.append('capture-end')

            report.capture.side_effect = capture
            patches = {
                'MEDIA': media, 'PAYLOAD': payload, 'SESSION': None,
                'InstallationReport': Mock(return_value=report),
                'check_live_tools': Mock(), 'welcome': Mock(),
                'select_disk': Mock(return_value=candidates[0]), 'confirm': Mock(),
                'sha256_file': Mock(return_value='0' * 64),
                'discover': Mock(return_value=candidates),
                'revalidate': Mock(), 'disk_identity': Mock(return_value=candidates[0]['identity']),
                'wipe_old_signatures': Mock(), 'write_image': Mock(), 'clear_unwritten_tail': Mock(),
            }
            for name, value in patches.items():
                stack.enter_context(patch.object(installer, name, value))
            stack.enter_context(patch.object(installer.os, 'geteuid', return_value=0, create=True))
            opened = stack.enter_context(patch.object(installer.os, 'open', return_value=99))
            stack.enter_context(patch.object(installer.os, 'close'))
            stack.enter_context(patch.object(installer.os, 'fstat', return_value=Mock(st_mode=stat.S_IFBLK, st_rdev=0)))
            stack.enter_context(patch.object(installer.os, 'major', return_value=8, create=True))
            stack.enter_context(patch.object(installer.os, 'minor', return_value=16, create=True))
            stack.enter_context(patch.object(installer.os, 'O_CLOEXEC', 0, create=True))
            stack.enter_context(patch.object(installer.shutil, 'which', return_value='/sbin/poweroff'))
            screen = io.StringIO()
            display = Mock(wraps=screen)
            display.reconfigure = Mock()
            stack.enter_context(patch.object(installer.sys, 'stdout', display))
            stack.enter_context(patch.object(installer.sys, 'stderr', io.StringIO()))

            def command(argv, **kwargs):
                name = 'finalize' if argv[0] == 'bash' else argv[0]
                events.append(name)
                if fault == name:
                    raise subprocess.CalledProcessError(1, argv)

            commands = stack.enter_context(patch.object(installer.sp, 'run', side_effect=command))
            if fault == 'checksum':
                patches['sha256_file'].return_value = '1' * 64
            elif fault == 'no-disk':
                patches['discover'].return_value = []
            elif fault == 'identity':
                patches['revalidate'].side_effect = installer.Refusal('disk changed')
            elif fault in ('write_image', 'wipe_old_signatures', 'clear_unwritten_tail'):
                patches[fault].side_effect = installer.Refusal(fault + ' failed')
            elif fault == 'logging':
                report.capture_error = OSError('log full')
            yield dict(result=installer.run_installer(unattended=unattended), patches=patches,
                       opened=opened, commands=commands, events=events, report=report, screen=screen.getvalue())

    def test_unattended_selects_largest_eligible_disk_without_input_and_powers_off_after_cleanup(self):
        with self.installation() as run:
            self.assertEqual(run['result'], 0, run['screen'])
            for name in ('welcome', 'select_disk', 'confirm'):
                run['patches'][name].assert_not_called()
            self.assertEqual(run['opened'].call_args.args[0], '/dev/sdb')
            self.assertEqual(run['patches']['revalidate'].call_count, 2)
            self.assertEqual(run['events'], ['capture-start', 'zstd', 'finalize', 'capture-end', 'sync', 'poweroff'])
            self.assertIn('INSTALLATION COMPLETE', run['screen'])
            run['report'].failure.assert_not_called()

    def test_failure_at_each_write_or_finalization_gate_never_powers_off(self):
        for fault in ('checksum', 'no-disk', 'identity', 'wipe_old_signatures', 'write_image',
                      'clear_unwritten_tail', 'finalize', 'logging', 'sync'):
            with self.subTest(fault=fault), self.installation(fault=fault) as run:
                self.assertEqual(run['result'], 1)
                self.assertNotIn('poweroff', run['events'])
                run['report'].failure.assert_called_once()
                if fault in ('checksum', 'no-disk', 'identity'):
                    run['opened'].assert_not_called()
                if fault != 'logging' and fault != 'sync':
                    self.assertNotIn('INSTALLATION COMPLETE', run['screen'])

    def test_interactive_mode_keeps_all_prompts_and_does_not_power_off(self):
        with self.installation(unattended=False) as run:
            self.assertEqual(run['result'], 0)
            for name in ('welcome', 'select_disk', 'confirm'):
                run['patches'][name].assert_called_once()
            self.assertNotIn('poweroff', run['events'])
            self.assertIn('Reboot manually', run['screen'])

    def test_poweroff_failure_is_reported_without_retry(self):
        with self.installation(fault='poweroff') as run:
            self.assertEqual(run['result'], 1)
            self.assertEqual(run['events'].count('poweroff'), 1)
            run['report'].failure.assert_called_once()

    def test_missing_poweroff_refuses_before_payload_or_disk_access(self):
        with patch.object(installer.os, 'geteuid', return_value=0, create=True), \
                patch.object(installer, 'check_live_tools'), \
                patch.object(installer.shutil, 'which', return_value=None), \
                patch.object(installer.Path, 'read_text') as read, \
                patch.object(installer, 'discover') as discover:
            with self.assertRaisesRegex(installer.Refusal, 'Missing poweroff'):
                installer.main(unattended=True)
            read.assert_not_called()
            discover.assert_not_called()


if __name__ == '__main__':
    unittest.main()
