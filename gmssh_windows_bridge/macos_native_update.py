"""Default-off native Mac supervisor for explicitly isolated development copies.

Only signed source wheels enter this path. No vendor bundle, Python environment,
trust key, launch agent or device configuration is installed by this module.
"""
from __future__ import annotations
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
import platform
from pathlib import Path
import plistlib
import re
import secrets
import subprocess
import sys
import tempfile
import time

from . import macos_update as update

ISOLATION_MARKER = 'gmssh-native-isolation-v1\n'
MODULES = ('launcher.cjs', 'file-tasks.cjs', 'linux-files.cjs', 'workspace.cjs',
           'ai-manager.cjs', 'update-runtime.cjs', 'maintenance-fence.cjs',
           'pairing.cjs', 'device-backup.cjs', 'readonly-tools.cjs')
ASSETS = ('gmssh-entry.js', 'gmssh-home.js', 'gmssh-pairing.js', 'gmssh-backup.js',
          'gmssh-tools.js', 'gmssh-files.js', 'gmssh-workspace.js', 'gmssh-ai.js',
          'gmssh-qr.js', 'gmssh-theme.css')
WRAPPER_SOURCES = {**{name: update.PACKAGE+'/'+name for name in MODULES},
                   **{name: update.PACKAGE+'/desktop_web/'+name for name in ASSETS},
                   'jsQR.js': update.PACKAGE+'/desktop_web/vendor/jsQR.js'}

def read_record(file):
    update.regular(file)
    if file.stat().st_size > 32768:
        raise ValueError('UPDATE_RECORD_INVALID')
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError('UPDATE_RECORD_INVALID')
            result[key] = value
        return result
    return json.loads(file.read_bytes(), object_pairs_hook=unique)

def save_record(file, value):
    update.replace_bytes(file, json.dumps(value, ensure_ascii=False).encode(), 0o600)
    descriptor = os.open(file.parent, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)

def verify_candidate(worker, worker_sha256, cache, policy):
    update.regular(worker)
    if not re.fullmatch('[a-f0-9]{64}', worker_sha256) or hashlib.sha256(worker.read_bytes()).hexdigest() != worker_sha256:
        raise ValueError('UPDATE_WORKER_UNTRUSTED')
    result = subprocess.run([str(worker), 'verify-prepared', '--cache', str(cache), '--policy', str(policy)],
                            capture_output=True, check=True, timeout=30)
    if len(result.stdout) > 1024*1024:
        raise ValueError('UPDATE_METADATA_INVALID')
    value = json.loads(result.stdout)
    manifest = value['manifest']
    expected_platform = {'arm64': 'darwin-arm64', 'x86_64': 'darwin-amd64'}.get(platform.machine())
    if (value.get('canInstall') is not False or not re.fullmatch('[a-f0-9]{64}', value['digest'])
            or manifest['component'] != 'mac-client' or manifest['platform'] != expected_platform):
        raise ValueError('UPDATE_INCOMPATIBLE')
    version = update.check_version(manifest['release'])
    filename = f'{update.PACKAGE}-{version}-py3-none-any.whl'
    if len(manifest['files']) != 1 or manifest['files'][0]['path'] != filename:
        raise ValueError('UPDATE_MAC_PACKAGE_INVALID')
    return value, cache/'packages'/value['digest']/'files'/filename

@contextmanager
def supervisor_lock(root):
    import fcntl
    descriptor = os.open(root/'.native-supervisor.lock', os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW, 0o600)
    try:
        if os.fstat(descriptor).st_nlink != 1:
            raise ValueError('UPDATE_LOCK_INVALID')
        fcntl.flock(descriptor, fcntl.LOCK_EX|fcntl.LOCK_NB)
        yield
    finally:
        os.close(descriptor)

class NativeMacSupervisor:
    def __init__(self, root, app):
        self.root = Path(root).resolve(strict=True)
        marker = self.root/'native-isolation-kind'
        update.regular(marker)
        if marker.read_text() != ISOLATION_MARKER or self.root.stat().st_uid != os.getuid():
            raise ValueError('UPDATE_ISOLATION_REQUIRED')
        self.app = Path(app).resolve(strict=True)
        if self.app.parent != self.root or self.app.suffix != '.app':
            raise ValueError('UPDATE_ISOLATION_REQUIRED')
        self.profile = self.root/'profile'
        self.fence = self.profile/'maintenance-fence.json'
        self.journal = self.root/'native-transaction.json'
        self.executable = self.app/'Contents/MacOS/GMSSH'
        self.child = None

    def inspect(self, versions, recovery=None):
        state = update.inspect(self.app, recovery=recovery, supported_versions=versions)
        config = json.loads(state['files']['launcher-config.json'])
        if (state['prefix'] != self.root/'runtime' or Path(state['python']).parent != self.root/'runtime/bin'
                or config.get('profile') != str(self.profile) or config.get('pairingOnly') is not True
                or config.get('target') or config.get('monitor')):
            raise ValueError('UPDATE_ISOLATION_REQUIRED')
        if (state['info'].get('GMSSHUpdateProtocol') != 1
                or b'GMSSH_MAINTENANCE_FENCE_V1' not in state['files'].get('maintenance-fence.cjs', b'')
                or b"require('./maintenance-fence.cjs')" not in state['files'].get('launcher.cjs', b'')):
            raise ValueError('UPDATE_FENCED_BOOTSTRAP_REQUIRED')
        update.tree_is_regular(self.profile)
        # A development copy cannot reuse browser/device state from the real app.
        generated = {'Cache', 'Code Cache', 'GPUCache', 'DawnGraphiteCache', 'DawnWebGPUCache', 'Crashpad', 'logs',
                     'Preferences', 'Local State', 'Dictionaries', 'Network', 'Session Storage', 'Local Storage',
                     'IndexedDB', 'WebStorage', 'blob_storage', 'Cookies', 'Cookies-journal', 'SharedStorage',
                     'SharedStorage-wal', 'TransportSecurity', 'Trust Tokens', 'Trust Tokens-journal'} if self.journal.exists() else set()
        if any(p.name not in generated and p.name != 'maintenance-fence.json' and not re.fullmatch(r'maintenance-health-[a-f0-9]{32}\.json', p.name)
               for p in self.profile.iterdir()):
            raise ValueError('UPDATE_PROFILE_NOT_ISOLATED')
        return state

    def stop(self, timeout=15):
        # Normal app exit is requested by its owning main process. Never signal
        # an arbitrary PID or terminate another copy with the same bundle ID.
        deadline = time.monotonic()+timeout
        while True:
            try:
                update.ensure_stopped(self.app)
                return
            except ValueError:
                if time.monotonic() >= deadline:
                    raise ValueError('UPDATE_APP_STILL_RUNNING')
                time.sleep(.05)

    def set_fence(self, record, phase, version):
        save_record(self.fence, dict(schema=1, token=record['token'], app=str(self.executable), version=version, phase=phase))

    def probe(self, record, version):
        update.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', self.app])
        current = plistlib.loads((self.app/'Contents/Info.plist').read_bytes())
        if current.get('GMSSHBridgeVersion') != version or current.get('CFBundleIdentifier') != record['appId']:
            raise ValueError('UPDATE_HEALTH_IDENTITY_FAILED')
        if update.executable_uuid(self.executable).hex() != record['uuid']:
            raise ValueError('UPDATE_HEALTH_UUID_FAILED')
        self.set_fence(record, 'healthy', version)
        receipt = self.profile/('maintenance-health-'+record['token']+'.json')
        if receipt.exists():
            update.regular(receipt)
            receipt.unlink()  # Only our bounded, nonce-addressed previous probe.
        self.child = subprocess.Popen([str(self.executable), '--gmssh-maintenance-probe='+record['token']],
                                      stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            if self.child.wait(timeout=30) != 0:
                raise ValueError('UPDATE_NATIVE_PROBE_FAILED')
            health = read_record(receipt)
            if health != dict(schema=1, token=record['token'], pid=self.child.pid, app=str(self.executable), probeOnly=True):
                raise ValueError('UPDATE_NATIVE_PROBE_FAILED')
        except BaseException:
            if self.child.poll() is None:
                self.child.terminate()
                self.child.wait(timeout=10)
            raise
        finally:
            self.child = None
        self.stop()

    def release(self, record):
        current = read_record(self.fence)
        if current['token'] != record['token'] or current['phase'] != 'healthy':
            raise ValueError('UPDATE_FENCE_HELD')
        self.fence.unlink()
        descriptor = os.open(self.profile, os.O_RDONLY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)

    def recover(self):
        with supervisor_lock(self.root):
            return self._recover(read_record(self.journal))

    def _recover(self, record):
        base, target = update.check_version(record['base']), update.check_version(record['target'])
        if (record['schema'] != 1 or record['app'] != str(self.app) or not re.fullmatch('[a-f0-9]{32}', record['token'])
                or record['appId'] not in update.SUPPORTED_APP_IDS):
            raise ValueError('UPDATE_RECORD_INVALID')
        backup = self.root/'runtime/.gmssh-updates'/target
        self.stop()
        if record['phase'] in ('rolled-back', 'aborted') and not self.fence.exists():
            state = self.inspect((base,))
            self.check_identity(state, record)
            return {'phase': record['phase'], 'version': base, 'applicationRunning': False}
        if not (backup/'manifest.json').exists():
            # The transaction cannot move files before the durable backup record.
            # Verify every original byte before releasing a pre-switch failure.
            state = self.inspect((base,))
            self.check_identity(state, record)
            if self.baseline(state) != record['baseline']:
                raise ValueError('UPDATE_RECOVERY_REQUIRED')
            self.probe(record, base)
            record['phase'] = 'aborted'; save_record(self.journal, record)
            self.release(record)
            return {'phase': 'aborted', 'version': base, 'applicationRunning': False}
        state = self.inspect((base, target), recovery=backup)
        self.check_identity(state, record)
        self.set_fence(record, 'recovering', base)
        record['phase'] = 'recovering'; save_record(self.journal, record)
        with update.update_lock(state['prefix']):
            update.restore(state, backup, base_version=base, target_version=target)
        self.probe(record, base)
        record['phase'] = 'rolled-back'; save_record(self.journal, record)
        self.release(record)
        return {'phase': 'rolled-back', 'version': base, 'applicationRunning': False}

    def check_identity(self, state, record):
        if (hashlib.sha256(state['files']['launcher-config.json']).hexdigest() != record['configSHA256']
                or state['info']['CFBundleIdentifier'] != record['appId']):
            raise ValueError('UPDATE_CONFIG_CHANGED')

    def baseline(self, state):
        version = state['info']['GMSSHBridgeVersion']
        return dict(app={name: hashlib.sha256((self.app/name).read_bytes()).hexdigest() for name in update.APP_FILES},
                    runtime={name: update.runtime_fingerprint(state['site']/name)
                             for name in (update.PACKAGE, f'{update.PACKAGE}-{version}.dist-info')})

    def check_fresh(self, manifest):
        if not manifest['issued'] <= time.time() < manifest['expires']:
            raise ValueError('UPDATE_EXPIRED')

    def apply(self, candidate, wheel, checkpoint=None):
        manifest = candidate['manifest']; target = update.check_version(manifest['release'])
        with supervisor_lock(self.root):
            if self.journal.exists():
                previous = read_record(self.journal)
                if previous['phase'] == 'committed' and previous['digest'] == candidate['digest']:
                    self.inspect((target,))
                    if self.fence.exists():
                        self.probe(previous, target); self.release(previous)
                    return {'phase': 'committed', 'version': target, 'applicationRunning': False}
                if previous['phase'] not in ('committed', 'rolled-back', 'aborted') or self.fence.exists():
                    raise ValueError('UPDATE_RECOVERY_REQUIRED')
                # Preserve the previous journal before allowing a subsequent version.
                history = self.root/'.native-update-history'; history.mkdir(mode=0o700, exist_ok=True)
                update.tree_is_regular(history)
                save_record(history/(previous['token']+'.json'), previous)
            self.check_fresh(manifest)
            state = self.inspect(tuple(manifest['fromVersions']))
            base = update.check_version(state['info']['GMSSHBridgeVersion'])
            if base == target:
                raise ValueError('UPDATE_ALREADY_CURRENT')
            if self.fence.exists():
                raise ValueError('UPDATE_RECOVERY_REQUIRED')
            spec = manifest['files'][0]
            update.regular(wheel)
            if wheel.stat().st_size != spec['size'] or hashlib.sha256(wheel.read_bytes()).hexdigest() != spec['sha256']:
                raise ValueError('UPDATE_PACKAGE_CHANGED')
            # Copy once and recheck the bytes actually parsed; the cache may be
            # updated independently after verification by the Go worker.
            with tempfile.TemporaryDirectory(prefix='.native-wheel-', dir=self.root) as directory:
                body = wheel.read_bytes()
                if len(body) != spec['size'] or hashlib.sha256(body).hexdigest() != spec['sha256']:
                    raise ValueError('UPDATE_PACKAGE_CHANGED')
                source = Path(directory)/wheel.name; source.write_bytes(body)
                files, dist = update.read_wheel(source, target_version=target)
                wrappers = {name: files[source] for name, source in WRAPPER_SOURCES.items()}
                record = dict(schema=1, token=secrets.token_hex(16), app=str(self.app), appId=state['info']['CFBundleIdentifier'],
                              uuid=update.executable_uuid(self.executable).hex(), configSHA256=hashlib.sha256(state['files']['launcher-config.json']).hexdigest(),
                              base=base, target=target, digest=candidate['digest'], phase='fenced', baseline=self.baseline(state))
                save_record(self.journal, record)
                self.set_fence(record, 'closed', base)
                def mark(phase, backup):
                    record['phase'] = phase; save_record(self.journal, record)
                    if phase == 'prepared':
                        self.check_fresh(manifest)
                    if checkpoint:
                        checkpoint(phase)
                try:
                    self.stop()
                    update.apply(state, files, dist, base_version=base, target_version=target, wrapper_updates=wrappers, checkpoint=mark)
                    self.probe(record, target)
                    record['phase'] = 'committed'; save_record(self.journal, record)
                    self.release(record)
                    return {'phase': 'committed', 'version': target, 'applicationRunning': False}
                except BaseException:
                    self._recover(record)
                    raise

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--isolated-root', required=True, type=Path)
    parser.add_argument('--app', required=True, type=Path)
    parser.add_argument('--worker', type=Path)
    parser.add_argument('--worker-sha256')
    parser.add_argument('--cache', type=Path)
    parser.add_argument('--policy', type=Path)
    parser.add_argument('--apply-isolated', action='store_true')
    parser.add_argument('--recover-isolated', action='store_true')
    args = parser.parse_args()
    if sys.platform != 'darwin':
        parser.exit(1, 'UPDATE_NATIVE_MAC_REQUIRED\n')
    try:
        runtime = NativeMacSupervisor(args.isolated_root, args.app)
        if args.recover_isolated:
            if args.apply_isolated:
                raise ValueError('UPDATE_INVALID_ARGUMENT')
            result = runtime.recover()
        else:
            if not all((args.worker, args.worker_sha256, args.cache, args.policy)):
                raise ValueError('UPDATE_NOT_CONFIGURED')
            candidate, wheel = verify_candidate(args.worker, args.worker_sha256, args.cache, args.policy)
            if args.apply_isolated:
                result = runtime.apply(candidate, wheel)
            else:
                runtime.inspect(tuple(candidate['manifest']['fromVersions']))
                result = {'phase': 'checked', 'canInstall': False, 'automaticInstall': False}
        print(json.dumps(result))
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        code = str(error) if re.fullmatch('UPDATE_[A-Z_]+', str(error)) else 'UPDATE_NATIVE_FAILED_RETAIN_RECOVERY_STATE'
        parser.exit(1, code+'\n')

if __name__ == '__main__':
    main()
