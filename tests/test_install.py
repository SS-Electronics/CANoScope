#!/usr/bin/env python3
"""Installer integration checks in a bubblewrap filesystem sandbox.

Package managers, privilege elevation, compilation, and kernel operations are
recorded substitutes. Extraction, file installation, Makefile install recipes,
argument parsing, confirmation, and failure handling run for real. No host
packages, installed files, or interfaces are changed.
"""
import io
import json
import os
from pathlib import Path
import pty
import shutil
import subprocess
import tarfile
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
SHIM = r'''#!/usr/bin/python3
import json, os, pathlib, shutil, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
root = pathlib.Path('/tmp/work')
def record():
    with (root / 'commands.jsonl').open('a') as log:
        log.write(json.dumps([name, args, os.environ.get('TEST_PRIVILEGED', '0')]) + '\n')
if name == 'uname':
    print('Linux' if args == ['-s'] else 'test-kernel')
    sys.exit(0)
if name == 'sudo':
    record()
    if args == ['-v']: sys.exit(0)
    if args[0] == '--': args.pop(0)
    os.environ['TEST_PRIVILEGED'] = '1'
    os.execvp(args[0], args)
if name == 'runuser':
    record()
    args = args[args.index('--') + 1:]
    os.environ['TEST_PRIVILEGED'] = '0'
    os.execvp(args[0], args)
record()
if os.environ.get('TEST_FAIL') == name: sys.exit(23)
if name == 'dkms' and args[0] == 'status' and os.environ.get('TEST_DKMS_REGISTERED'):
    print('peak-linux-driver/1.0, test-kernel, x86_64: installed')
if name in ('apt-get', 'dnf', 'pacman', 'dkms', 'depmod', 'update-desktop-database', 'gtk-update-icon-cache'):
    sys.exit(0)
if name == 'modprobe':
    if os.environ.get('TEST_MODULE_FAIL') in (args[0], 'all'): sys.exit(24)
    sys.exit(0)
if name == 'ip':
    state = root / 'vcan'
    if args == ['link', 'show', 'dev', 'vcan0']:
        sys.exit(0 if state.exists() else 1)
    if args == ['-details', 'link', 'show', 'dev', 'vcan0']:
        print(state.read_text())
    if args[:2] == ['link', 'add']: state.write_text('vcan')
    sys.exit(0)
if name == 'curl':
    shutil.copyfile(root / 'vendor.tar.gz', args[args.index('-o') + 1])
    sys.exit(0)
if name == 'make':
    src = pathlib.Path(args[args.index('-C') + 1])
    if 'peak-linux-driver-' in str(src):
        if 'all' in args:
            (src / 'pcan.ko').write_text('test module')
            mode = next(a for a in args if a.startswith('NET='))
            (src / 'dkms.conf').write_text('PACKAGE_NAME="peak-linux-driver"\nPACKAGE_VERSION="1.0"\nMAKE[0]="make ' + mode + '"\n')
        if 'install' in args or 'install_with_dkms' in args:
            (root / 'vendor-installed').write_text(str(src))
        sys.exit(0)
    if os.environ.get('TEST_BUILD_FAIL') and 'all' in args: sys.exit(25)
    if os.environ.get('TEST_REAL_BUILD'):
        os.execv('/usr/bin/make', ['/usr/bin/make', *args])
    if 'clean' in args:
        shutil.rmtree(src / 'build', ignore_errors=True)
    if 'all' in args:
        (src / 'build').mkdir(exist_ok=True)
        binary = src / 'build/canoscope'
        binary.write_text('#!/bin/sh\nprintf "CANoScope test build\\n"\n')
        binary.chmod(0o755)
    if 'install-files' in args:
        os.execv('/usr/bin/make', ['/usr/bin/make', *args])
    sys.exit(0)
raise SystemExit('Unexpected test command: ' + name)
'''


class InstallTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not shutil.which('bwrap'):
            raise unittest.SkipTest('bubblewrap is required for isolated installer tests')
        probe = subprocess.run(['bwrap', '--ro-bind', '/', '/', '--', '/bin/true'], capture_output=True)
        if probe.returncode:
            raise unittest.SkipTest('bubblewrap/user namespaces are unavailable: ' + probe.stderr.decode())

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='canoscope-installer-test-')
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        shutil.copytree(REPO, self.work / 'repo', ignore=shutil.ignore_patterns(
            '.git', 'build', 'docs', 'screenshots', '.agents', '.codex', '.claude', '__pycache__'))
        for folder in ('bin', 'local', 'opt', 'module-config', 'kernel-sources', 'modules/test-kernel/build'):
            (self.work / folder).mkdir(parents=True, exist_ok=True)
        (self.work / 'os-release').write_text('ID=ubuntu\nID_LIKE=debian\n')
        (self.work / 'modules/test-kernel/build/Makefile').touch()
        (self.work / 'modules/test-kernel/pkgbase').write_text('linux-zen\n')
        shim = self.work / 'bin/shim'
        shim.write_text(SHIM)
        shim.chmod(0o755)
        for cmd in ('sudo', 'runuser', 'uname', 'apt-get', 'dnf', 'pacman', 'make', 'ip',
                    'modprobe', 'curl', 'dkms', 'depmod', 'update-desktop-database', 'gtk-update-icon-cache'):
            (self.work / 'bin' / cmd).symlink_to('shim')
        with tarfile.open(self.work / 'vendor.tar.gz', 'w:gz') as archive:
            payload = b'# mock vendor Makefile\n'
            info = tarfile.TarInfo('peak-linux-driver-1.0/driver/Makefile')
            info.size = len(payload)
            archive.addfile(info, io.BytesIO(payload))

    def run_installer(self, *args, env=None, answer=None, legacy=False, as_sudo=False):
        command = ['bwrap']
        if as_sudo:
            command += ['--unshare-user', '--uid', '0', '--gid', '0']
        command += ['--ro-bind', '/', '/', '--dev', '/dev', '--proc', '/proc',
                   '--tmpfs', '/tmp', '--bind', str(self.work), '/tmp/work',
                   '--bind', str(self.work / 'local'), '/usr/local',
                   '--bind', str(self.work / 'opt'), '/opt',
                   '--bind', str(self.work / 'kernel-sources'), '/usr/src',
                   '--ro-bind', str(self.work / 'os-release'), '/etc/os-release',
                   '--ro-bind', str(self.work / 'modules'), '/usr/lib/modules',
                   '--bind', str(self.work / 'module-config'), '/etc/modules-load.d',
                   '--chdir', '/tmp', '--setenv', 'PATH', '/tmp/work/bin:/usr/bin:/bin:/usr/sbin:/sbin',
                   '--unsetenv', 'SUDO_USER', '--unsetenv', 'MAKEFLAGS', '--unsetenv', 'PCAN_DRIVER_URL',
                   '--unsetenv', 'PCAN_DRIVER_SHA256', '--unsetenv', 'PEAK_SRC_PARENT']
        for key, value in (env or {}).items():
            command += ['--setenv', key, value]
        if as_sudo:
            command += ['--setenv', 'SUDO_USER', 'nobody', '--setenv', 'TEST_PRIVILEGED', '1']
        script = '/tmp/work/repo/scripts/install_peak_deps.sh' if legacy else '/tmp/work/repo/install.sh'
        command += ['--', '/bin/bash', script, *args]
        if answer is None:
            result = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
        else:
            master, slave = pty.openpty()
            try:
                proc = subprocess.Popen(command, stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                os.write(master, (answer + '\n').encode())
                stdout, stderr = proc.communicate(timeout=120)
                result = subprocess.CompletedProcess(command, proc.returncode, stdout, stderr)
            finally:
                os.close(master)
                os.close(slave)
        self.output = result.stdout + result.stderr
        return result

    def events(self, name=None):
        path = self.work / 'commands.jsonl'
        events = [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
        return [event for event in events if name is None or event[0] == name]

    def assert_success(self, result):
        self.assertEqual(result.returncode, 0, self.output)

    def test_help_and_invalid_arguments_have_no_side_effects(self):
        self.assert_success(self.run_installer('--help'))
        for args in [('--jobs', '0'), ('--prefix', '/tmp/a$(touch bad)'), ('--prefix', 'relative'),
                     ('--driver', 'unknown'), ('--driver',), ('--dkms',),
                     ('--driver', 'peak', '--dkms'), ('--driver', 'peak', '--deps-only'),
                     ('--driver', 'peak', '--prefix', '/opt/app')]:
            with self.subTest(args=args):
                self.assertNotEqual(self.run_installer(*args).returncode, 0)
        self.assertEqual(self.events(), [])

    def test_confirmation_decline_and_unattended_guard(self):
        self.assert_success(self.run_installer(answer='n'))
        self.assertIn('Cancelled', self.output)
        self.assertNotEqual(self.run_installer().returncode, 0)
        self.assertIn('--yes', self.output)
        self.assertEqual(self.events(), [])

    def test_distro_dependency_installation(self):
        for distro, manager, package in [('ubuntu', 'apt-get', 'libgtk-3-dev'),
                                        ('fedora', 'dnf', 'gtk3-devel'),
                                        ('arch', 'pacman', 'gtk3')]:
            with self.subTest(distro=distro):
                (self.work / 'os-release').write_text(f'ID={distro}\n')
                self.assert_success(self.run_installer('--yes', '--deps-only'))
                calls = self.events(manager)
                self.assertIn(package, calls[-1][1])
                if manager == 'pacman': self.assertIn('-Syu', calls[-1][1])
        self.assertEqual(self.events('make'), [])
        self.assertEqual(self.events('modprobe'), [])

    def test_dependency_failure_stops_before_build(self):
        self.assertNotEqual(self.run_installer('--yes', env={'TEST_FAIL': 'apt-get'}).returncode, 0)
        self.assertIn('Dependency installation failed', self.output)
        self.assertEqual(self.events('make'), [])

    def test_build_failure_stops_before_install(self):
        self.assertNotEqual(self.run_installer('--yes', '--skip-deps', env={'TEST_BUILD_FAIL': '1'}).returncode, 0)
        self.assertFalse((self.work / 'local/bin/canoscope').exists())
        self.assertEqual(self.events('modprobe'), [])

    def test_application_install_and_repeat_vcan(self):
        self.assert_success(self.run_installer('--yes'))
        self.assertTrue((self.work / 'local/bin/canoscope').is_file())
        self.assertTrue((self.work / 'local/share/canoscope/demo.dbc').is_file())
        self.assertIn('Exec="/usr/local/bin/canoscope"',
                      (self.work / 'local/share/applications/canoscope.desktop').read_text())
        self.assert_success(self.run_installer('--yes', '--skip-deps'))
        adds = [e for e in self.events('ip') if e[1][:2] == ['link', 'add']]
        self.assertEqual(len(adds), 1)
        self.assertEqual(list((self.work / 'module-config').iterdir()), [])
        for _, args, privileged in self.events('make'):
            if 'all' in args or 'clean' in args: self.assertEqual(privileged, '0')
            if 'install-files' in args: self.assertEqual(privileged, '1')

    def test_custom_prefix_and_no_vcan(self):
        self.assert_success(self.run_installer('--yes', '--skip-deps', '--no-vcan', '--prefix', '/opt/CAN Scope',
                                             env={'DESTDIR': '/unintended-staging'}))
        desktop = self.work / 'opt/CAN Scope/share/applications/canoscope.desktop'
        self.assertIn('Exec="/opt/CAN Scope/bin/canoscope"', desktop.read_text())
        self.assertEqual(self.events('modprobe'), [])
        subprocess.run(['desktop-file-validate', str(desktop)], check=True)

    def test_sudo_invocation_drops_build_privileges(self):
        self.assert_success(self.run_installer('--yes', '--skip-deps', '--no-vcan', as_sudo=True))
        self.assertTrue(self.events('runuser'))
        for _, args, privileged in self.events('make'):
            if 'all' in args or 'clean' in args: self.assertEqual(privileged, '0')
            if 'install-files' in args: self.assertEqual(privileged, '1')

    def test_unsupported_distro_can_skip_package_installation(self):
        (self.work / 'os-release').write_text('ID=unsupported\n')
        self.assertNotEqual(self.run_installer('--yes').returncode, 0)
        self.assertEqual(self.events(), [])
        self.assert_success(self.run_installer('--yes', '--skip-deps', '--no-vcan'))

    def test_foreign_vcan_name_is_not_reconfigured(self):
        (self.work / 'vcan').write_text('ether')
        self.assertNotEqual(self.run_installer('--yes', '--skip-deps').returncode, 0)
        self.assertIn('not a virtual CAN', self.output)
        self.assertFalse(any(e[1][:2] == ['link', 'set'] for e in self.events('ip')))

    def test_driver_only_and_legacy_entrypoint(self):
        self.assert_success(self.run_installer('--yes', '--driver', 'peak'))
        packages = self.events('apt-get')[-1][1]
        self.assertFalse(any('headers' in package or 'gtk' in package for package in packages))
        self.assertEqual(self.events('make'), [])
        self.assertIn('peak_usb', (self.work / 'module-config/peak-can.conf').read_text())
        self.assert_success(self.run_installer('--yes', '--skip-deps', '--no-persist', legacy=True))
        self.assertEqual(self.events('make'), [])

    def test_driver_failure_does_not_report_success(self):
        self.assertNotEqual(self.run_installer('--yes', '--driver', 'peak', '--skip-deps',
                                             env={'TEST_MODULE_FAIL': 'all'}).returncode, 0)
        self.assertNotIn('setup finished', self.output)

    def test_vendor_netdev_and_dkms(self):
        self.assert_success(self.run_installer('--yes', '--driver', 'peak', '--with-pcan-driver', '--dkms'))
        calls = self.events('make')
        self.assertTrue(calls)
        for _, args, privileged in calls:
            self.assertIn('NET=NETDEV_SUPPORT', args)
            self.assertIn('peak-linux-driver-', args[args.index('-C') + 1])
            self.assertEqual(privileged, '1' if 'install_with_dkms' in args else '0')
        self.assertTrue(any('install_with_dkms' in args for _, args, _ in calls))
        self.assertTrue((self.work / 'vendor-installed').exists())
        config = (self.work / 'module-config/peak-can.conf').read_text()
        self.assertIn('\npcan\n', config)
        self.assertNotIn('peak_usb', config)
        self.assertIn('linux-headers-test-kernel', self.events('apt-get')[-1][1])

    def test_bad_checksum_stops_before_vendor_build(self):
        self.assertNotEqual(self.run_installer('--yes', '--driver', 'peak', '--with-pcan-driver',
                                             env={'PCAN_DRIVER_SHA256': '0' * 64}).returncode, 0)
        self.assertEqual(self.events('make'), [])

    def test_vendor_dkms_refreshes_old_registration(self):
        old_source = self.work / 'kernel-sources/peak-linux-driver-1.0'
        old_source.symlink_to('/old-chardev-source')
        self.assert_success(self.run_installer('--yes', '--driver', 'peak', '--with-pcan-driver', '--dkms',
                                             env={'TEST_DKMS_REGISTERED': '1'}))
        removal = [e for e in self.events('dkms') if 'remove' in e[1]]
        self.assertEqual(len(removal), 1)
        self.assertIn('--all', removal[0][1])
        self.assertFalse(old_source.is_symlink())

    def test_missing_kernel_headers_stop_vendor_build(self):
        (self.work / 'modules/test-kernel/build/Makefile').unlink()
        self.assertNotEqual(self.run_installer('--yes', '--driver', 'peak', '--with-pcan-driver').returncode, 0)
        self.assertIn('Headers for running kernel', self.output)
        self.assertEqual(self.events('curl'), [])

    def test_real_application_build_install_and_version(self):
        self.assert_success(self.run_installer('--yes', '--skip-deps', '--no-vcan', '--jobs', '2',
                                             env={'TEST_REAL_BUILD': '1'}))
        self.assertIn('CANoScope', self.output)
        result = subprocess.run([self.work / 'local/bin/canoscope', '--version'], capture_output=True, text=True, check=True)
        self.assertNotIn('test build', result.stdout)
        # Exercise Debian's actual staging target, including desktop paths and
        # file modes, followed by uninstall confined to the staging directory.
        stage = self.work / 'stage'
        args = ['/usr/bin/make', '-C', str(self.work / 'repo'), 'PREFIX=/usr', f'DESTDIR={stage}']
        subprocess.run([*args, 'install-files'], check=True, capture_output=True)
        self.assertEqual((stage / 'usr/bin/canoscope').stat().st_mode & 0o777, 0o755)
        desktop = stage / 'usr/share/applications/canoscope.desktop'
        self.assertIn('Exec="/usr/bin/canoscope"', desktop.read_text())
        self.assertNotIn(str(stage), desktop.read_text())
        subprocess.run([*args, 'uninstall'], check=True, capture_output=True)
        self.assertFalse((stage / 'usr/bin/canoscope').exists())
        self.assertFalse(desktop.exists())


if __name__ == '__main__':
    unittest.main(verbosity=2)
