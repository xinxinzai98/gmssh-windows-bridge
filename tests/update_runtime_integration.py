"""Actual app adapters -> actual Go worker -> disposable signed HTTPS packages.

No installed app, Windows service, production trust, or remote device is used.
The temporary CA is passed only to test child processes, never installed.
"""
import argparse
import base64
import ctypes
import csv
from datetime import datetime, timedelta, timezone
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import ipaddress
import json
import os
from pathlib import Path
import platform
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import zipfile

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ed25519, rsa
from cryptography.x509.oid import NameOID

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.build_update_agent import build
from tools.build_windows_connect import build as build_windows_connect
from tools.build_share_bundle import public_files


def mac_fixture_wheel(repo, version='0.4.0a41'):
    """Source-only synthetic next version, signed only by this test's RAM key."""
    files = {name: body for name, body in public_files(repo).items() if name.startswith('gmssh_windows_bridge/')}
    version_file = 'gmssh_windows_bridge/__init__.py'
    before = b'__version__ = "0.4.0a40"'
    if files[version_file].count(before) != 1:
        raise AssertionError('fixture version must be updated for a new baseline')
    files[version_file] = files[version_file].replace(before, ('__version__ = "'+version+'"').encode())
    dist = 'gmssh_windows_bridge-'+version+'.dist-info'
    files[dist+'/METADATA'] = ('Metadata-Version: 2.1\nName: gmssh-windows-bridge\nVersion: '+version+'\n').encode()
    files[dist+'/WHEEL'] = b'Wheel-Version: 1.0\nGenerator: isolated-acceptance\nRoot-Is-Purelib: true\nTag: py3-none-any\n'
    record = io.StringIO(); writer = csv.writer(record, lineterminator='\n')
    for name, body in files.items():
        writer.writerow([name, 'sha256='+base64.urlsafe_b64encode(hashlib.sha256(body).digest()).rstrip(b'=').decode(), str(len(body))])
    writer.writerow([dist+'/RECORD', '', '']); files[dist+'/RECORD'] = record.getvalue().encode()
    data = io.BytesIO()
    with zipfile.ZipFile(data, 'w', zipfile.ZIP_DEFLATED) as wheel:
        for name, body in files.items(): wheel.writestr(name, body)
    return {'gmssh_windows_bridge-'+version+'-py3-none-any.whl': data.getvalue()}


def run(go, mac_root=None, mac_app=None):
    repo = Path(__file__).resolve().parents[1]
    pwsh = os.environ.get('GMSSH_TEST_POWERSHELL') or shutil.which('powershell.exe' if os.name == 'nt' else 'pwsh')
    if bool(mac_root) != bool(mac_app) or mac_root and sys.platform != 'darwin':
        raise ValueError('explicit Mac isolated root and App are required together on macOS')
    if sys.platform == 'linux':
        # Reap this harness's orphaned children after the intentional supervisor
        # crash; container PID 1 need not be an init/reaper. This attribute only
        # applies to this disposable test process, not the host configuration.
        if ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0) != 0:
            raise OSError(ctypes.get_errno(), 'cannot supervise synthetic children')
    with tempfile.TemporaryDirectory(prefix='gmssh-runtime-integration-') as temporary:
        root = Path(temporary).resolve()
        host = 'windows' if os.name == 'nt' else 'darwin' if sys.platform == 'darwin' else 'linux'
        arch = 'arm64' if platform.machine().lower() in ('arm64', 'aarch64') else 'amd64'
        metadata = build(root/'worker', host+'-'+arch, go)
        worker = root/'worker'/metadata['filename']
        tls_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'GMSSH disposable test CA')])
        now = datetime.now(timezone.utc)
        cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
                .public_key(tls_key.public_key()).serial_number(x509.random_serial_number())
                .not_valid_before(now-timedelta(minutes=1)).not_valid_after(now+timedelta(hours=1))
                .add_extension(x509.BasicConstraints(ca=True, path_length=None), True)
                .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ipaddress.ip_address('127.0.0.1'))]), False)
                .sign(tls_key, hashes.SHA256()))
        certificate = root/'certificate.pem'
        certificate.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
        key_file = root/'test-tls-key.pem'
        key_file.write_bytes(tls_key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
        key_file.chmod(0o600)
        routes = {}
        counts = {'mac': 0, 'windows': 0, 'native': 0, 'native-ui': 0, 'mac-native': 0}
        native_core = root/'gmssh-connect.exe'
        if os.name == 'nt':
            build_windows_connect(root/'native-core-build', go)
            shutil.copyfile(root/'native-core-build/gmssh-connect.exe', native_core)
        else:
            subprocess.run([go, 'build', '-o', str(native_core), './tools/windows_connect'], cwd=repo,
                           env={**os.environ, 'GO111MODULE': 'off'}, check=True, timeout=120)

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                if self.path not in routes:
                    self.send_error(404)
                    return
                if self.path.endswith('/package'):
                    counts[self.path.split('/')[1]] += 1
                body = routes[self.path]
                self.send_response(200)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(certificate, key_file)
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            origin = f'https://127.0.0.1:{server.server_port}'
            private = ed25519.Ed25519PrivateKey.generate()
            b64 = lambda value: base64.b64encode(value).decode().rstrip('=')
            public = b64(private.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw))
            configurations, installations = {}, {}
            for variant, component, target, files in (
                ('mac', 'mac-client', 'darwin-arm64', {'Resources/app.asar': b'synthetic data only'}),
                ('windows', 'windows-ui', 'windows-amd64', {'gmssh-agent.ps1': b'synthetic UI', 'controller-panel.ps1': b'synthetic controls'}),
                ('native', 'windows-core', 'windows-amd64', {'gmssh-connect.exe': native_core.read_bytes(), 'connect-payload.json': b'{"synthetic":true}'}),
                ('native-ui', 'windows-ui', 'windows-amd64', {name: (repo/'gmssh_windows_bridge'/name).read_bytes() for name in ('gmssh-agent.ps1', 'controller-panel.ps1')}),
                ('mac-native', 'mac-client', 'darwin-'+arch, mac_fixture_wheel(repo) if mac_root else {}),
            ):
                if variant == 'native-ui' and os.name != 'nt':
                    continue
                if variant == 'mac-native' and not mac_root:
                    continue
                archive = io.BytesIO()
                with zipfile.ZipFile(archive, 'w') as package:
                    for path, body in files.items():
                        package.writestr(path, body)
                package_bytes = archive.getvalue()
                payload = json.dumps(dict(schema=1, product='gmssh-windows-bridge', release='0.4.0a41', sequence=41,
                    platform=target, component=component, fromVersions=['0.4.0a40'], protocolMin=2, protocolMax=2,
                    configSchema=1, issued=int(time.time())-1, expires=int(time.time())+1800,
                    url=origin+'/'+variant+'/package', size=len(package_bytes), sha256=hashlib.sha256(package_bytes).hexdigest(),
                    files=[dict(path=path, size=len(body), sha256=hashlib.sha256(body).hexdigest()) for path, body in files.items()]), separators=(',', ':')).encode()
                routes['/'+variant+'/manifest'] = json.dumps(dict(keyId='fixture', payload=b64(payload), signature=b64(private.sign(b'GMSSH-UPDATE-MANIFEST-v1\n'+payload)))).encode()
                routes['/'+variant+'/package'] = package_bytes
                policy = root/(variant+'-policy.json')
                policy.write_text(json.dumps(dict(keys={'fixture': public}, origins=[origin], platform=target, component=component,
                    installedVersion='0.4.0a40', installedSequence=40, protocol=2, configSchema=1)))
                config = root/(variant+'-configuration.json')
                config.write_text(json.dumps(dict(enabled=True, worker=str(worker), workerSHA256=metadata['sha256'],
                    policy=str(policy), cache=str(root/(variant+'-cache')), manifestURL=origin+'/'+variant+'/manifest')))
                configurations[variant] = config
                if variant in ('native', 'native-ui'):
                    installation = root/(variant+'-copy'); installation.mkdir()
                    installations[variant] = installation
                    for path, body in files.items():
                        (installation/path).write_bytes(body)
                        if path.endswith('.exe'): (installation/path).chmod(0o700)
                    (installation/'development-kind').write_text('gmssh-isolated-development-installation-v1\n')
                    (installation/'native-isolation-kind').write_text('gmssh-native-isolation-v1\n')
                    (installation/'installed.json').write_text(json.dumps(dict(schema=1, id='a'*64, platform=target,
                        component=component, version='0.4.0a40', sequence=40, protocol=2, configSchema=1,
                        files=json.loads(payload)['files'])))
                    if variant == 'native-ui':
                        shutil.copyfile(repo/'gmssh_windows_bridge/update-native.ps1', installation/'update-native.ps1')
                    else:
                        for case in ('crash', 'health-failure'):
                            shutil.copytree(installation, root/('native-'+case+'-copy'))
            env = {**os.environ, 'SSL_CERT_FILE': str(certificate), 'GODEBUG': ','.join(filter(None, (os.environ.get('GODEBUG', ''), 'x509sslcertoverrideplatform=1')))}
            node = r"""
const fs=require('node:fs'),assert=require('node:assert/strict');
const {UpdateRuntime,macActivity}=require(process.argv[2]);
const r=new UpdateRuntime({configuration:JSON.parse(fs.readFileSync(process.argv[1])),observe:()=>macActivity({fileActivity:new Map(),backups:new Map(),windows:new Set(),ready:true})});
(async()=>{try{for(let i=0;i<2;i++){
 r.startPreparation();assert.throws(()=>r.startPreparation(),{code:'UPDATE_BUSY'});
 const end=Date.now()+15000;while(r.child&&Date.now()<end)await new Promise(resolve=>setTimeout(resolve,20));
 assert.equal(r.snapshot().preparation.phase,'prepared');assert.equal(r.snapshot().canInstall,false);
 assert.equal(r.snapshot().sources.experiment.known,false);
}console.log('PASS: actual Mac adapter preparation, duplicate guard and cache reuse');}finally{r.close();}})().catch(()=>{process.exitCode=1;});
"""
            subprocess.run(['node', '-e', node, str(configurations['mac']), str(repo/'gmssh_windows_bridge/update-runtime.cjs')], env=env, check=True, timeout=40)
            assert counts['mac'] == 1
            if pwsh:
                script = root/'adapter-check.ps1'
                script.write_text(r"""param([string]$Repository,[string]$Configuration)
$ErrorActionPreference='Stop'
. (Join-Path $Repository 'gmssh_windows_bridge/controller-panel.ps1')
. (Join-Path $Repository 'gmssh_windows_bridge/update-runtime.ps1')
$r=New-GMSSHUpdateRuntime (Get-Content -LiteralPath $Configuration -Raw | ConvertFrom-Json)
try {
 for($i=0;$i -lt 2;$i++){
  Start-GMSSHUpdatePreparation $r
  $duplicate=$false;try{Start-GMSSHUpdatePreparation $r}catch{$duplicate=$_.Exception.Message -eq 'UPDATE_BUSY'}
  if(-not $duplicate){throw 'Duplicate preparation admitted'}
  $end=[DateTime]::UtcNow.AddSeconds(15)
  while($r.process -and [DateTime]::UtcNow -lt $end){Update-GMSSHPreparationStatus $r;Start-Sleep -Milliseconds 20}
  if($r.phase -ne 'prepared'){throw 'Preparation failed'}
  $status=Get-GMSSHUpdateRuntimeSnapshot $r (New-GMSSHControllerEditor $true) $false $null
  if($status.canInstall -or $status.automaticInstall -or $status.sources.experiment.known){throw 'Unknown state allowed installation'}
 }
 'PASS: actual Windows adapter preparation, duplicate guard and cache reuse'
}finally{Close-GMSSHUpdateRuntime $r}
""")
                subprocess.run([pwsh, '-NoProfile', '-File', str(script), '-Repository', str(repo), '-Configuration', str(configurations['windows'])], env=env, check=True, timeout=40)
                assert counts['windows'] == 1
                native_config = json.loads(configurations['native'].read_text())
                subprocess.run([str(worker), 'prepare', '--cache', native_config['cache'], '--policy', native_config['policy'],
                                '--manifest-url', native_config['manifestURL']], env=env, check=True, timeout=30, stdout=subprocess.DEVNULL)
                verified = subprocess.run([str(worker), 'verify-prepared', '--cache', native_config['cache'], '--policy', native_config['policy']],
                                          env=env, check=True, timeout=30, capture_output=True)
                assert json.loads(verified.stdout)['manifest']['component'] == 'windows-core'
                script = root/'native-check.ps1'
                script.write_text(r'''param([string]$Repository,[string]$Configuration,[string]$Root)
$ErrorActionPreference='Stop'
. (Join-Path $Repository 'gmssh_windows_bridge/update-native.ps1')
$script:nativeOperation=${function:Invoke-GMSSHNativeOperation}
function Invoke-GMSSHNativeOperation($Runtime,$Request){
 try{& $script:nativeOperation $Runtime $Request}catch{[Console]::Error.WriteLine(('Synthetic operation '+$Request.operation+': '+$_.Exception.Message+' '+$_.ScriptStackTrace));throw}
}
$script:nativeStart=${function:Start-GMSSHNativeProbe}
function Start-GMSSHNativeProbe($Runtime,[string]$Version){
 # Windows does not need POSIX executable bits. Only the Linux test harness
 # supplies that platform adaptation for the actual compiled core probe.
 if([Environment]::OSVersion.Platform -ne 'Win32NT'){
  [IO.File]::SetUnixFileMode((Join-Path $Runtime.root 'gmssh-connect.exe'),[IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
 }
 & $script:nativeStart $Runtime $Version
}
$c=Get-Content -LiteralPath $Configuration -Raw | ConvertFrom-Json
$options=@{Root=$Root;Worker=$c.worker;WorkerSHA256=$c.workerSHA256;Cache=$c.cache;Policy=$c.policy}
for($i=0;$i -lt 2;$i++){
 $result=Invoke-GMSSHNativeSwitch @options
 if($result.phase -cne 'committed'){throw 'Native switch failed'}
 if((Get-Content (Join-Path $Root 'native-state.json') -Raw | ConvertFrom-Json).closed){throw 'Healthy fence not released'}
}
for($i=0;$i -lt 2;$i++){
 $result=Invoke-GMSSHNativeSwitch @options -Recover
 if($result.phase -cne 'rolled-back'){throw 'Native recovery failed'}
}
$r=New-GMSSHNativeSupervisor $Root
$lease=Invoke-GMSSHNativeOperation $r ([pscustomobject]@{operation='acquire';component='windows-core';recovery=$false})
try{
 Invoke-GMSSHNativeOperation $r ([pscustomobject]@{operation='start';component='windows-core';version='0.4.0a40'}) | Out-Null
 Test-GMSSHNativeHealth $r '0.4.0a40'
 $stale=Get-GMSSHNativeRecord $r;$stale.pid=$PID;$stale.startTicks='1';$stale.image='unrelated'
 Save-GMSSHNativeRecord $r.recordPath $stale
 $other=New-GMSSHNativeSupervisor $Root
 $rejected=$false;try{Stop-GMSSHNativeOwnedProcess $other}catch{$rejected=$_.Exception.Message -eq 'UPDATE_PROCESS_IDENTITY_CHANGED'}
 if(-not $rejected){throw 'Unowned PID accepted'}
 $stale.pid=$r.process.Id;$stale.startTicks=$r.process.StartTime.ToUniversalTime().Ticks.ToString();$stale.image=$r.process.StartInfo.FileName
 Save-GMSSHNativeRecord $r.recordPath $stale
}finally{Stop-GMSSHNativeOwnedProcess $r}
'PASS: actual PowerShell process supervisor + core probe + signed Go worker, repeat switch/recovery, stale PID refusal (not native Windows installation)'
''')
                subprocess.run([pwsh, '-NoProfile', '-File', str(script), '-Repository', str(repo), '-Configuration', str(configurations['native']),
                                '-Root', str(installations['native'])], env=env, check=True, timeout=90)
                fault_script = root/'native-fault-check.ps1'
                fault_script.write_text(r'''param([string]$Repository,[string]$Configuration,[string]$Root,[string]$Fault)
$ErrorActionPreference='Stop'
. (Join-Path $Repository 'gmssh_windows_bridge/update-native.ps1')
$script:nativeOperation=${function:Invoke-GMSSHNativeOperation}
function Invoke-GMSSHNativeOperation($Runtime,$Request){
 try{& $script:nativeOperation $Runtime $Request}catch{[Console]::Error.WriteLine(('Synthetic fault '+$Request.operation+': '+$_.Exception.Message+' '+$_.ScriptStackTrace));throw}
}
$script:startNative=${function:Start-GMSSHNativeProbe}
$script:healthNative=${function:Test-GMSSHNativeHealth}
function Start-GMSSHNativeProbe($Runtime,[string]$Version){
 if([Environment]::OSVersion.Platform -ne 'Win32NT'){
  [IO.File]::SetUnixFileMode((Join-Path $Runtime.root 'gmssh-connect.exe'),[IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
 }
 & $script:startNative $Runtime $Version
 if($Fault -ceq 'crash' -and $Version -ceq '0.4.0a41'){[Environment]::Exit(37)}
}
function Test-GMSSHNativeHealth($Runtime,[string]$Version){
 if($Fault -ceq 'health-failure' -and $Version -ceq '0.4.0a41'){throw 'UPDATE_SYNTHETIC_HEALTH_FAILURE'}
 & $script:healthNative $Runtime $Version
}
$c=Get-Content -LiteralPath $Configuration -Raw | ConvertFrom-Json
$options=@{Root=$Root;Worker=$c.worker;WorkerSHA256=$c.workerSHA256;Cache=$c.cache;Policy=$c.policy}
if($Fault -ceq 'recover'){$result=Invoke-GMSSHNativeSwitch @options -Recover;if($result.phase -cne 'rolled-back'){throw 'Crash recovery failed'}}
else{
 $failed=$false;try{$null=Invoke-GMSSHNativeSwitch @options}catch{$failed=$true}
 if(-not $failed){throw 'Injected failure did not fail'}
}
$installed=Read-GMSSHNativeRecord (Join-Path $Root 'installed.json')
$fence=Read-GMSSHNativeRecord (Join-Path $Root 'native-state.json')
if($installed.version -cne '0.4.0a40' -or $fence.closed){throw 'Failure did not restore baseline and release verified fence'}
''')
                fault_args = [pwsh, '-NoProfile', '-File', str(fault_script), '-Repository', str(repo), '-Configuration', str(configurations['native'])]
                crashed = subprocess.run([*fault_args, '-Root', str(root/'native-crash-copy'), '-Fault', 'crash'], env=env, timeout=60)
                assert crashed.returncode == 37
                # The orphaned worker gets EOF; the probe exits when its owner
                # closes stdin. Wait for the worker's own transient OS lock.
                if sys.platform == 'linux':
                    deadline = time.monotonic()+10
                    while True:
                        try:
                            pid, _ = os.waitpid(-1, os.WNOHANG)
                        except ChildProcessError:
                            break
                        if not pid:
                            if time.monotonic() >= deadline:
                                raise AssertionError('orphaned synthetic process did not exit')
                            time.sleep(.05)
                else:
                    time.sleep(.5)
                subprocess.run([*fault_args, '-Root', str(root/'native-crash-copy'), '-Fault', 'recover'], env=env, check=True, timeout=60)
                subprocess.run([*fault_args, '-Root', str(root/'native-health-failure-copy'), '-Fault', 'health-failure'], env=env, check=True, timeout=60)
                print('PASS: actual supervisor process exit and failed new-version health restore the isolated baseline')
                if os.name == 'nt':
                    ui_config = json.loads(configurations['native-ui'].read_text())
                    subprocess.run([str(worker), 'prepare', '--cache', ui_config['cache'], '--policy', ui_config['policy'],
                                    '--manifest-url', ui_config['manifestURL']], env=env, check=True, timeout=30, stdout=subprocess.DEVNULL)
                    ui_script = root/'native-ui-check.ps1'
                    ui_script.write_text(r'''param([string]$Repository,[string]$Configuration,[string]$Root,[string]$CoreRoot)
$ErrorActionPreference='Stop'
. (Join-Path $Repository 'gmssh_windows_bridge/update-native.ps1')
$core=New-GMSSHNativeSupervisor $CoreRoot
$lease=Invoke-GMSSHNativeOperation $core ([pscustomobject]@{operation='acquire';component='windows-core';recovery=$true})
Stop-GMSSHNativeOwnedProcess $core
Start-GMSSHNativeProbe $core '0.4.0a40'
try{
 Test-GMSSHNativeHealth $core '0.4.0a40';$corePid=$core.process.Id
 $c=Get-Content -LiteralPath $Configuration -Raw | ConvertFrom-Json
 $options=@{Root=$Root;Worker=$c.worker;WorkerSHA256=$c.workerSHA256;Cache=$c.cache;Policy=$c.policy}
 $result=Invoke-GMSSHNativeSwitch @options
 if($result.phase -cne 'committed' -or $core.process.HasExited -or $core.process.Id -ne $corePid){throw 'UI-only switch interrupted core probe'}
 $result=Invoke-GMSSHNativeSwitch @options -Recover
 if($result.phase -cne 'rolled-back' -or $core.process.HasExited -or $core.process.Id -ne $corePid){throw 'UI-only recovery interrupted core probe'}
 'PASS: Windows Forms probe and UI-only switch/recovery preserve the isolated core PID'
}finally{Stop-GMSSHNativeOwnedProcess $core}
''')
                    subprocess.run([pwsh, '-NoProfile', '-File', str(ui_script), '-Repository', str(repo), '-Configuration', str(configurations['native-ui']),
                                    '-Root', str(installations['native-ui']), '-CoreRoot', str(installations['native'])], env=env, check=True, timeout=90)
                else:
                    print('SKIP: Windows Forms/UI-only native probe requires Windows')
            else:
                print('SKIP: PowerShell adapter requires PowerShell; Node adapter passed')
            if mac_root:
                from gmssh_windows_bridge import macos_native_update as native
                c = json.loads(configurations['mac-native'].read_text())
                subprocess.run([str(worker), 'prepare', '--cache', c['cache'], '--policy', c['policy'], '--manifest-url', c['manifestURL']],
                               env=env, check=True, timeout=60, stdout=subprocess.DEVNULL)
                candidate, wheel = native.verify_candidate(worker, metadata['sha256'], Path(c['cache']), Path(c['policy']))
                supervisor = native.NativeMacSupervisor(mac_root, mac_app)
                assert supervisor.apply(candidate, wheel)['phase'] == 'committed'
                assert supervisor.apply(candidate, wheel)['phase'] == 'committed'
                assert supervisor.recover()['phase'] == 'rolled-back'
                assert supervisor.recover()['phase'] == 'rolled-back'
                print('PASS: native isolated Mac codesign/Electron probe, next-version transaction and repeat rollback; no device session')
            print(json.dumps({'updateRuntimeIntegration': 'passed', 'windowsAdapterExecuted': bool(pwsh), 'nativeApplicationInstallation': False}))
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--go', default='go')
    parser.add_argument('--mac-isolated-root', type=Path)
    parser.add_argument('--mac-isolated-app', type=Path)
    args = parser.parse_args()
    run(args.go, args.mac_isolated_root, args.mac_isolated_app)
