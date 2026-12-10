import base64
import csv
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

from gmssh_windows_bridge import __version__
from gmssh_windows_bridge import macos_update as update
from gmssh_windows_bridge.macos_launcher import write_asar


@unittest.skipUnless(os.name == 'posix', 'Mac updater requires POSIX ownership and locking')
class MacUpdateTests(unittest.TestCase):
    app_id = 'local.gmssh.windows.launcher'

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        # macOS may expose its default temporary directory through /var -> /private/var.
        # Use the same canonical paths as inspect() in the synthetic runtime state.
        self.root = Path(self.temporary.name).resolve()
        self.app = self.root / 'Enhanced.app'
        self.prefix = self.root / 'runtime'
        self.site = self.prefix / 'lib/python3.12/site-packages'
        self.site.mkdir(parents=True)
        self.old_dist = f'{update.PACKAGE}-{update.BASE_VERSION}.dist-info'
        self.dist = f'{update.PACKAGE}-{__version__}.dist-info'
        for name in (update.PACKAGE, self.old_dist):
            (self.site / name).mkdir()
            (self.site / name / 'original.txt').write_text('original-runtime')
        (self.site / self.old_dist / 'METADATA').write_text(
            'Name: gmssh-windows-bridge\nVersion: ' + update.BASE_VERSION + '\n')
        (self.site / update.PACKAGE / '__init__.py').write_text(
            '__version__ = "' + update.BASE_VERSION + '"\n')
        record = io.StringIO()
        writer = csv.writer(record, lineterminator='\n')
        for name in (update.PACKAGE, self.old_dist):
            for item in sorted((self.site / name).rglob('*')):
                if item.is_file():
                    body = item.read_bytes()
                    digest = base64.urlsafe_b64encode(hashlib.sha256(body).digest()).rstrip(b'=').decode()
                    writer.writerow([item.relative_to(self.site).as_posix(), 'sha256=' + digest, len(body)])
        writer.writerow(['../../../bin/gmssh-windows-bridge', 'sha256=not-read-outside-runtime', '123'])
        writer.writerow([self.old_dist + '/RECORD', '', ''])
        (self.site / self.old_dist / 'RECORD').write_text(record.getvalue())
        for name in update.APP_FILES:
            path = self.app / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b'original-app')
        executable = (struct.pack('<8I', 0xFEEDFACF, 0x0100000C, 0, 2, 1, 24, 0, 0)
                      + struct.pack('<II', 0x1B, 24) + b'u' * 16 + b'original-signature')
        (self.app / 'Contents/MacOS/GMSSH').write_bytes(executable)
        self.files = {'launcher-config.json': json.dumps({'python': '/synthetic/python',
                      'profile': '/synthetic/profile', 'custom': 'preserve-exactly'}).encode(),
                      'gmssh-workspace.js': b'original-workspace', 'other.js': b'original-wrapper'}
        digest = write_asar(self.app / update.APP_FILES[0], self.files)
        self.info = {'CFBundleIdentifier': self.app_id, 'CFBundleName': 'Original helper name',
                     'GMSSHBridgeVersion': update.BASE_VERSION, 'ElectronAsarIntegrity': {
                         'Resources/app.asar': {'algorithm': 'SHA256', 'hash': digest},
                         'Resources/vendor.asar': {'hash': 'unchanged-vendor'}}}
        (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps(self.info))
        (self.app / 'Contents/Resources/launcher-entitlements.plist').write_bytes(plistlib.dumps({}))
        self.state = {'app': self.app, 'info': self.info, 'files': self.files,
                      'python': '/synthetic/python', 'site': self.site, 'prefix': self.prefix}
        self.new_files = {update.PACKAGE + '/__init__.py': ('__version__ = "' + __version__ + '"').encode(),
                          update.PACKAGE + '/desktop_web/gmssh-workspace.js': b'new-workspace',
                          self.dist + '/METADATA': ('Name: gmssh-windows-bridge\nVersion: ' + __version__ + '\n').encode()}
        package = Path(update.__file__).parent
        self.new_files.update({update.PACKAGE + '/' + name: (package / name).read_bytes()
                               for name in update.NATIVE_ENTRY_MODULES})
        self.new_files.update({update.PACKAGE + '/desktop_web/' + name: (package / 'desktop_web' / name).read_bytes()
                               for name in update.NATIVE_ENTRY_ASSETS if name != 'gmssh-workspace.js'})
        self.original_app = {name: (self.app / name).read_bytes() for name in update.APP_FILES}
        self.fail_signing = False

    def fake_run(self, args):
        if str(args[0]) == '/bin/ps':
            return ''
        if str(args[0]) == '/synthetic/python' and 'sysconfig.get_path' in str(args[-1]):
            return json.dumps({'prefix': str(self.prefix), 'base': str(self.root / 'base-python'),
                               'site': str(self.site), 'version': [3, 12]})
        if '--force' in args:
            (self.app / 'Contents/_CodeSignature/CodeResources').write_bytes(b'new-code-resources')
            with (self.app / 'Contents/MacOS/GMSSH').open('ab') as handle:
                handle.write(b'new-signature')
            if self.fail_signing:
                raise subprocess.CalledProcessError(1, ['codesign'])
        return ''

    def assert_restored(self):
        for name, body in self.original_app.items():
            self.assertEqual((self.app / name).read_bytes(), body, name)
        self.assertEqual((self.site / update.PACKAGE / 'original.txt').read_text(), 'original-runtime')
        self.assertTrue((self.site / self.old_dist).is_dir())
        self.assertFalse((self.site / self.dist).exists())
        with update.update_lock(self.prefix):
            pass

    def test_updates_in_place_preserving_config_vendor_identity_and_recoverable_runtime(self):
        with patch.object(update, 'run', side_effect=self.fake_run):
            state = update.inspect(self.app)
            self.assertEqual(state['prefix'], self.prefix)
            self.assertEqual(state['site'], self.site)
            backup = update.apply(state, self.new_files, self.dist)
        files, digest = update.read_asar(self.app / update.APP_FILES[0])
        self.assertEqual(files['gmssh-workspace.js'], b'new-workspace')
        for name, body in update.native_entry_resources(self.new_files).items():
            self.assertEqual(files[name], body, name)
        self.assertEqual(files['launcher-config.json'], self.files['launcher-config.json'])
        self.assertEqual(files['other.js'], b'original-wrapper')
        info = plistlib.loads((self.app / 'Contents/Info.plist').read_bytes())
        self.assertEqual(info['GMSSHBridgeVersion'], __version__)
        self.assertEqual(info['CFBundleIdentifier'], self.app_id)
        self.assertEqual(info['CFBundleName'], self.info['CFBundleName'])
        self.assertEqual(info['ElectronAsarIntegrity']['Resources/app.asar']['hash'], digest)
        self.assertEqual(info['ElectronAsarIntegrity']['Resources/vendor.asar'], self.info['ElectronAsarIntegrity']['Resources/vendor.asar'])
        self.assertEqual(update.executable_uuid(self.app / 'Contents/MacOS/GMSSH'), b'u' * 16)
        self.assertTrue((backup / ('runtime-' + update.PACKAGE) / 'original.txt').is_file())
        self.assertTrue((self.site / self.dist / 'METADATA').is_file())
        with update.update_lock(self.prefix):
            pass

    def test_incomplete_native_entry_payload_is_rejected_before_modifying_the_old_app(self):
        for source in [update.PACKAGE + '/' + name for name in update.NATIVE_ENTRY_MODULES] + [
                update.PACKAGE + '/desktop_web/' + name for name in update.NATIVE_ENTRY_ASSETS]:
            incomplete = {name: body for name, body in self.new_files.items() if name != source}
            with self.subTest(missing=source), patch.object(update, 'run', side_effect=self.fake_run):
                with self.assertRaisesRegex(ValueError, '缺少完整'):
                    update.apply(self.state, incomplete, self.dist)
            self.assert_restored()
            self.assertFalse((self.prefix / '.gmssh-updates').exists())

    def test_sign_failure_restores_signature_executable_app_and_runtime_bytes(self):
        self.fail_signing = True
        with patch.object(update, 'run', side_effect=self.fake_run):
            with self.assertRaises(subprocess.CalledProcessError):
                update.apply(self.state, self.new_files, self.dist)
        self.assert_restored()

    def test_identifier_change_during_signing_restores_original_app_and_runtime(self):
        def changed_identity(args):
            result = self.fake_run(args)
            if '--force' in args:
                info = plistlib.loads((self.app / 'Contents/Info.plist').read_bytes())
                info['CFBundleIdentifier'] = 'com.unexpected.replacement'
                (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
            return result

        with patch.object(update, 'run', side_effect=changed_identity):
            with self.assertRaisesRegex(ValueError, '应用标识'):
                update.apply(self.state, self.new_files, self.dist)
        self.assert_restored()

    def test_successful_update_can_be_rolled_back_and_corrupt_backups_are_rejected(self):
        with patch.object(update, 'run', side_effect=self.fake_run):
            backup = update.apply(self.state, self.new_files, self.dist)
            saved = backup / update.APP_FILES[0]
            body = saved.read_bytes()
            saved.write_bytes(b'changed-backup')
            with self.assertRaisesRegex(ValueError, '回退文件校验'):
                update.restore(self.state, backup)
            self.assertEqual((self.site / update.PACKAGE / '__init__.py').read_bytes(), self.new_files[update.PACKAGE + '/__init__.py'])
            saved.write_bytes(body)
            update.restore(self.state, backup)
        self.assert_restored()

    def test_running_app_and_existing_lock_are_preserved_without_updates(self):
        with patch.object(update, 'run', return_value='42 ' + str(self.app / 'Contents/MacOS/GMSSH')):
            with self.assertRaisesRegex(ValueError, '正常退出'):
                update.ensure_stopped(self.app)
        lock = self.prefix / '.gmssh-update.lock'
        lock.write_text('another-update')
        with update.update_lock(self.prefix), patch.object(update, 'run', side_effect=self.fake_run):
            with self.assertRaisesRegex(ValueError, '另一个更新'):
                update.apply(self.state, self.new_files, self.dist)
        self.assertEqual(lock.read_text(), 'another-update')
        self.assertEqual((self.app / update.APP_FILES[0]).read_bytes(), self.original_app[update.APP_FILES[0]])

    def test_asar_tampering_and_unsupported_app_are_rejected_before_mutation(self):
        archive = self.app / update.APP_FILES[0]
        archive.write_bytes(archive.read_bytes()[:-1] + b'x')
        with self.assertRaisesRegex(ValueError, '完整性'):
            update.read_asar(archive)
        self.info['GMSSHBridgeVersion'] = '0.4.0a8'
        (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps(self.info))
        with patch.object(update, 'run', side_effect=self.fake_run):
            with self.assertRaisesRegex(ValueError, '版本.*0.4.0a8.*0.4.0a38'):
                update.inspect(self.app)

    def test_unrecognized_preview_identifiers_are_not_accepted_by_prefix(self):
        for app_id in ('com.gmssh.com', 'local.gmssh.windows.launcher.preview',
                       'local.gmssh.windows.launcher.preview.unlock226',
                       'local.gmssh.windows.launcher.preview.unlock225.other', '', ['invalid-id']):
            with self.subTest(app_id=app_id):
                info = dict(self.info, CFBundleIdentifier=app_id)
                (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
                with patch.object(update, 'run', side_effect=self.fake_run):
                    with self.assertRaisesRegex(ValueError, '应用标识'):
                        update.inspect(self.app)
                self.assertFalse((self.prefix / '.gmssh-updates').exists())

    def test_preflight_still_requires_valid_signature_and_matching_asar(self):
        with patch.object(update, 'run', side_effect=subprocess.CalledProcessError(1, ['codesign'])):
            with self.assertRaises(subprocess.CalledProcessError):
                update.inspect(self.app)
        self.info['ElectronAsarIntegrity']['Resources/app.asar']['hash'] = 'unexpected-header'
        (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps(self.info))
        with patch.object(update, 'run', side_effect=self.fake_run):
            with self.assertRaisesRegex(ValueError, 'ASAR'):
                update.inspect(self.app)
        self.assertFalse((self.prefix / '.gmssh-updates').exists())

    def test_preflight_requires_recoverable_runtime_version_and_executable_uuid(self):
        metadata = self.site / self.old_dist / 'METADATA'
        original = metadata.read_bytes()
        metadata.write_text('Name: gmssh-windows-bridge\nVersion: 0.4.0a8\n')
        with patch.object(update, 'run', side_effect=self.fake_run):
            with self.assertRaisesRegex(ValueError, '运行环境版本'):
                update.inspect(self.app)
            metadata.write_bytes(original)
            (self.app / 'Contents/MacOS/GMSSH').write_bytes(b'not-a-mach-o-executable')
            with self.assertRaisesRegex(ValueError, 'Mach-O'):
                update.inspect(self.app)
        self.assertFalse((self.prefix / '.gmssh-updates').exists())

    def test_shared_and_external_python_package_locations_are_not_modified(self):
        for value in ({'prefix': str(self.prefix), 'base': str(self.prefix), 'site': str(self.site), 'version': [3, 12]},
                      {'prefix': str(self.prefix), 'base': str(self.root), 'site': str(self.root / 'outside'), 'version': [3, 12]}):
            with patch.object(update, 'run', return_value=json.dumps(value)):
                with self.assertRaises(ValueError):
                    update.runtime_layout('/synthetic/python')

    def test_recovery_uses_verified_backup_when_current_signature_or_package_is_incomplete(self):
        with patch.object(update, 'run', side_effect=self.fake_run):
            backup = update.apply(self.state, self.new_files, self.dist)
        # Simulate an interrupted replacement; recovery must not need a working new package.
        (self.site / update.PACKAGE).rename(self.root / 'interrupted-package')
        (self.app / 'Contents/_CodeSignature/CodeResources').unlink()
        with patch.object(update, 'run', side_effect=self.fake_run), \
                patch.object(update, 'runtime_layout', return_value=(self.prefix, self.site)):
            state = update.inspect(self.app, recovery=backup)
            update.restore(state, backup)
        self.assert_restored()

    def test_explicit_cli_rollback_restores_identity_config_and_runtime(self):
        wheel = self.wheel()
        with patch.object(update, 'run', side_effect=self.fake_run):
            backup = update.apply(update.inspect(self.app), self.new_files, self.dist)
            args = ['update', '--wheel', str(wheel), '--app', str(self.app), '--rollback', str(backup)]
            with patch.object(sys, 'argv', args), patch.object(sys, 'platform', 'darwin'):
                self.assertEqual(update.main(), 0)
        self.assert_restored()

    def test_rollback_rejects_missing_or_changed_runtime_before_replacing_any_files(self):
        with patch.object(update, 'run', side_effect=self.fake_run):
            backup = update.apply(self.state, self.new_files, self.dist)
            current = {name: (self.app / name).read_bytes() for name in update.APP_FILES}
            for name in (update.PACKAGE, self.old_dist):
                original = backup / ('runtime-' + name)
                with self.subTest(name=name, damage='missing'):
                    moved = self.root / ('missing-' + name)
                    original.rename(moved)
                    try:
                        with self.assertRaisesRegex(ValueError, '运行环境'):
                            update.restore(self.state, backup)
                    finally:
                        moved.rename(original)
                with self.subTest(name=name, damage='changed'):
                    item = original / 'original.txt'
                    saved = item.read_bytes()
                    item.write_bytes(b'corrupted-backup')
                    try:
                        with self.assertRaisesRegex(ValueError, '运行环境'):
                            update.restore(self.state, backup)
                    finally:
                        item.write_bytes(saved)
                self.assertEqual({name: (self.app / name).read_bytes() for name in update.APP_FILES}, current)
                self.assertEqual((self.site / update.PACKAGE / '__init__.py').read_bytes(),
                                 self.new_files[update.PACKAGE + '/__init__.py'])
                self.assertTrue((self.site / self.dist).is_dir())
                self.assertFalse((backup / 'ROLLED_BACK').exists())


    def test_rollback_can_resume_after_each_runtime_rename_and_repeat_without_displacing_evidence(self):
        for boundary in range(1, 5):
            with self.subTest(boundary=boundary):
                case = type(self)()
                case.setUp()
                self.addCleanup(case.doCleanups)
                rename = Path.rename
                calls = 0

                def interrupted(path, target):
                    nonlocal calls
                    result = rename(path, target)
                    calls += 1
                    if calls == boundary:
                        raise OSError('synthetic interruption after runtime rename')
                    return result

                with patch.object(update, 'run', side_effect=case.fake_run):
                    backup = update.apply(case.state, case.new_files, case.dist)
                    with patch.object(Path, 'rename', interrupted):
                        with self.assertRaises(OSError):
                            update.restore(case.state, backup)
                    update.restore(case.state, backup)
                    evidence = {p.relative_to(backup).as_posix(): p.read_bytes()
                                for p in backup.rglob('*') if p.is_file()}
                    update.restore(case.state, backup)
                    self.assertEqual({p.relative_to(backup).as_posix(): p.read_bytes()
                                      for p in backup.rglob('*') if p.is_file()}, evidence)
                case.assert_restored()


    def test_rollback_restores_missing_signature_directory(self):
        with patch.object(update, 'run', side_effect=self.fake_run):
            backup = update.apply(self.state, self.new_files, self.dist)
            shutil.rmtree(self.app / 'Contents/_CodeSignature')
            update.restore(update.inspect(self.app, recovery=backup), backup)
        self.assert_restored()


    def test_failed_update_restores_after_each_runtime_rename(self):
        for boundary in range(1, 5):
            with self.subTest(boundary=boundary):
                case = type(self)()
                case.setUp()
                self.addCleanup(case.doCleanups)
                rename = Path.rename
                calls = 0

                def interrupted(path, target):
                    nonlocal calls
                    result = rename(path, target)
                    calls += 1
                    if calls == boundary:
                        raise OSError('synthetic interruption after update rename')
                    return result

                with patch.object(update, 'run', side_effect=case.fake_run), \
                        patch.object(Path, 'rename', interrupted):
                    with self.assertRaisesRegex(OSError, 'synthetic interruption'):
                        update.apply(case.state, case.new_files, case.dist)
                case.assert_restored()


    def test_rollback_conflicts_are_rejected_before_moving_either_runtime_component(self):
        with patch.object(update, 'run', side_effect=self.fake_run):
            backup = update.apply(self.state, self.new_files, self.dist)
            for conflict in (backup / ('replaced-' + update.PACKAGE), self.site / self.old_dist):
                with self.subTest(conflict=conflict.name):
                    conflict.mkdir()
                    (conflict / 'keep.txt').write_text('unrelated evidence')
                    try:
                        with self.assertRaisesRegex(ValueError, '目标已存在'):
                            update.restore(self.state, backup)
                        self.assertEqual((conflict / 'keep.txt').read_text(), 'unrelated evidence')
                        self.assertTrue((backup / ('runtime-' + update.PACKAGE)).is_dir())
                        self.assertTrue((backup / ('runtime-' + self.old_dist)).is_dir())
                        self.assertTrue((self.site / self.dist).is_dir())
                        self.assertFalse((backup / 'ROLLED_BACK').exists())
                    finally:
                        shutil.rmtree(conflict)
            # An already-restored old dist-info and a still-installed new one
            # is not a valid interrupted transaction; do not bless both versions.
            (backup / ('runtime-' + self.old_dist)).rename(self.site / self.old_dist)
            with self.assertRaisesRegex(ValueError, '目标已存在'):
                update.restore(self.state, backup)
            self.assertTrue((backup / ('runtime-' + update.PACKAGE)).is_dir())
            self.assertTrue((self.site / self.dist).is_dir())
            self.assertFalse((backup / 'ROLLED_BACK').exists())


    def test_legacy_record_rejects_missing_unsafe_or_duplicate_owned_files(self):
        with patch.object(update, 'run', side_effect=self.fake_run):
            backup = update.apply(self.state, self.new_files, self.dist)
            manifest = json.loads((backup / 'manifest.json').read_text())
            manifest.pop('runtime', None)
            (backup / 'manifest.json').write_text(json.dumps(manifest))
            record = backup / ('runtime-' + self.old_dist) / 'RECORD'
            original = record.read_text()
            rows = original.splitlines(keepends=True)
            for damaged in (''.join(rows[1:]), original + rows[0],
                            original + update.PACKAGE + '/../outside,sha256=ignored,1\n',
                            'not,a,valid,record\n'):
                with self.subTest(damaged=damaged[-60:]):
                    record.write_text(damaged)
                    with self.assertRaisesRegex(ValueError, '运行环境'):
                        update.restore(self.state, backup)
                    self.assertTrue((self.site / self.dist).is_dir())
                    self.assertFalse((backup / 'ROLLED_BACK').exists())
                    self.assertNotIn('runtime', json.loads((backup / 'manifest.json').read_text()))
            record.write_text(original)
            # Unhashed bytecode may be absent/stale in pip's RECORD. It must
            # remain a regular file and is fingerprinted at legacy recovery.
            cache = backup / ('runtime-' + update.PACKAGE) / '__pycache__'
            cache.mkdir()
            (cache / '__init__.cpython-312.pyc').write_bytes(b'synthetic-bytecode')
            with record.open('a') as handle:
                handle.write(update.PACKAGE + '/__pycache__/missing.cpython-312.pyc,,\n')
            update.restore(self.state, backup)
        self.assert_restored()


    def test_legacy_a40_backup_validates_installed_record_before_rollback(self):
        with patch.object(update, 'run', side_effect=self.fake_run):
            backup = update.apply(self.state, self.new_files, self.dist)
            manifest = json.loads((backup / 'manifest.json').read_text())
            manifest.pop('runtime', None)
            (backup / 'manifest.json').write_text(json.dumps(manifest))
            original = backup / ('runtime-' + update.PACKAGE) / 'original.txt'
            body = original.read_bytes()
            original.write_bytes(b'corrupt-legacy-backup')
            with self.assertRaisesRegex(ValueError, '运行环境'):
                update.restore(self.state, backup)
            self.assertTrue((self.site / self.dist).is_dir())
            self.assertFalse((backup / 'ROLLED_BACK').exists())
            original.write_bytes(body)
            update.restore(self.state, backup)
            self.assertIn('runtime', json.loads((backup / 'manifest.json').read_text()))
            update.restore(self.state, backup)
        self.assert_restored()


    def test_native_entry_update_recovers_after_asar_swap_before_metadata(self):
        replace = update.replace_bytes
        interrupted = False

        def stop_after_asar(path, body, mode):
            nonlocal interrupted
            replace(path, body, mode)
            if path == self.app / update.APP_FILES[0] and not interrupted:
                interrupted = True
                files, _ = update.read_asar(path)
                for name, expected in update.native_entry_resources(self.new_files).items():
                    self.assertEqual(files[name], expected, name)
                self.assertEqual(files['launcher-config.json'], self.files['launcher-config.json'])
                raise OSError('synthetic interruption after native ASAR swap')

        with patch.object(update, 'run', side_effect=self.fake_run), \
                patch.object(update, 'replace_bytes', side_effect=stop_after_asar):
            with self.assertRaisesRegex(OSError, 'native ASAR swap'):
                update.apply(self.state, self.new_files, self.dist)
        self.assertTrue(interrupted)
        self.assert_restored()
        backup = self.prefix / '.gmssh-updates' / __version__
        self.assertIn('runtime', json.loads((backup / 'manifest.json').read_text()))

    def test_legacy_native_rollback_saves_fingerprints_atomically_and_resumes(self):
        with patch.object(update, 'run', side_effect=self.fake_run):
            backup = update.apply(self.state, self.new_files, self.dist)
            files, _ = update.read_asar(self.app / update.APP_FILES[0])
            for name, expected in update.native_entry_resources(self.new_files).items():
                self.assertEqual(files[name], expected, name)
            manifest_path = backup / 'manifest.json'
            manifest = json.loads(manifest_path.read_text())
            for name in ('runtime', 'baseVersion', 'targetVersion'):
                manifest.pop(name, None)
            manifest_path.write_text(json.dumps(manifest))
            legacy = manifest_path.read_bytes()
            current = {name: (self.app / name).read_bytes() for name in update.APP_FILES}
            replace = os.replace

            def fail_manifest(source, destination):
                if Path(destination) == manifest_path:
                    raise OSError('synthetic fingerprint commit failure')
                return replace(source, destination)

            with patch.object(os, 'replace', side_effect=fail_manifest):
                with self.assertRaisesRegex(OSError, 'fingerprint commit'):
                    update.restore(self.state, backup)
            self.assertEqual(manifest_path.read_bytes(), legacy)
            self.assertEqual({name: (self.app / name).read_bytes() for name in update.APP_FILES}, current)
            self.assertTrue((backup / ('runtime-' + update.PACKAGE)).is_dir())
            self.assertTrue((backup / ('runtime-' + self.old_dist)).is_dir())
            self.assertFalse((backup / ('replaced-' + update.PACKAGE)).exists())
            self.assertFalse(list(backup.glob('.gmssh-update-*')))
            rename = Path.rename
            calls = 0

            def stop_after_package(path, target):
                nonlocal calls
                result = rename(path, target)
                calls += 1
                if calls == 2:
                    raise OSError('synthetic interrupted legacy native rollback')
                return result

            with patch.object(Path, 'rename', stop_after_package):
                with self.assertRaisesRegex(OSError, 'legacy native rollback'):
                    update.restore(self.state, backup)
            upgraded = json.loads(manifest_path.read_text())
            self.assertEqual(update.runtime_fingerprint(self.site / update.PACKAGE),
                             upgraded['runtime'][update.PACKAGE])
            shutil.rmtree(self.app / 'Contents/_CodeSignature')
            update.restore(update.inspect(self.app, recovery=backup), backup)
            self.assert_restored()
            evidence = {p.relative_to(backup).as_posix(): p.read_bytes()
                        for p in backup.rglob('*') if p.is_file()}
            update.restore(self.state, backup)
            self.assertEqual({p.relative_to(backup).as_posix(): p.read_bytes()
                              for p in backup.rglob('*') if p.is_file()}, evidence)

    def test_wheel_version_assignments_and_metadata_are_checked_statically(self):
        init = update.PACKAGE + '/__init__.py'
        metadata = self.dist + '/METADATA'
        for extra in (
                {init: ('# "' + __version__ + '"\n__version__ = "' + update.BASE_VERSION + '"\n').encode()},
                {metadata: ('Name: gmssh-windows-bridge\nVersion: ' + update.BASE_VERSION + '\n').encode()},
                {metadata: ('Name: unrelated-package\nVersion: ' + __version__ + '\n').encode()},
                {init: b'__version__ = (\n'}):
            with self.subTest(files=list(extra)), self.assertRaisesRegex(ValueError, '版本'):
                update.read_wheel(self.wheel(extra=extra))
        body = ('__version__ = "' + __version__ + '"\nraise RuntimeError("must not execute")\n').encode()
        files, _ = update.read_wheel(self.wheel(extra={init: body}))
        self.assertEqual(files[init], body)

    def test_version_record_conflicts_are_rejected_before_runtime_or_native_app_changes(self):
        with patch.object(update, 'run', side_effect=self.fake_run):
            with self.assertRaisesRegex(ValueError, '版本'):
                update.apply(self.state, self.new_files, update.PACKAGE + '-0.4.0a39.dist-info')
            self.assertFalse((self.prefix / '.gmssh-updates').exists())
            self.assert_restored()
            backup = update.apply(self.state, self.new_files, self.dist)
            path = backup / 'manifest.json'
            original = path.read_bytes()
            current = {name: (self.app / name).read_bytes() for name in update.APP_FILES}
            for key, value in [('baseVersion', '0.4.0a39'), ('targetVersion', '../outside')]:
                manifest = json.loads(original)
                manifest[key] = value
                path.write_text(json.dumps(manifest))
                with self.subTest(field=key), self.assertRaisesRegex(ValueError, '版本'):
                    update.restore(self.state, backup)
                self.assertEqual({name: (self.app / name).read_bytes() for name in update.APP_FILES}, current)
                self.assertTrue((backup / ('runtime-' + update.PACKAGE)).is_dir())
                self.assertTrue((self.site / self.dist).is_dir())
                self.assertFalse((backup / 'ROLLED_BACK').exists())
            path.write_bytes(original)
            update.restore(self.state, backup)
        self.assert_restored()

    def wheel(self, extra=None, changed=False):
        path = self.root / 'update.whl'
        files = dict(self.new_files)
        if extra:
            files.update(extra)
        record = io.StringIO()
        writer = csv.writer(record, lineterminator='\n')
        for name, body in files.items():
            digest = base64.urlsafe_b64encode(hashlib.sha256(body).digest()).rstrip(b'=').decode()
            writer.writerow([name, 'sha256=' + digest, len(body)])
        writer.writerow([self.dist + '/RECORD', '', ''])
        files[self.dist + '/RECORD'] = record.getvalue().encode()
        if changed:
            files[update.PACKAGE + '/__init__.py'] += b'changed'
        with zipfile.ZipFile(path, 'w') as archive:
            for name, body in files.items():
                archive.writestr(name, body)
        return path

    def test_wheel_records_and_paths_are_checked_before_extraction(self):
        files, dist = update.read_wheel(self.wheel())
        self.assertEqual(dist, self.dist)
        self.assertEqual(files[update.PACKAGE + '/desktop_web/gmssh-workspace.js'], b'new-workspace')
        with self.assertRaisesRegex(ValueError, '文件校验'):
            update.read_wheel(self.wheel(changed=True))
        for name in ('../escape.py', '/absolute.py', update.PACKAGE + '/../outside.py', 'other_package/file.py'):
            with self.assertRaisesRegex(ValueError, '路径'):
                update.read_wheel(self.wheel(extra={name: b'unsafe'}))
        self.assertFalse((self.root / 'escape.py').exists())

    def test_check_only_does_not_apply_and_non_mac_execution_is_refused(self):
        args = ['update', '--wheel', str(self.wheel()), '--app', str(self.app), '--check']
        with patch.object(sys, 'argv', args), patch.object(sys, 'platform', 'darwin'), \
                patch.object(update, 'run', side_effect=self.fake_run), patch.object(update, 'apply') as apply:
            self.assertEqual(update.main(), 0)
            apply.assert_not_called()
        self.assertFalse((self.prefix / '.gmssh-updates').exists())
        self.assertEqual({name: (self.app / name).read_bytes() for name in update.APP_FILES}, self.original_app)
        self.assertEqual((self.site / update.PACKAGE / 'original.txt').read_text(), 'original-runtime')
        with patch.object(sys, 'argv', args), patch.object(sys, 'platform', 'linux'):
            with self.assertRaises(SystemExit) as result:
                update.main()
            self.assertEqual(result.exception.code, 1)


class KnownPreviewMacUpdateTests(MacUpdateTests):
    app_id = 'local.gmssh.windows.launcher.preview.unlock225'


if __name__ == '__main__':
    unittest.main()
