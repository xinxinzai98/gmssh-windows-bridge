#requires -Version 5.1
# Actual installer core, real temporary files, synthetic users/tasks/credentials.
$ErrorActionPreference='Stop'
$sourceRoot=Join-Path $PSScriptRoot '..\gmssh_windows_bridge'
. (Join-Path $sourceRoot 'setup-existing.ps1')
function Assert($value,[string]$message){if(-not $value){throw $message}}
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('gmssh-managed-fixture-'+[Guid]::NewGuid().ToString('N'))
$setup=Join-Path $fixture 'setup'
[void][IO.Directory]::CreateDirectory($setup)
foreach($file in Get-ChildItem -LiteralPath $sourceRoot -File|Where-Object{$_.Extension -in @('.ps1','.json')}){
    Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $setup $file.Name)
}
[IO.File]::WriteAllBytes((Join-Path $setup 'gmssh-connect.exe'),[byte[]](77,90,1))
'{"protocol":1,"filename":"gmssh-connect.exe","sha256":"synthetic"}'|Set-Content (Join-Path $setup 'connect-payload.json') -Encoding UTF8
'{"version":"0.4.0a42"}'|Set-Content (Join-Path $setup 'setup-config.json') -Encoding UTF8
foreach($folder in @('brand','third-party-licenses')){
    [void][IO.Directory]::CreateDirectory((Join-Path $setup $folder))
    [IO.File]::WriteAllText((Join-Path $setup ($folder+'\fixture.txt')),'synthetic resource')
}
$maintenance=@'
function Register-GMSSHTrayTask {
    param($ProgramRoot,$TrayUserSid)
    $script:taskWrites++
    if($script:mode -eq 'tray-failure'){throw 'Synthetic tray registration failure'}
}
'@
$connect=@'
function Enable-GMSSHExistingCredentials {
    param($ProgramRoot,$DataRoot,$WindowsPassword,$DesktopPassword,[switch]$NoUI)
    Assert ($NoUI -and $WindowsPassword.Length -eq $script:accountSecret.Length -and $DesktopPassword.Length -eq $script:desktopSecret.Length) 'Installer did not forward separate caller-owned secrets'
    $script:credentialWrites++
    if($script:mode -eq 'credential-failure'){throw 'Synthetic credential rejection'}
}
'@
[IO.File]::WriteAllText((Join-Path $setup 'setup-maintenance.ps1'),$maintenance)
[IO.File]::WriteAllText((Join-Path $setup 'setup-connect.ps1'),$connect)
[IO.File]::WriteAllText((Join-Path $setup 'setup-uninstall.ps1'),'function Register-GMSSHUninstaller {param($ProgramRoot,$Version);$script:registryWrites++}')
$script:sid='S-1-5-21-1-2-3-4001'
$script:user=$null;$script:members=@{};$script:mode='success'
$script:creates=0;$script:removes=0;$script:taskWrites=0;$script:credentialWrites=0;$script:registryWrites=0;$script:serviceWrites=0
$script:firewallWrites=0;$script:firewallProfiles=[ordered]@{Domain=$true;Private=$true;Public=$true};$originalSSHConnection=$env:SSH_CONNECTION
function Get-NetFirewallProfile{param($PolicyStore,$ErrorAction);foreach($name in $script:firewallProfiles.Keys){[pscustomobject]@{Name=$name;Enabled=$script:firewallProfiles[$name]}}}
function Set-NetFirewallProfile{$script:firewallWrites++;throw 'Original firewall profile mutation forbidden'}
function Copy-User($user){
    if($user){[pscustomobject]@{Name=$user.Name;Enabled=$user.Enabled;SID=[pscustomobject]@{Value=$user.SID.Value}}}
}
function Get-LocalUser{param($Name,$ErrorAction);Copy-User $script:user}
function New-LocalUser{
    param($Name,$Password,[switch]$AccountNeverExpires,[switch]$PasswordNeverExpires,$Description)
    Assert ($Name -ceq 'gmssh' -and -not $script:user) 'Installer attempted to replace a pre-existing account'
    $script:creates++;$script:user=[pscustomobject]@{Name='gmssh';Enabled=$true;SID=[pscustomobject]@{Value=$script:sid}}
    # Windows may already have placed a new user into Users.
    $script:members['Users']=$true
    Copy-User $script:user
}
function Remove-LocalUser{
    param($SID,$ErrorAction)
    Assert ($script:user -and $SID -ceq $script:user.SID.Value) 'Rollback deleted an unowned account'
    $script:removes++;$script:user=$null
}
function Get-LocalGroup{param($SID);[pscustomobject]@{Name=$(if($SID -eq 'S-1-5-32-544'){'Administrators'}else{'Users'})}}
function Get-LocalGroupMember{param($Group);if($script:members[$Group]){Copy-User $script:user}}
function Add-LocalGroupMember{
    param($Group,$Member,$ErrorAction)
    Assert (-not $script:members[$Group]) 'Duplicate group membership was added'
    if($script:mode -eq 'group-failure'){throw 'Synthetic group failure'}
    $script:members[$Group]=$true
}
function Get-GMSSHInstallPlan{
    param($SetupRoot,$Dedicated,$MonitorOnly,$TrayOnly,$PreserveExisting,$WindowsUser,$DataRoot,$ProgramRoot,$CreateManagedAccount,$PreserveFirewallState,$FirewallControllerAddress)
    Assert ($PreserveExisting -and $CreateManagedAccount -and -not $Dedicated -and $WindowsUser -ceq 'gmssh') 'Installer used the exclusive-service path'
    Assert ($script:creates -eq 0) 'Preflight ran after account creation'
    if($script:user){throw 'Synthetic existing-account conflict'}
    if($PreserveFirewallState){Assert ($FirewallControllerAddress -ceq '10.20.30.40') 'Original private SSH peer did not reach the second preflight'}
    'PreserveExisting'
}
function Get-GMSSHExistingServices{
    param($WindowsUser,[switch]$ManagedAccount,$ControllerAddress)
    Assert ($script:user -and $WindowsUser -ceq 'gmssh' -and $ManagedAccount) 'Post-create binding omitted the real new account'
    if($script:mode -eq 'policy-failure'){throw 'Synthetic SSH restriction'}
    if($script:mode -eq 'sid-change'){$script:user.SID.Value='S-1-5-21-1-2-3-9999';throw 'Synthetic identity replacement'}
    if($script:mode -eq 'firewall-drift'){$script:firewallProfiles.Public=$false}
    [pscustomobject]@{username='gmssh';accountSid=$script:user.SID.Value;sshPort=22;sshBinary='synthetic-sshd.exe';sshConfig='synthetic-config';sshHostPublicKey='synthetic-public-key';sshHostFingerprint='synthetic-pin';engine='synthetic-existing-rustdesk.exe'}
}
function Get-GMSSHAddresses{'192.0.2.22'}
function Get-GMSSHReadiness{
    param($DataRoot,$ProgramRoot)
    [pscustomobject]@{readyToPair=($script:mode -ne 'credential-failure')}
}
function Start-Service{$script:serviceWrites++;throw 'Original service mutation forbidden'}
function Stop-Service{$script:serviceWrites++;throw 'Original service mutation forbidden'}
function Set-Service{$script:serviceWrites++;throw 'Original service mutation forbidden'}
function Set-LocalUser{throw 'Existing password mutation forbidden'}
$script:realCopy=Get-Command Microsoft.PowerShell.Management\Copy-Item
$script:realSave=(Get-Command Save-GMSSHExistingConnection).ScriptBlock
function Save-GMSSHExistingConnection{
    param($Profile,$DataRoot,$ControllerAddress,$SetupNonce)
    if($script:mode -eq 'marker-failure'){
        [void][IO.Directory]::CreateDirectory($DataRoot)
        throw 'Synthetic marker write failure'
    }
    & $script:realSave @PSBoundParameters
}
function Copy-Item{
    param($LiteralPath,$Destination,[switch]$Recurse,$ErrorAction)
    if($script:mode -eq 'copy-failure' -and [IO.Path]::GetFileName($LiteralPath) -eq 'collector.ps1'){throw 'Synthetic copy failure'}
    & $script:realCopy -LiteralPath $LiteralPath -Destination $Destination -Recurse:$Recurse -ErrorAction Stop
}
$script:accountSecret=ConvertTo-SecureString 'synthetic-NewAccount-123' -AsPlainText -Force
$script:desktopSecret=ConvertTo-SecureString 'synthetic-OldDesktop-456' -AsPlainText -Force
try{
    foreach($caseName in @('success','group-failure','policy-failure','copy-failure','marker-failure','sid-change','credential-failure','tray-failure','account-conflict','default-firewall-off','preserve-firewall-off','firewall-drift')){
        $script:mode=$caseName;$script:user=$null;$script:members=@{};$script:creates=0;$script:removes=0;$script:taskWrites=0;$script:credentialWrites=0;$script:registryWrites=0
        $script:firewallProfiles=[ordered]@{Domain=$true;Private=$true;Public=$true};$env:SSH_CONNECTION=''
        $keepFirewall=$caseName -in @('preserve-firewall-off','firewall-drift')
        if($caseName -eq 'default-firewall-off' -or $keepFirewall){$script:firewallProfiles.Private=$false}
        if($keepFirewall){$env:SSH_CONNECTION='10.20.30.40 12345 10.20.30.50 22'}
        $caseRoot=Join-Path $fixture $caseName;[void][IO.Directory]::CreateDirectory($caseRoot)
        $program=Join-Path $caseRoot 'program';$data=Join-Path $caseRoot 'data'
        if($caseName -eq 'account-conflict'){$script:user=[pscustomobject]@{Name='gmssh';Enabled=$true;SID=[pscustomobject]@{Value='S-1-5-21-1-2-3-9999'}}}
        $caught=$null;$result=$null
        try{$result=Install-GMSSHManagedPreserved -SetupRoot $setup -ProgramRoot $program -DataRoot $data -ExpectedComputer ([Environment]::MachineName) -TrayUserSid 'S-1-5-21-1-2-3-1001' -SSHControllerAddress '192.0.2.10' -AccountPassword $script:accountSecret -DesktopPassword $script:desktopSecret -PreserveFirewallState:$keepFirewall}catch{$caught=$_.Exception}
        if($caseName -in @('success','credential-failure','preserve-firewall-off')){
            Assert (-not $caught -and $result.installed -and $result.username -ceq 'gmssh' -and $script:user -and $script:removes -eq 0) ('Valid installation failed: '+$caseName+'; '+$caught.Message)
            $state=Get-Content (Join-Path $data 'agent.json') -Raw|ConvertFrom-Json
            Assert ($state.installationMode -ceq 'preserve-existing' -and $state.accountSid -ceq $script:sid -and $state.managedAccountSid -ceq $script:sid -and -not $state.unifiedPassword -and $state.trayUserSid -cne $script:sid) 'Service ownership and account ownership were conflated'
            Assert (-not (Test-Path (Join-Path $program '.gmssh-managed-setup')) -and -not (Test-Path (Join-Path $data '.gmssh-managed-setup'))) 'Committed installation retained a transient marker'
            Assert ($result.activationComplete -eq ($caseName -ne 'credential-failure')) 'Credential failure falsely reported complete activation'
            if($keepFirewall){Assert ($state.preservedFirewall.schema -eq 1 -and $state.preservedFirewall.controllerAddress -ceq '10.20.30.40' -and $state.managedSSHControllerAddress -ceq '10.20.30.40' -and $state.preservedFirewall.profiles.Domain -and -not $state.preservedFirewall.profiles.Private -and $state.preservedFirewall.profiles.Public -and -not $script:firewallProfiles.Private) 'Committed firewall policy differs from actual preserved profiles'}
            else{Assert (@($state.PSObject.Properties.Name) -cnotcontains 'preservedFirewall') 'Default installation gained a firewall exception'}
        }else{
            Assert ([bool]$caught) ('Injected failure was ignored: '+$caseName)
            if($caseName -eq 'sid-change'){Assert ($script:user -and $script:removes -eq 0) 'SID replacement was deleted'}
            elseif($caseName -eq 'marker-failure'){Assert (-not $script:user -and $script:removes -eq 1 -and (Test-Path $data) -and -not (Test-Path $program) -and $caught.Message -like '*部分本次目录或账号未能安全回收*') 'Unmarked directory was deleted or rollback falsely reported complete'}
            elseif($caseName -eq 'account-conflict'){Assert ($script:creates -eq 0 -and $script:removes -eq 0) 'Pre-existing account was overwritten'}
            elseif($caseName -eq 'default-firewall-off'){Assert ($script:creates -eq 0 -and $script:removes -eq 0 -and -not (Test-Path $data)) 'Default firewall guard ran after account creation'}
            elseif($caseName -eq 'tray-failure'){Assert ($script:user -and (Test-Path (Join-Path $data 'agent.json')) -and $script:removes -eq 0) 'Committed identity was discarded after a later error'}
            else{Assert (-not $script:user -and $script:removes -eq 1 -and -not (Test-Path $program) -and -not (Test-Path $data)) 'Precommit failure did not recover only the new account and directories'}
        }
        Assert ($script:serviceWrites -eq 0 -and $script:firewallWrites -eq 0) 'Original services or firewall profiles were changed'
        $copy=$script:accountSecret.Copy();$copy.Dispose();$copy=$script:desktopSecret.Copy();$copy.Dispose()
    }
    # Run the actual NoUI entry in an isolated child. All installation functions
    # are replaced by a non-mutating protocol stub in the child's setup root.
    $admin=(New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if($admin){
        $entry=Join-Path $fixture 'entry'
        [void][IO.Directory]::CreateDirectory($entry)
        [IO.File]::WriteAllBytes((Join-Path $entry 'setup-windows.ps1'),[IO.File]::ReadAllBytes((Join-Path $sourceRoot 'setup-windows.ps1')))
        [IO.File]::WriteAllBytes((Join-Path $entry 'setup-existing.ps1'),[IO.File]::ReadAllBytes((Join-Path $sourceRoot 'setup-existing.ps1')))
        '{"version":"0.4.0a42","controllerAddress":"LocalSubnet"}'|Set-Content (Join-Path $entry 'setup-config.json') -Encoding UTF8
        $stub=@'
. (Join-Path $PSScriptRoot 'setup-existing.ps1')
function Get-GMSSHInstallPlan {
 param($SetupRoot,$Dedicated,$MonitorOnly,$TrayOnly,$PreserveExisting,$WindowsUser,$CreateManagedAccount,$PreserveFirewallState,$FirewallControllerAddress)
 if(-not $CreateManagedAccount -or -not $PreserveExisting -or $WindowsUser -cne 'gmssh' -or $Dedicated){throw 'Invalid NoUI mode'}
 if($PreserveFirewallState -and $FirewallControllerAddress -cne '10.20.30.40'){throw 'Private controller context did not reach preflight'}
 'PreserveExisting'
}
function Install-GMSSHManagedPreserved {
 param($SetupRoot,$ProgramRoot,$DataRoot,$ExpectedComputer,$TrayUserSid,$ControllerAddress,$SSHControllerAddress,$AccountPassword,$DesktopPassword,[switch]$PreserveFirewallState)
 if($AccountPassword.Length -lt 8 -or $DesktopPassword.Length -lt 1 -or $SSHControllerAddress -cnotin @('192.0.2.10','','10.20.30.40')){throw 'Secret/context protocol failed'}
 foreach($pair in @(@($AccountPassword,'synthetic-专用账户-123'),@($DesktopPassword,'synthetic-桌面-456'))){
  $pointer=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($pair[0])
  try{if([Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) -cne $pair[1]){throw 'UTF-8 credential protocol failed'}}
  finally{[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)}
 }
 if($PreserveFirewallState -and $SSHControllerAddress -cne '10.20.30.40'){throw 'Private controller context did not reach installer'}
 if($env:GMSSH_NOUI_FIXTURE_FAIL -ceq '1'){throw 'Synthetic installer failure after input validation'}
 Write-Warning 'Policy scope must be reported in the result, never mixed with JSON.'
 [pscustomobject]@{installed=$true;activationComplete=$true;readyToPair=$true;username='gmssh';originalServicesManaged=$false;sourceContextLimited=(-not [bool]$SSHControllerAddress)}
}
'@
        [IO.File]::WriteAllText((Join-Path $entry 'setup-checks.ps1'),$stub,[Text.UTF8Encoding]::new($true))
        foreach($inputCase in @('valid','utf8-bom','empty-input','utf16-input','installer-failure','missing-peer','extra-field','missing-desktop','short-password','oversized','invalid-utf8','firewall-private-peer','firewall-explicit-controller','firewall-missing-peer','firewall-public-peer')){
            $payload=@{newAccountPassword='synthetic-专用账户-123';desktopPassword='synthetic-桌面-456'}
            if($inputCase -eq 'extra-field'){$payload.ProgramRoot='untrusted'}
            if($inputCase -eq 'missing-desktop'){$payload.Remove('desktopPassword')}
            if($inputCase -eq 'short-password'){$payload.newAccountPassword='short'}
            if($inputCase -eq 'oversized'){$payload.newAccountPassword='synthetic-'+('x'*8192)}
            if($inputCase -eq 'invalid-utf8'){$payload.newAccountPassword='synthetic-INVALID_UTF8-123'}
            $info=New-Object Diagnostics.ProcessStartInfo
            $info.FileName=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
            $info.Arguments='-NoLogo -NoProfile -NonInteractive -InputFormat Text -ExecutionPolicy RemoteSigned -File "'+(Join-Path $entry 'setup-windows.ps1')+'" -ExpectedComputer '+[Environment]::MachineName+' -TrayUserSid S-1-5-21-1-2-3-1001 -PreserveExisting -CreateManagedAccount -NoUI'
            if($inputCase -like 'firewall-*'){$info.Arguments+=' -PreserveFirewallState'}
            if($inputCase -in @('firewall-private-peer','firewall-public-peer')){$info.Arguments+=' -ControllerAddress 192.168.1.70'}
            if($inputCase -eq 'firewall-explicit-controller'){$info.Arguments+=' -ControllerAddress 10.20.30.40'}
            $info.UseShellExecute=$false;$info.CreateNoWindow=$true
            $info.RedirectStandardInput=$info.RedirectStandardOutput=$info.RedirectStandardError=$true
            $info.EnvironmentVariables['SSH_CONNECTION']='192.0.2.10 12345 192.0.2.20 22'
            if($inputCase -eq 'firewall-private-peer'){$info.EnvironmentVariables['SSH_CONNECTION']='10.20.30.40 12345 10.20.30.50 22'}
            if($inputCase -in @('missing-peer','firewall-missing-peer','firewall-explicit-controller')){$info.EnvironmentVariables.Remove('SSH_CONNECTION')}
            $info.EnvironmentVariables['GMSSH_NOUI_FIXTURE_FAIL']=$(if($inputCase -eq 'installer-failure'){'1'}else{'0'})
            $child=New-Object Diagnostics.Process;$child.StartInfo=$info
            try{
                [void]$child.Start();$out=$child.StandardOutput.ReadToEndAsync();$err=$child.StandardError.ReadToEndAsync()
                if($inputCase -in @('empty-input','firewall-missing-peer','firewall-public-peer')){$child.StandardInput.Close()}
                else{
                    $bytes=[Text.UTF8Encoding]::new($false).GetBytes(($payload|ConvertTo-Json -Compress)+[Environment]::NewLine)
                    if($inputCase -eq 'invalid-utf8'){$offset=[Text.Encoding]::ASCII.GetString($bytes).IndexOf('INVALID_UTF8');$bytes[$offset]=255}
                    # Framework Process may already have emitted its writer's UTF-8 preamble.
                    if($inputCase -eq 'utf8-bom' -and $child.StandardInput.Encoding.GetPreamble().Length -eq 0){$bytes=[byte[]](@(239,187,191)+$bytes)}
                    if($inputCase -eq 'utf16-input'){$bytes=[byte[]]([Text.Encoding]::Unicode.GetPreamble()+[Text.Encoding]::Unicode.GetBytes(($payload|ConvertTo-Json -Compress)+[Environment]::NewLine))}
                    try{$child.StandardInput.BaseStream.Write($bytes,0,$bytes.Length);$child.StandardInput.BaseStream.Flush()}finally{[Array]::Clear($bytes,0,$bytes.Length);$child.StandardInput.Close()}
                }
                Assert ($child.WaitForExit(10000)) 'Owned NoUI entry child timed out'
                $body=$out.GetAwaiter().GetResult();$errors=$err.GetAwaiter().GetResult()
                Assert (-not $body.Contains('synthetic-') -and -not $errors.Contains('synthetic-')) 'A provided secret reached output'
                $reply=$body|ConvertFrom-Json
                $phase=if($reply.phase -cin @('preflight','managed-input','managed-preserve')){$reply.phase}else{'unknown'}
                $code=if($reply.code -cin @('GMSSH_PREFLIGHT_FAILED','GMSSH_FIREWALL_POLICY_INVALID','GMSSH_MANAGED_INPUT_INVALID','GMSSH_MANAGED_PRESERVE_INCOMPLETE')){$reply.code}else{'unknown'}
                if($inputCase -in @('valid','utf8-bom','missing-peer','firewall-private-peer','firewall-explicit-controller')){Assert ($child.ExitCode -eq 0 -and $reply.status -eq 'ok' -and $reply.result.username -ceq 'gmssh' -and $reply.result.sourceContextLimited -eq ($inputCase -eq 'missing-peer')) ('Valid explicit NoUI request failed: case='+$inputCase+'; exit='+$child.ExitCode+'; phase='+$phase+'; code='+$code)}
                else{
                    $expectedPhase='managed-input';$expectedCode='GMSSH_MANAGED_INPUT_INVALID'
                    if($inputCase -eq 'installer-failure'){$expectedPhase='managed-preserve';$expectedCode='GMSSH_MANAGED_PRESERVE_INCOMPLETE'}
                    if($inputCase -in @('firewall-missing-peer','firewall-public-peer')){$expectedPhase='preflight';$expectedCode='GMSSH_FIREWALL_POLICY_INVALID'}
                    Assert ($child.ExitCode -ne 0 -and $reply.status -eq 'error' -and $reply.phase -ceq $expectedPhase -and $reply.code -ceq $expectedCode) ('NoUI failure classification changed: case='+$inputCase+'; exit='+$child.ExitCode+'; phase='+$phase+'; code='+$code)
                }
            }finally{if(-not $child.HasExited){$child.Kill();$null=$child.WaitForExit(5000)};$child.Dispose()}
        }
    }else{'SKIP: actual NoUI entry requires an already elevated test token; mocked core checks passed.'}
    'PASS: managed account with preserved services, real-profile firewall policy and drift/default guards, separate secrets, ownership-bound rollback, partial activation and explicit private-controller NoUI protocol; only synthetic account/task/profile operations.'
}finally{$env:SSH_CONNECTION=$originalSSHConnection;$script:accountSecret.Dispose();$script:desktopSecret.Dispose();Remove-Item -LiteralPath $fixture -Recurse -Force}
