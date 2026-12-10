param([switch]$ChecksLoaded, [string]$SetupSource)
$ErrorActionPreference = 'Stop'
if (-not $ChecksLoaded) { . (Join-Path $PSScriptRoot '..\gmssh_windows_bridge\setup-checks.ps1') }
if (-not $SetupSource) { $SetupSource = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\gmssh_windows_bridge\setup-windows.ps1'), [Text.Encoding]::UTF8) }
function Assert($Value, [string]$Message) { if (-not $Value) { throw $Message } }
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('gmssh-checks-' + [Guid]::NewGuid().ToString('N'))
$script:program = Join-Path $fixture 'program'
$data = Join-Path $fixture 'data'
$ssh = Join-Path $fixture 'ssh'
$package = Join-Path $fixture 'package'
$script:sid = 'S-1-5-21-1-2-3-1001'
$script:traySid=$script:sid
$script:accountPresent = $true
$script:ports = @(22,21118)
$script:rulePresent = $true
$script:taskValid = $true
$script:taskUserValid = $true
$script:desktopPresent = $true
$script:mutations = 0
$script:firewallProfiles=[ordered]@{Domain=$true;Private=$true;Public=$true}
function Get-LocalUser { param($Name,$ErrorAction); if ($script:accountPresent) { [pscustomobject]@{Enabled=$true;SID=[pscustomobject]@{Value=$script:sid}} } }
function Get-LocalGroup { param($SID); [pscustomobject]@{Name='Administrators'} }
function Get-LocalGroupMember { param($Group); [pscustomobject]@{SID=[pscustomobject]@{Value=$script:sid}} }
function Get-Service { param($Name,$ErrorAction); if ($Name -eq 'sshd' -or $script:desktopPresent) { [pscustomobject]@{Status='Running';StartType='Automatic'} } }
function Get-CimInstance { param($ClassName); [pscustomobject]@{Architecture=9} }
function Get-NetTCPConnection { param($State,$LocalPort,$ErrorAction); foreach ($port in $script:ports) { [pscustomobject]@{LocalPort=$port} } }
function Get-NetIPAddress { param($AddressFamily); [pscustomobject]@{AddressState='Preferred';IPAddress='10.10.10.2'} }
function Get-NetFirewallRule { param($Name,$ErrorAction); if ($script:rulePresent) { [pscustomobject]@{Enabled='True';Direction='Inbound';Action='Allow'} } }
function Get-NetFirewallAddressFilter { param([Parameter(ValueFromPipeline=$true)]$Rule); [pscustomobject]@{RemoteAddress='LocalSubnet'} }
function Get-NetFirewallPortFilter { param([Parameter(ValueFromPipeline=$true)]$Rule); [pscustomobject]@{LocalPort=22;Protocol='TCP'} }
function Get-NetFirewallProfile { param($PolicyStore,$ErrorAction);foreach($name in $script:firewallProfiles.Keys){[pscustomobject]@{Name=$name;Enabled=$script:firewallProfiles[$name]}} }
function Set-NetFirewallProfile { $script:mutations++;throw 'Firewall profile mutation forbidden' }
function Get-AuthenticodeSignature { param($FilePath); [pscustomobject]@{Status='Valid'} }
function Get-ScheduledTask { param($TaskName,$TaskPath,$ErrorAction)
    [pscustomobject]@{State='Running';Principal=[pscustomobject]@{UserId=$(if($script:taskUserValid){$script:traySid}else{'S-1-5-21-1-2-3-9999'});LogonType='Interactive'};Triggers=@([pscustomobject]@{CimClass=[pscustomobject]@{CimClassName='MSFT_TaskLogonTrigger'};UserId=$script:traySid;Enabled=$true});Actions=@([pscustomobject]@{Execute=(Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe');
        Arguments=if ($script:taskValid) { '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + (Join-Path $script:program 'gmssh-agent.ps1') + '"' } else { 'wrong-script' }})}
}
function Get-GMSSHExistingServices { param($WindowsUser,$SSHRoot,[switch]$ServiceOnly,$ControllerAddress,[switch]$ManagedAccount);$script:managedPolicySeen=[bool]$ManagedAccount;$script:policyAddressSeen=$ControllerAddress;$script:existingProfile }
function New-LocalUser { $script:mutations++; throw 'Mutation forbidden' }
function Set-Service { $script:mutations++; throw 'Mutation forbidden' }
function Start-Process { $script:mutations++; throw 'Mutation forbidden' }
try {
    foreach ($directory in @($script:program,$data,$ssh,(Join-Path $package 'installers'))) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
    $keys=Join-Path $fixture 'retained-keys';New-Item -ItemType Directory $keys|Out-Null
    'fixture-private'|Set-Content (Join-Path $keys 'ssh_host_ed25519_key')
    Assert (-not (Test-GMSSHHostKeyDirectory $keys)) 'Incomplete host-key pair was accepted'
    'fixture-public'|Set-Content (Join-Path $keys 'ssh_host_ed25519_key.pub')
    Assert (Test-GMSSHHostKeyDirectory $keys) 'Complete OS host-key pair was rejected'
    'foreign'|Set-Content (Join-Path $keys 'foreign.conf')
    Assert (-not (Test-GMSSHHostKeyDirectory $keys)) 'Foreign SSH state was accepted'
    $public = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA fixture'
    $hash = [Security.Cryptography.SHA256]::Create()
    try { $fingerprint = 'SHA256:' + [Convert]::ToBase64String($hash.ComputeHash([Convert]::FromBase64String($public.Split(' ')[1]))).TrimEnd('=') } finally { $hash.Dispose() }
    $connection = @{computer=[Environment]::MachineName;username='gmssh';controller='LocalSubnet';addresses=@('10.10.10.1');sshStatus='old';sshStartup='old';sshHostPublicKey=$public;sshHostFingerprint=$fingerprint}
    $connection | ConvertTo-Json | Set-Content (Join-Path $data 'connection.json') -Encoding UTF8
    @{computer=[Environment]::MachineName;username='gmssh';managedAccountSid=$script:sid;accountRole='Administrator';trayUserSid=$script:sid;version='fixture-version'} | ConvertTo-Json | Set-Content (Join-Path $data 'agent.json') -Encoding UTF8
    'fixture' | Set-Content (Join-Path $script:program 'gmssh-agent.ps1')
    $public | Set-Content (Join-Path $ssh 'ssh_host_ed25519_key.pub')
    'Subsystem sftp sftp-server.exe' | Set-Content (Join-Path $ssh 'sshd_config')
    $healthy = Get-GMSSHReadiness -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh
    Assert $healthy.readyToPair 'Healthy fixture was rejected'
    $export = Get-GMSSHConnectionInfo -DataRoot $data
    Assert ($export.addresses[0] -eq '10.10.10.2' -and $export.sshStatus -eq 'Running' -and $export.sshHostPublicKey -ceq $public) 'Live connection export changed identity or kept stale address'
    Assert ($export.desktopAuth -eq 'manual') 'Legacy export claimed shared desktop authentication'
    $agentPath=Join-Path $data 'agent.json';$agent=Get-Content $agentPath -Raw|ConvertFrom-Json
    $agent|Add-Member -NotePropertyName unifiedPassword -NotePropertyValue $true -Force
    $agent|ConvertTo-Json|Set-Content $agentPath -Encoding UTF8
    Assert ((Get-GMSSHConnectionInfo -DataRoot $data).desktopAuth -eq 'shared-ssh') 'Managed shared authentication was not exported'
    $agent.unifiedPassword=$false;$agent|ConvertTo-Json|Set-Content $agentPath -Encoding UTF8
    $script:taskValid = $false
    Assert (-not (Get-GMSSHReadiness -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh).readyToPair) 'Wrong tray target was accepted'
    $script:taskValid = $true
    $script:taskUserValid=$false
    Assert (-not (Get-GMSSHReadiness -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh).readyToPair) 'Wrong tray principal was accepted'
    $script:taskUserValid=$true
    Assert ((Get-GMSSHStartupStatus -DataRoot $data).servicesReady) 'Healthy startup service snapshot was rejected'
    'Subsystem sftp other-server.exe' | Set-Content (Join-Path $ssh 'sshd_config')
    Assert (-not (Get-GMSSHReadiness -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh).readyToPair) 'Missing SFTP was accepted'
    Assert ((Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $true -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh) -eq 'Existing') 'Existing installation was not preserved'
    $savedAgent=Get-Content $agentPath -Raw
    $savedConnection=Get-Content (Join-Path $data 'connection.json') -Raw
    try {
        # The new SSH account differs from the original interactive tray user.
        $script:sid='S-1-5-21-1-2-3-1004'
        $agent=@{computer=[Environment]::MachineName;username='gmssh';installationMode='preserve-existing';managedAccountSid=$script:sid;accountSid=$script:sid;unifiedPassword=$false;accountRole='Administrator';trayUserSid=$script:traySid;engine=(Join-Path $fixture 'rustdesk.exe');managedSSHControllerAddress='10.10.10.1'}
        $connection.sshPort=22;$connection.sshBinary=Join-Path $fixture 'sshd.exe';$connection.sshConfig=Join-Path $ssh 'sshd_config'
        $script:existingProfile=[pscustomobject]@{accountSid=$script:sid;sshBinary=$connection.sshBinary;sshConfig=$connection.sshConfig;sshPort=22;engine=$agent.engine;sshHostPublicKey=$public;sshHostFingerprint=$fingerprint;sshPolicyScope='user-and-controller-address'}
        @'
function Get-GMSSHConnectHealth { param($ProgramRoot,$DataRoot,[switch]$Wait);@{ready=$true;detail='fixture'} }
function Get-GMSSHConnectTask { param($ProgramRoot,$DataRoot);@{State='Running'} }
function Get-GMSSHConnectRule { param($ProgramRoot);@{Enabled='True'} }
'@ | Set-Content (Join-Path $script:program 'setup-connect.ps1') -Encoding UTF8
        $connection|ConvertTo-Json|Set-Content (Join-Path $data 'connection.json') -Encoding UTF8
        $agent|ConvertTo-Json|Set-Content $agentPath -Encoding UTF8
        Assert ((Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $false -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh) -ceq 'Existing') 'Managed preserve install was rejected'
        Assert ($script:managedPolicySeen -and $script:policyAddressSeen -ceq '10.10.10.1' -and (Get-GMSSHReadiness -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh).readyToPair) 'Managed preserve readiness or policy probe was rejected'
        Assert ((Get-GMSSHConnectionInfo -DataRoot $data).desktopAuth -ceq 'manual') 'Managed preserve account claimed shared desktop credentials'
        $script:firewallProfiles.Private=$false
        Assert (-not (Get-GMSSHReadiness -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh).readyToPair) 'Default readiness accepted a disabled profile'
        $blocked=$false;try{Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $false -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh|Out-Null}catch{$blocked=$true}
        Assert $blocked 'Default Existing plan accepted a disabled profile'
        $agent.preservedFirewall=Get-GMSSHNewPreservedFirewall $agent.managedSSHControllerAddress
        $agent|ConvertTo-Json -Depth 6|Set-Content $agentPath -Encoding UTF8
        $preservedReady=Get-GMSSHReadiness -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh
        Assert ($preservedReady.readyToPair -and @($preservedReady.checks|Where-Object {$_.name -ceq '防火墙状态' -and $_.detail -like '*Private 仍关闭*' -and $_.detail -like '*TLS*'}).Count -eq 1) 'Readiness hid the disabled profile or rejected the explicit policy'
        Assert ((Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $false -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh) -ceq 'Existing') 'Existing plan rejected an unchanged explicit firewall policy'
        $savedPolicy=$agent.preservedFirewall
        foreach($bad in @('null','missing-profile','string-switch','extra-field','public-address','controller-conflict','wrong-schema')){
            $policy=$savedPolicy|ConvertTo-Json -Depth 6|ConvertFrom-Json
            switch($bad){
                null{$policy=$null}
                missing-profile{$policy.profiles.PSObject.Properties.Remove('Public')}
                string-switch{$policy.profiles.Private='False'}
                extra-field{$policy|Add-Member -NotePropertyName enabled -NotePropertyValue $true}
                public-address{$policy.controllerAddress='192.0.2.10'}
                controller-conflict{$policy.controllerAddress='10.10.10.99'}
                wrong-schema{$policy.schema=2}
            }
            $agent.preservedFirewall=$policy;$agent|ConvertTo-Json -Depth 6|Set-Content $agentPath -Encoding UTF8
            Assert (-not (Get-GMSSHReadiness -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh).readyToPair) ('Readiness accepted malformed firewall policy: '+$bad)
            $blocked=$false;try{Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $false -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh|Out-Null}catch{$blocked=$true}
            Assert $blocked ('Existing plan accepted malformed firewall policy: '+$bad)
        }
        $agent.preservedFirewall=$savedPolicy;$agent|ConvertTo-Json -Depth 6|Set-Content $agentPath -Encoding UTF8
        $script:firewallProfiles.Domain=$false
        Assert (-not (Get-GMSSHReadiness -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh).readyToPair) 'Readiness accepted actual firewall profile drift'
        $blocked=$false;try{Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $false -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh|Out-Null}catch{$blocked=$true}
        Assert $blocked 'Existing plan accepted actual firewall profile drift'
        $script:firewallProfiles.Domain=$true;$script:firewallProfiles.Private=$true;$agent.Remove('preservedFirewall')
        $agent|ConvertTo-Json -Depth 6|Set-Content $agentPath -Encoding UTF8
        foreach($mismatch in @('accountSid','managedAccountSid','username','unifiedPassword')){
            $original=$agent[$mismatch]
            $agent[$mismatch]=switch($mismatch){username{'Existing User'};unifiedPassword{$true};default{'S-1-5-21-1-2-3-9999'}}
            if($mismatch -ceq 'username'){$connection.username=$agent.username;$connection|ConvertTo-Json|Set-Content (Join-Path $data 'connection.json') -Encoding UTF8}
            $agent|ConvertTo-Json|Set-Content $agentPath -Encoding UTF8
            Assert (-not (Get-GMSSHReadiness -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh).readyToPair) ('Readiness accepted preserve binding mismatch: '+$mismatch)
            $blocked=$false;try{Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $false -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh|Out-Null}catch{$blocked=$true}
            Assert $blocked ('Existing plan accepted preserve binding mismatch: '+$mismatch)
            Assert ((Get-GMSSHConnectionInfo -DataRoot $data).desktopAuth -ceq 'manual') 'Invalid preserve state claimed shared desktop credentials'
            $agent[$mismatch]=$original
            if($mismatch -ceq 'username'){$connection.username=$original;$connection|ConvertTo-Json|Set-Content (Join-Path $data 'connection.json') -Encoding UTF8}
        }
        # Legacy external accounts can also be named gmssh; the name grants no ownership.
        $agent.Remove('managedAccountSid');$agent|ConvertTo-Json|Set-Content $agentPath -Encoding UTF8
        Assert ((Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $false -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh) -ceq 'Existing') 'Legacy external gmssh install was rejected'
        Assert ((Get-GMSSHReadiness -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh).readyToPair -and -not $script:managedPolicySeen) 'Legacy external gmssh received managed-account policy'
        $blocked=$false;try{Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $false -PreserveExisting $true -WindowsUser gmssh -CreateManagedAccount $true -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh|Out-Null}catch{$blocked=$true}
        Assert $blocked 'Legacy preserve account could silently migrate through first-run creation'
        $agent.accountSid='S-1-5-21-1-2-3-9999';$agent|ConvertTo-Json|Set-Content $agentPath -Encoding UTF8
        Assert (-not (Get-GMSSHReadiness -DataRoot $data -ProgramRoot $script:program -SSHRoot $ssh).readyToPair) 'Legacy preserve readiness accepted an unrelated account SID'
    } finally {
        $script:firewallProfiles=[ordered]@{Domain=$true;Private=$true;Public=$true}
        $script:sid=$script:traySid
        $savedAgent|Set-Content $agentPath -Encoding UTF8
        $savedConnection|Set-Content (Join-Path $data 'connection.json') -Encoding UTF8
        Remove-Item (Join-Path $script:program 'setup-connect.ps1')
    }
    $blocked = $false
    try { Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $true -DataRoot (Join-Path $fixture 'new-data') -ProgramRoot (Join-Path $fixture 'new-program') -SSHRoot (Join-Path $fixture 'new-ssh') | Out-Null } catch { $blocked=$true }
    Assert $blocked 'Foreign gmssh account was accepted'
    $script:accountPresent=$false;$script:ports=@();$script:rulePresent=$false;$script:desktopPresent=$false
    function Get-Service { param($Name,$ErrorAction) }
    $manifest=@{rustdesk=@{sha256=('a'*64)}}
    foreach ($name in @('openssh','vcredist')) {
        $file=Join-Path $package ('installers\'+$name+'.exe');'fixture'|Set-Content $file
        $manifest[$name]=@{filename=$name+'.exe';sha256=(Get-FileHash $file -Algorithm SHA256).Hash.ToLowerInvariant()}
    }
    $manifest|ConvertTo-Json|Set-Content (Join-Path $package 'windows-installers.json') -Encoding UTF8
    'fixture'|Set-Content (Join-Path $package 'desktop-engine.zip')
    @{filename='desktop-engine.zip';sourceSha256=('a'*64);sha256=(Get-FileHash (Join-Path $package 'desktop-engine.zip') -Algorithm SHA256).Hash.ToLowerInvariant()}|ConvertTo-Json|Set-Content (Join-Path $package 'desktop-payload.json') -Encoding UTF8
    Assert ((Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $true -DataRoot (Join-Path $fixture 'new-data') -ProgramRoot (Join-Path $fixture 'new-program') -SSHRoot (Join-Path $fixture 'new-ssh')) -eq 'New') 'Fresh verified payload was rejected'
    Remove-Item (Join-Path $package 'installers\vcredist.exe')
    $manifest.vcredist.filename='VC_redist.x64.exe';$manifest.vcredist.version='14.51.36247.0'
    $manifest.vcredist.url='https://download.visualstudio.microsoft.com/download/pr/fixture/VC_redist.x64.exe'
    $manifest|ConvertTo-Json|Set-Content (Join-Path $package 'windows-installers.json') -Encoding UTF8
    @{runtimeSource='microsoft'}|ConvertTo-Json|Set-Content (Join-Path $package 'setup-config.json') -Encoding UTF8
    Assert ((Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $true -DataRoot (Join-Path $fixture 'new-data') -ProgramRoot (Join-Path $fixture 'new-program') -SSHRoot (Join-Path $fixture 'new-ssh')) -eq 'New') 'Official runtime download plan was rejected'
    $manifest.vcredist.url='https://example.invalid/runtime.exe'
    $manifest|ConvertTo-Json|Set-Content (Join-Path $package 'windows-installers.json') -Encoding UTF8
    $blocked=$false;try { Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $true -DataRoot (Join-Path $fixture 'new-data') -ProgramRoot (Join-Path $fixture 'new-program') -SSHRoot (Join-Path $fixture 'new-ssh')|Out-Null } catch { $blocked=$true }
    Assert $blocked 'Unofficial runtime source was accepted'
    $manifest.vcredist.url='https://download.visualstudio.microsoft.com/download/pr/fixture/VC_redist.x64.exe'
    $manifest|ConvertTo-Json|Set-Content (Join-Path $package 'windows-installers.json') -Encoding UTF8
    'damaged'|Set-Content (Join-Path $package 'installers\openssh.exe')
    $blocked=$false;try { Get-GMSSHInstallPlan -SetupRoot $package -Dedicated $true -DataRoot (Join-Path $fixture 'new-data') -ProgramRoot (Join-Path $fixture 'new-program') -SSHRoot (Join-Path $fixture 'new-ssh')|Out-Null } catch { $blocked=$true }
    Assert $blocked 'Damaged offline payload was accepted'
    $tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseInput($SetupSource,[ref]$tokens,[ref]$errors)
    Assert (-not $errors.Count) 'Setup script parse failed'
    $parameters=[scriptblock]::Create($ast.ParamBlock.Extent.Text+"`n'accepted'")
    Assert ((& $parameters -WindowsUser '测试用户' -ExpectedComputer '测试电脑' -TrayUserSid $script:sid) -eq 'accepted') 'Unicode Windows identity was rejected'
    $blocked=$false;try { & $parameters -TrayUserSid 'S-1-5-21-1-2-3-1001 -TrayOnly'|Out-Null } catch { $blocked=$true }
    Assert $blocked 'Injected tray identity was accepted'
    Assert ($script:mutations -eq 0) 'Read-only checks changed the system'
    'PASS: preflight, existing install, managed/legacy preserve SID binding, distinct tray SID, manual desktop credentials, offline corruption, official runtime source, readiness, Unicode parameters and no mutations.'
} finally { if (Test-Path $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force } }
