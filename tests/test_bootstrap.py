"""Exercise the installer build phase without root, apt, network or Pi hardware."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
MOCK = r'''#!/usr/bin/env python3
import json, os, pathlib, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
with open(os.environ['COMMAND_LOG'], 'a') as f:
    f.write(json.dumps([name, args, os.getcwd(), {
        k: os.environ.get(k) for k in ('PWD','GOARCH','GOARM','CGO_ENABLED','GOMAXPROCS')
    }]) + '\n')
release = os.environ['TEST_KERNEL']
if name == 'uname': print(release)
elif name == 'dpkg': print(os.environ['TEST_ARCH'])
elif name == 'apt-cache': sys.exit(int(os.environ.get('NO_EXACT_HEADERS', '0')))
elif name == 'make':
    assert os.getcwd() == os.environ['PWD']
    assert os.getcwd().endswith('/ipod-gadget/gadget')
    assert 'KERNEL_PATH=' + os.environ['BUILD_DIR'] in args
    for mod in ('g_ipod_audio','g_ipod_hid','g_ipod_gadget'):
        p = pathlib.Path(mod + '.ko')
        if 'clean' in args: p.unlink(missing_ok=True)
        else: p.write_text(release)
elif name == 'modinfo': print(os.environ.get('BAD_VERMAGIC', release) + ' mod_unload')
'''


class BootstrapBuildTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.checkout = self.base / 'bt2iap'
        self.log = self.base / 'commands.jsonl'
        bins = self.base / 'bin'
        bins.mkdir()
        for name in ('apt', 'apt-cache', 'git', 'uname', 'dpkg', 'make', 'go', 'modinfo'):
            p = bins / name
            p.write_text(MOCK)
            p.chmod(0o755)
        for name in ('ipod-gadget', 'ipod'):
            (self.checkout / 'vendor' / name / '.git').mkdir(parents=True)
        self.gadget = self.checkout / 'vendor/ipod-gadget/gadget'
        self.gadget.mkdir()
        source = (ROOT / 'scripts/bootstrap.sh').read_text()
        # Stop before boot/config installation; all system-changing commands in
        # this phase are mocked. Temp paths also contain every build artifact.
        source = source.split('## === /boot/config.txt patch ===')[0]
        source = source.replace('\nrequire_root\n', '\n:\n')
        source = source.replace('BOOT_DIR="$(detect_boot_dir)"', 'BOOT_DIR="/unused"')
        source = source.replace('/opt/bt2iap', str(self.checkout))
        source = source.replace('/lib/modules', str(self.base / 'modules'))
        self.script = self.base / 'bootstrap.sh'
        self.script.write_text(source)
        self.env = dict(os.environ, PATH=f'{bins}:/usr/bin:/bin',
                        COMMAND_LOG=str(self.log), TEST_ARCH='armhf')
        self.kernel('6.12.1-rpi-v6')

    def kernel(self, release, headers=True):
        build = self.base / 'modules' / release / 'build'
        self.env.update(TEST_KERNEL=release, BUILD_DIR=str(build))
        if headers:
            (build / 'include/generated').mkdir(parents=True)
            (build / 'include/generated/utsrelease.h').write_text(f'#define UTS_RELEASE "{release}"\n')
            for name in ('Makefile', 'include/generated/autoconf.h', 'Module.symvers'):
                (build / name).write_text('test fixture\n')

    def run_bootstrap(self):
        return subprocess.run(['bash', str(self.script)], env=self.env,
                              cwd=self.base, capture_output=True, text=True)

    def commands(self, name):
        return [row for line in self.log.read_text().splitlines()
                if (row := json.loads(line))[0] == name]

    def test_v6_packages_working_directory_and_go_settings(self):
        result = self.run_bootstrap()
        self.assertEqual(result.returncode, 0, result.stderr)
        apt = str(self.commands('apt'))
        self.assertIn('bluez-alsa-utils', apt)
        self.assertIn('alsa-utils', apt)
        self.assertIn('linux-headers-6.12.1-rpi-v6', apt)
        self.assertNotIn('raspberrypi-kernel-headers', apt)
        builds = self.commands('make')
        self.assertEqual(len(builds), 2)
        self.assertIn('clean', builds[0][1])
        self.assertTrue(all(row[2] == str(self.gadget) for row in builds))
        go = self.commands('go')[0]
        self.assertEqual(go[3]['GOARCH'], 'arm')
        self.assertEqual(go[3]['GOARM'], '6')
        self.assertEqual(go[3]['CGO_ENABLED'], '0')
        self.assertEqual(go[3]['GOMAXPROCS'], '1')
        self.assertIn('-p', go[1])

    def test_kernel_update_rebuilds_existing_modules(self):
        self.assertEqual(self.run_bootstrap().returncode, 0)
        self.kernel('6.12.2-rpi-v6')
        result = self.run_bootstrap()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.gadget / 'g_ipod_audio.ko').read_text(), '6.12.2-rpi-v6')
        self.assertEqual(len(self.commands('go')), 2)
        self.assertEqual(len(self.commands('make')), 4)

    def test_zero2_64bit(self):
        self.kernel('6.12.1-rpi-v8')
        self.env['TEST_ARCH'] = 'arm64'
        result = self.run_bootstrap()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.commands('go')[0][3]['GOARCH'], 'arm64')

    def test_missing_running_headers_stops_with_reboot_instruction(self):
        self.kernel('6.12.0-rpi-v6', headers=False)
        self.env['NO_EXACT_HEADERS'] = '1'
        result = self.run_bootstrap()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('linux-image-rpi-v6', str(self.commands('apt')))
        self.assertIn('linux-headers-rpi-v6', str(self.commands('apt')))
        self.assertIn('sudo reboot', result.stderr)
        self.assertIn('bootstrap.sh', result.stderr)
        self.assertEqual(self.commands('git'), [])

    def test_wrong_header_release_stops_before_vendor_build(self):
        release_file = Path(self.env['BUILD_DIR']) / 'include/generated/utsrelease.h'
        release_file.write_text('#define UTS_RELEASE "6.12.2-rpi-v6"\n')
        result = self.run_bootstrap()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('not usable', result.stderr)
        self.assertEqual(self.commands('git'), [])

    def test_wrong_module_vermagic_fails(self):
        self.env['BAD_VERMAGIC'] = '6.12.0-rpi-v6'
        result = self.run_bootstrap()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('wrong kernel vermagic', result.stderr)
        self.assertEqual(self.commands('go'), [])


if __name__ == '__main__':
    unittest.main()
