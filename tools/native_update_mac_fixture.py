"""Prepare a NEW isolated Mac acceptance copy; never install to the source app.

Requires explicit local acceptance invocation, an already provisioned isolated
Python runtime at ROOT/runtime, and a valid, signed source enhancement App.
No runtime/dependency installation, production signing key or network access.
"""
import argparse
import json
from pathlib import Path
import plistlib
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from gmssh_windows_bridge import __version__
from gmssh_windows_bridge import macos_update as update
from gmssh_windows_bridge import macos_native_update as native
from gmssh_windows_bridge.macos_launcher import write_asar


def prepare(root, source, python):
    if sys.platform != 'darwin':
        raise ValueError('UPDATE_NATIVE_MAC_REQUIRED')
    root, source, python = root.resolve(strict=True), source.resolve(strict=True), python.absolute()
    if source.is_relative_to(root) or source.suffix != '.app' or python.parent != root/'runtime/bin':
        raise ValueError('UPDATE_ISOLATION_REQUIRED')
    if set(p.name for p in root.iterdir()) != {'runtime'}:
        raise ValueError('UPDATE_EMPTY_ACCEPTANCE_ROOT_REQUIRED')
    prefix, site = update.runtime_layout(str(python))
    if prefix != root/'runtime':
        raise ValueError('UPDATE_ISOLATION_REQUIRED')
    update.run([python, '-I', '-c', 'import gmssh_windows_bridge as b;import gmssh_windows_bridge.desktop,websockets,paramiko;assert b.__version__=='+repr(__version__)])
    update.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', source])
    info = plistlib.loads((source/'Contents/Info.plist').read_bytes())
    if info.get('CFBundleIdentifier') not in update.SUPPORTED_APP_IDS or info.get('GMSSHBridgeVersion') != __version__:
        raise ValueError('UPDATE_INCOMPATIBLE')
    expected_uuid = update.executable_uuid(source/'Contents/MacOS/GMSSH')
    destination = root/'GMSSH Native Acceptance.app'
    # Never overwrite, rename or sign the original, including its helpers.
    if destination.exists():
        raise ValueError('UPDATE_ISOLATION_REQUIRED')
    subprocess.run(['/bin/cp', '-cR', str(source), str(destination)], check=True)
    (root/'profile').mkdir(mode=0o700)
    (root/'native-isolation-kind').write_text(native.ISOLATION_MARKER)
    files, _ = update.read_asar(destination/update.APP_FILES[0])
    package = Path(update.__file__).parent
    for name, wheel_path in native.WRAPPER_SOURCES.items():
        files[name] = (package.parent/wheel_path).read_bytes()
    files['launcher-config.json'] = json.dumps(dict(vendorAsar='vendor.asar', python=str(python),
        profile=str(root/'profile'), pairingOnly=True, target=None, monitor=None, keychain=False,
        port=22256, label='Isolated update acceptance')).encode()
    digest = write_asar(destination/update.APP_FILES[0], files)
    info['GMSSHUpdateProtocol'] = 1
    info['ElectronAsarIntegrity']['Resources/app.asar']['hash'] = digest
    update.replace_bytes(destination/'Contents/Info.plist', plistlib.dumps(info), 0o644)
    update.run(['/usr/bin/codesign', '--force', '--sign', '-', '--entitlements',
                destination/'Contents/Resources/launcher-entitlements.plist', destination])
    update.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', destination])
    if update.executable_uuid(destination/'Contents/MacOS/GMSSH') != expected_uuid:
        raise ValueError('UPDATE_UUID_CHANGED')
    native.NativeMacSupervisor(root, destination).inspect((__version__,))
    return dict(app=str(destination), automaticInstall=False, applicationRunning=False,
                sourceAppModified=False, next='prepare an ephemeral signed source-wheel candidate')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--isolated-root', type=Path, required=True)
    parser.add_argument('--source-app', type=Path, required=True)
    parser.add_argument('--isolated-python', type=Path, required=True)
    args = parser.parse_args()
    print(json.dumps(prepare(args.isolated_root, args.source_app, args.isolated_python)))
