"""Render synthetic first-install, upgraded and rolled-back ASAR resources.

LaunchServices, signing, Python runtime and all devices are mocked. Only the
real public entry scripts extracted from the synthetic ASARs reach Chromium.
Requires the legacy commit locally; never fetches or installs dependencies.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
from unittest.mock import patch

from playwright.sync_api import sync_playwright, expect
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
        for name in update.NATIVE_ENTRY_MODULES + update.NATIVE_ENTRY_ASSETS:
            if name == 'native-desktop.cjs':
                continue
            relative = 'gmssh_windows_bridge/' + (name if name.endswith('.cjs') else 'desktop_web/' + name)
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


def run(output, chromium, legacy_ref):
    output.mkdir(parents=True, exist_ok=True)
    payloads = packaged_resources(output, legacy_ref)
    results = {}
    with sync_playwright() as p:
        browser = p.chromium.launch(executable_path=chromium, args=['--no-sandbox'])
        try:
            for label in payloads:
                server = subprocess.Popen(['node', 'tests/native_desktop_fixture.js'], cwd=ROOT,
                    env={**os.environ, 'GMSSH_NATIVE_TEST_ASSETS': str(output / label)}, stdout=subprocess.PIPE, text=True)
                context = None
                try:
                    address = json.loads(server.stdout.readline())['url']
                    context = browser.new_context(viewport={'width': 1440, 'height': 900}, locale='zh-CN')
                    context.route('**/*', lambda route: route.continue_() if route.request.url.startswith(address) else route.abort())
                    page = context.new_page()
                    errors = []
                    page.on('pageerror', lambda error: errors.append(str(error)))
                    page.goto(address, wait_until='networkidle')
                    if label == 'rolled-back':
                        page.locator('[data-windows-machine] iframe').wait_for()
                        assert page.locator('.gm-native-desktop-dialog').count() == 0
                        assert page.request.get(address + 'state').json()['attempts'] == 0
                        page.screenshot(path=str(output / 'rolled-back.png'))
                        results[label] = {'passed': 3, 'checks': ['historical embedded viewer restored', 'native UI/module absent', 'no native handoff']}
                    else:
                        page.get_by_role('button', name='运行原生入口验收').click()
                        page.wait_for_function('window.fixtureResult', timeout=30000)
                        result = page.evaluate('window.fixtureResult')
                        if result.get('error'):
                            page.screenshot(path=str(output / (label + '-failure.png')))
                            (output / (label + '-failure.json')).write_text(json.dumps({
                                'result': result, 'state': page.request.get(address + 'state').json()}, ensure_ascii=False, indent=2))
                            raise AssertionError(result)
                        dialog = page.get_by_role('dialog', name='RustDesk 连接设置')
                        expect(dialog).to_be_visible()
                        for width, height in [(1440, 900), (420, 700), (360, 400)]:
                            page.set_viewport_size({'width': width, 'height': height})
                            save = dialog.get_by_role('button', name='保存并打开', exact=True)
                            save.scroll_into_view_if_needed()
                            box, button = dialog.bounding_box(), save.bounding_box()
                            assert 0 <= box['x'] and box['x'] + box['width'] <= width
                            assert 0 <= button['y'] and button['y'] + button['height'] <= height
                            assert page.evaluate('document.documentElement.scrollWidth<=innerWidth')
                            page.screenshot(path=str(output / f'{label}-{width}x{height}.png'))
                        result['layoutViewports'] = [[1440, 900], [420, 700], [360, 400]]
                        results[label] = result
                    assert not errors, errors
                finally:
                    if context:
                        context.close()
                    server.terminate()
                    server.wait(timeout=10)
        finally:
            browser.close()
    (output / 'results.json').write_text(json.dumps(results, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps(results, ensure_ascii=False))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--chromium', default=shutil.which('chromium'))
    parser.add_argument('--legacy-ref', default='69d09ab2dcfb0c852a7e81a56b53e72a9e5a85a2')
    args = parser.parse_args()
    if not args.chromium:
        parser.error('Chromium is required; dependencies are never installed automatically')
    run(args.output.resolve(), args.chromium, args.legacy_ref)
