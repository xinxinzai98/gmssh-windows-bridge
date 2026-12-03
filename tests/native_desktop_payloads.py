"""Synthetic Mac ASAR install/update/rollback resources; no native application runs."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
from unittest.mock import patch
from gmssh_windows_bridge import macos_launcher, macos_update as update
from test_launcher import LauncherArchiveTest
from test_macos_update import MacUpdateTests

ROOT = Path(__file__).resolve().parents[1]


def packaged_resources(output, legacy_ref):
    captured = {}
    write_asar = macos_launcher.write_asar

    def capture(path, files):
        captured.update(files)
        return write_asar(path, files)

    # Reuse the installation fixture, including its resource assertions. No
    # installed GMSSH app or codesign/LaunchServices process is involved.
    with patch.object(macos_launcher, 'write_asar', side_effect=capture):
        LauncherArchiveTest('test_bundles_vendor_resources_and_protocol_without_external_app_dependency').debug()
    assert 'native-desktop.cjs' in captured, 'first-install ASAR was not built'
    payloads = {'first-install': captured}
    legacy_sha = subprocess.check_output(['git', 'rev-parse', '--verify', legacy_ref + '^{commit}'], cwd=ROOT, text=True).strip()
    fixture = MacUpdateTests()
    fixture.setUp()
    try:
        # Real historical frontend/launcher bytes, inside the disposable old
        # updater fixture. The legacy metadata/runtime/signing remain mocked.
        fixture.files['package.json'] = captured['package.json']
        for name in captured:
            if name in ('native-desktop.cjs', 'launcher-config.json', 'package.json'):
                continue
            relative = 'gmssh_windows_bridge/' + (name if name.endswith('.cjs') else 'desktop_web/vendor/jsQR.js' if name == 'jsQR.js' else 'desktop_web/' + name)
            fixture.files[name] = subprocess.check_output(['git', 'show', legacy_sha + ':' + relative], cwd=ROOT)
        digest = write_asar(fixture.app / update.APP_FILES[0], fixture.files)
        fixture.info['ElectronAsarIntegrity']['Resources/app.asar']['hash'] = digest
        import plistlib
        (fixture.app / 'Contents/Info.plist').write_bytes(plistlib.dumps(fixture.info))
        fixture.original_app = {name: (fixture.app / name).read_bytes() for name in update.APP_FILES}
        for name in update.NATIVE_ENTRY_ASSETS:
            fixture.new_files[update.PACKAGE + '/desktop_web/' + name] = captured[name]
        with patch.object(update, 'run', side_effect=fixture.fake_run):
            backup = update.apply(fixture.state, fixture.new_files, fixture.dist)
            upgraded, _ = update.read_asar(fixture.app / update.APP_FILES[0])
            for name, body in update.native_entry_resources(fixture.new_files).items():
                assert upgraded[name] == captured[name] == body, name
            for name, body in fixture.files.items():
                if name not in update.native_entry_resources(fixture.new_files):
                    assert upgraded[name] == body, name
            module_check = subprocess.run(['node', 'tests/check_native_asar.js'], cwd=ROOT,
                input=json.dumps({name: body.decode('utf-8') for name, body in upgraded.items()}),
                text=True, capture_output=True, check=True)
            module_report = json.loads(module_check.stdout)
            assert module_report['parsedModules'] >= 9 and module_report['relativeRequiresResolved']
            (output / 'legacy-module-check.json').write_text(json.dumps(module_report, indent=2) + '\n')
            payloads['upgraded'] = upgraded
            update.restore(fixture.state, backup)
        restored, _ = update.read_asar(fixture.app / update.APP_FILES[0])
        assert restored == fixture.files and 'native-desktop.cjs' not in restored
        fixture.assert_restored()
        payloads['rolled-back'] = restored
    finally:
        fixture.doCleanups()
    manifest = {'legacyCommit': legacy_sha, 'syntheticOnly': True, 'payloads': {}}
    for label, files in payloads.items():
        folder = output / label
        folder.mkdir(parents=True, exist_ok=True)
        public = {name: files[name] for name in update.NATIVE_ENTRY_MODULES + update.NATIVE_ENTRY_ASSETS if name in files}
        for name, body in public.items():
            (folder / name).write_bytes(body)
        manifest['payloads'][label] = {name: hashlib.sha256(body).hexdigest() for name, body in public.items()}
    (output / 'payloads.json').write_text(json.dumps(manifest, indent=2) + '\n')
    return payloads


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--legacy-ref', default='69d09ab2dcfb0c852a7e81a56b53e72a9e5a85a2')
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    packaged_resources(args.output.resolve(), args.legacy_ref)
    print((args.output / 'legacy-module-check.json').read_text())
