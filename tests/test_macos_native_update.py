"""Real file transactions; OS signature/Electron calls are synthetic here."""
import base64
import csv
import hashlib
import io
import json
import multiprocessing
import os
from pathlib import Path
import plistlib
import time
import unittest
from unittest.mock import patch
import zipfile

from gmssh_windows_bridge import macos_update as update
from gmssh_windows_bridge import macos_native_update as native
from gmssh_windows_bridge.macos_launcher import write_asar
import test_macos_update as legacy


@unittest.skipUnless(os.name == 'posix', 'Mac file and ownership model')
class NativeMacTransactionTests(unittest.TestCase):
    app_id = 'local.gmssh.windows.launcher'
    fake_run = legacy.MacUpdateTests.fake_run

    def setUp(self):
        legacy.MacUpdateTests.setUp(self)
        base = '0.4.0a40'
        old = self.site/self.old_dist
        self.old_dist = f'{update.PACKAGE}-{base}.dist-info'
        old.rename(self.site/self.old_dist)
        (self.site/self.old_dist/'METADATA').write_text('Name: gmssh-windows-bridge\nVersion: '+base+'\n')
        (self.site/update.PACKAGE/'__init__.py').write_text('__version__ = "'+base+'"\n')
        (self.prefix/'bin').mkdir()
        self.python = str(self.prefix/'bin/python')
        Path(self.python).write_text('synthetic-python')
        (self.root/'profile').mkdir()
        (self.root/'native-isolation-kind').write_text(native.ISOLATION_MARKER)
        self.files['launcher-config.json'] = json.dumps(dict(python=self.python, profile=str(self.root/'profile'), pairingOnly=True)).encode()
        package = Path(update.__file__).parent
        for name in native.MODULES:
            self.files[name] = (package/name).read_bytes()
        self.info.update(GMSSHBridgeVersion=base, GMSSHUpdateProtocol=1)
        digest = write_asar(self.app/update.APP_FILES[0], self.files)
        self.info['ElectronAsarIntegrity']['Resources/app.asar']['hash'] = digest
        (self.app/'Contents/Info.plist').write_bytes(plistlib.dumps(self.info))
        self.original_app = {name: (self.app/name).read_bytes() for name in update.APP_FILES}
        self.supervisor = native.NativeMacSupervisor(self.root, self.app)
        self.probes = []
        self.addCleanup(patch.stopall)
        patch.object(update, 'run', side_effect=self.native_run).start()
        patch.object(self.supervisor, 'probe', side_effect=self.probe).start()

    def native_run(self, args):
        return self.fake_run(['/synthetic/python' if str(args[0]) == self.python else args[0], *args[1:]])

    def probe(self, record, version):
        # Explicit test double: native codesign/Electron still require a Mac.
        info = plistlib.loads((self.app/'Contents/Info.plist').read_bytes())
        self.assertEqual(info['GMSSHBridgeVersion'], version)
        self.assertEqual(info['CFBundleIdentifier'], self.app_id)
        self.assertEqual(update.executable_uuid(self.app/'Contents/MacOS/GMSSH'), b'u'*16)
        self.supervisor.set_fence(record, 'healthy', version)
        self.probes.append(version)

    def candidate(self, target='0.4.0a41', base='0.4.0a40'):
        dist = f'{update.PACKAGE}-{target}.dist-info'
        files = {source: self.files.get(name, b'synthetic-source') for name, source in native.WRAPPER_SOURCES.items()}
        files[update.PACKAGE+'/__init__.py'] = ('__version__ = "'+target+'"\n').encode()
        files[dist+'/METADATA'] = ('Name: gmssh-windows-bridge\nVersion: '+target+'\n').encode()
        record = io.StringIO(); writer = csv.writer(record, lineterminator='\n')
        for name, body in files.items():
            writer.writerow([name, 'sha256='+base64.urlsafe_b64encode(hashlib.sha256(body).digest()).rstrip(b'=').decode(), str(len(body))])
        writer.writerow([dist+'/RECORD', '', ''])
        files[dist+'/RECORD'] = record.getvalue().encode()
        wheel = self.root/f'{update.PACKAGE}-{target}-py3-none-any.whl'
        with zipfile.ZipFile(wheel, 'w') as archive:
            for name, body in files.items(): archive.writestr(name, body)
        digest = hashlib.sha256(wheel.read_bytes()).hexdigest()
        return dict(digest=digest, canInstall=False, manifest=dict(release=target, fromVersions=[base],
                    issued=int(time.time())-60, expires=int(time.time())+3600,
                    files=[dict(path=wheel.name, size=wheel.stat().st_size, sha256=digest)])), wheel

    def test_subsequent_versions_repeated_apply_and_explicit_recovery(self):
        candidate, wheel = self.candidate()
        self.assertEqual(self.supervisor.apply(candidate, wheel)['phase'], 'committed')
        self.supervisor.apply(candidate, wheel)
        self.assertEqual(self.probes, ['0.4.0a41'])
        candidate2, wheel2 = self.candidate('0.4.0a42', '0.4.0a41')
        self.supervisor.apply(candidate2, wheel2)
        self.assertEqual(self.supervisor.recover()['version'], '0.4.0a41')
        self.supervisor.recover()
        self.assertEqual(self.probes, ['0.4.0a41', '0.4.0a42', '0.4.0a41'])
        files, _ = update.read_asar(self.app/update.APP_FILES[0])
        self.assertEqual(files['launcher-config.json'], self.files['launcher-config.json'])
        self.assertEqual(files['other.js'], b'original-wrapper')
        self.assertEqual(update.executable_uuid(self.app/'Contents/MacOS/GMSSH'), b'u'*16)
        self.assertEqual(len(list((self.root/'.native-update-history').glob('*.json'))), 1)

    def test_known_preview_retains_identity(self):
        self.app_id = 'local.gmssh.windows.launcher.preview.unlock225'
        self.info['CFBundleIdentifier'] = self.app_id
        (self.app/'Contents/Info.plist').write_bytes(plistlib.dumps(self.info))
        self.supervisor.apply(*self.candidate())
        self.supervisor.recover()

    def test_unfenced_baseline_and_nonisolated_profile_refuse_before_mutation(self):
        candidate, wheel = self.candidate()
        self.info.pop('GMSSHUpdateProtocol')
        (self.app/'Contents/Info.plist').write_bytes(plistlib.dumps(self.info))
        with self.assertRaisesRegex(ValueError, 'BOOTSTRAP_REQUIRED'): self.supervisor.apply(candidate, wheel)
        self.assertFalse(self.supervisor.journal.exists())
        self.info['GMSSHUpdateProtocol'] = 1
        (self.app/'Contents/Info.plist').write_bytes(plistlib.dumps(self.info))
        (self.root/'profile/user-database').write_text('synthetic-nonempty-profile')
        with self.assertRaisesRegex(ValueError, 'PROFILE_NOT_ISOLATED'): self.supervisor.apply(candidate, wheel)

    def test_expired_or_changed_wheel_is_rejected(self):
        candidate, wheel = self.candidate()
        candidate['manifest']['expires'] = 1
        with self.assertRaisesRegex(ValueError, 'EXPIRED'): self.supervisor.apply(candidate, wheel)
        candidate['manifest']['expires'] = int(time.time())+600
        with wheel.open('ab') as output: output.write(b'changed')
        with self.assertRaisesRegex(ValueError, 'PACKAGE_CHANGED'): self.supervisor.apply(candidate, wheel)
        self.assertFalse(self.supervisor.fence.exists())

    def test_signature_failure_restores_and_retains_original_bytes(self):
        self.fail_signing = True
        with self.assertRaises(Exception): self.supervisor.apply(*self.candidate())
        self.assertEqual(native.read_record(self.supervisor.journal)['phase'], 'rolled-back')
        for name, body in self.original_app.items(): self.assertEqual((self.app/name).read_bytes(), body)
        self.assertFalse(self.supervisor.fence.exists())

    def test_crash_recovery_at_each_durable_boundary(self):
        # fork is confined to temporary files and synthetic native calls.
        for phase in ('prepared', 'package-backed-up', 'metadata-backed-up', 'package-switched', 'metadata-switched', 'app-switched', 'healthy'):
            with self.subTest(phase=phase):
                fixture = NativeMacTransactionTests('test_expired_or_changed_wheel_is_rejected')
                fixture.setUp()
                try:
                    candidate, wheel = fixture.candidate()
                    def work():
                        fixture.supervisor.apply(candidate, wheel, checkpoint=lambda step: os._exit(37) if step == phase else None)
                    child = multiprocessing.get_context('fork').Process(target=work)
                    child.start(); child.join(10)
                    self.assertEqual(child.exitcode, 37)
                    self.assertTrue(fixture.supervisor.fence.exists())
                    fixture.supervisor.recover(); fixture.supervisor.recover()
                    for name, body in fixture.original_app.items(): self.assertEqual((fixture.app/name).read_bytes(), body)
                    self.assertFalse(fixture.supervisor.fence.exists())
                finally: fixture.doCleanups()

    def test_failed_new_and_old_health_keep_fence_for_recovery(self):
        with patch.object(self.supervisor, 'probe', side_effect=ValueError('UPDATE_NATIVE_PROBE_FAILED')):
            with self.assertRaisesRegex(ValueError, 'PROBE_FAILED'): self.supervisor.apply(*self.candidate())
        self.assertTrue(self.supervisor.fence.exists())
        self.supervisor.recover()
        self.assertFalse(self.supervisor.fence.exists())
