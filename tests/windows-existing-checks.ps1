#requires -Version 5.1
# Real disposable files; every service, account, process and firewall query is a fixture.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../gmssh_windows_bridge/setup-checks.ps1')
. (Join-Path $PSScriptRoot '../gmssh_windows_bridge/setup-connect.ps1')
. (Join-Path $PSScriptRoot '../gmssh_windows_bridge/setup-network.ps1')
. (Join-Path $PSScriptRoot '../gmssh_windows_bridge/credential-dialog.ps1')
$script:realSSHOptions=${function:Get-GMSSHExistingSSHOptions}
$script:realSSHProcess=${function:Invoke-GMSSHExistingSSHProcess}
$script:realSystemSSHOptions=${function:Invoke-GMSSHSystemSSHOptions}
$script:realProbeProcesses=${function:Complete-GMSSHSystemSSHProbeProcesses}
function Assert($value,[string]$message){if(-not $value){throw $message}}
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('gmssh-existing-'+[guid]::NewGuid().ToString('N'))
$script:sshBinary=Join-Path $fixture 'sshd.exe';$script:engine=Join-Path $fixture 'rustdesk.exe'
$script:config=Join-Path $fixture 'custom-sshd.conf';$key=Join-Path $fixture 'host_ed25519'
$dataRoot=Join-Path $fixture 'data';$root=Join-Path $fixture 'program'
$script:mutations=0;$script:connectStarts=0;$script:connectStops=0
$script:accountSid='S-1-5-21-1-2-3-1004';$script:signature='Valid';$script:conflict=$false;$script:administrator=$true
$script:accountQueries=0;$script:gmsshPresent=$false;$script:taskConflict=$false;$script:ruleConflict=$false;$script:portConflict=$false;$script:policyQueries=0
$script:firewallProfiles=[ordered]@{Domain=$true;Private=$true;Public=$true}
function Get-LocalUser{param($Name,$ErrorAction);$script:accountQueries++;if($Name -eq 'gmssh' -and -not $script:gmsshPresent){return};[pscustomobject]@{Name=$Name;Enabled=$true;SID=[pscustomobject]@{Value=$script:accountSid}}}
function Get-LocalGroup{param($SID,$ErrorAction);[pscustomobject]@{Name='Fixture administrators'}}
function Get-LocalGroupMember{param($Group,$ErrorAction);if($script:administrator){[pscustomobject]@{SID=[pscustomobject]@{Value=$script:accountSid}}}}
function Get-Service{param($Name,$ErrorAction);[pscustomobject]@{Status='Running';StartType='Automatic'}}
function Get-CimInstance{param($ClassName,$Filter,$ErrorAction);if($ClassName -eq 'Win32_Processor'){return [pscustomobject]@{Architecture=9}};[pscustomobject]@{StartName='LocalSystem';PathName=$(if($Filter -eq "Name='sshd'"){'"'+$script:sshBinary+'" -f "'+$script:config+'"'}else{'"'+$script:engine+'" --service'})}}
function Get-AuthenticodeSignature{param($LiteralPath);[pscustomobject]@{Status=$script:signature}}
function Get-NetTCPConnection{param($State,$LocalPort,$ErrorAction);if($LocalPort -eq 22257 -and -not $script:portConflict){return};[pscustomobject]@{LocalPort=$LocalPort;OwningProcess=$(if($LocalPort -eq 2222){1000}else{1001})}}
function Get-Process{param($Id,$ErrorAction);[pscustomobject]@{Path=$(if($script:conflict){'foreign.exe'}elseif($Id -eq 1000){$script:sshBinary}else{$script:engine})}}
function Get-GMSSHExistingSSHOptions{param($Binary,$Config,$WindowsUser,$ControllerAddress);Assert ($Binary -ceq $script:sshBinary -and $Config -ceq $script:config) 'Wrong existing SSH was inspected';if($WindowsUser){Assert ($WindowsUser -ceq 'gmssh') 'Wrong user policy context';$script:policyQueries++;$script:policyAddress=$ControllerAddress;$script:userOptions}else{$script:options}}
function Get-NetFirewallProfile{param($PolicyStore,$ErrorAction);Assert ($PolicyStore -ceq 'ActiveStore') 'Wrong firewall store inspected';foreach($name in $script:firewallProfiles.Keys){[pscustomobject]@{Name=$name;Enabled=$script:firewallProfiles[$name]}}}
function Set-NetFirewallProfile{$script:mutations++;throw 'Firewall profile mutation forbidden'}
function Get-ScheduledTask{param($TaskName,$TaskPath,$ErrorAction);if($script:taskConflict){[pscustomobject]@{TaskName='GMSSH Windows Tray'}}}
function Get-NetFirewallRule{param($Name,$ErrorAction);if($script:ruleConflict){[pscustomobject]@{Name='GMSSH-Windows-Connect'}}}
function New-LocalUser{$script:mutations++;throw 'Mutation forbidden'}
function Set-Service{$script:mutations++;throw 'Mutation forbidden'}
function Start-Service{$script:mutations++;throw 'Mutation forbidden'}
function Stop-Service{$script:mutations++;throw 'Mutation forbidden'}
function Set-LocalUser{$script:mutations++;throw 'Mutation forbidden'}
function Stop-GMSSHConnectTask{param($ProgramRoot,$DataRoot);$script:connectStops++}
function Register-GMSSHConnectTask{param($ProgramRoot,$DataRoot);$script:connectStarts++}
try {
    Assert (Test-GMSSHPasswordInput '123456' $false '' $true) 'Existing short credential was rejected'
    Assert (-not (Test-GMSSHPasswordInput '123456' $true '123456' $true)) 'New-password policy was weakened'
    Assert (-not (Test-GMSSHPasswordInput '' $false '' $true)) 'Blank existing credential was accepted'
    Assert (-not (Test-GMSSHPasswordInput "bad`nvalue" $false '' $true)) 'Control characters were accepted'
    New-Item -ItemType Directory -Path $fixture,$dataRoot,$root,(Join-Path $dataRoot 'private')|Out-Null
    foreach($path in @($script:sshBinary,$script:engine,$script:config,(Join-Path $root 'gmssh-connect.exe'),(Join-Path $dataRoot 'private/connect-meta.dat'))){'fixture'|Set-Content $path}
    $public='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA fixture'
    $public|Set-Content ($key+'.pub')
    $script:options=@('port 2222','passwordauthentication yes','subsystem sftp internal-sftp','allowtcpforwarding yes','permitopen any',('hostkey '+$key))
    $script:userOptions=@($script:options)+@('authenticationmethods any','forcecommand none','chrootdirectory none')
    $queries=$script:accountQueries
    $services=Get-GMSSHExistingServices -WindowsUser 'gmssh' -ServiceOnly
    Assert ($script:accountQueries -eq $queries -and -not $services.username -and -not $services.accountSid -and $services.sshPolicyScope -ceq 'service-only') 'Service-only probe queried or claimed an account'
    $blocked=$false;try{Save-GMSSHExistingConnection -Profile $services -DataRoot (Join-Path $fixture 'unbound-data') -ControllerAddress LocalSubnet}catch{$blocked=$true}
    Assert ($blocked -and -not (Test-Path (Join-Path $fixture 'unbound-data'))) 'Service-only profile was saved as an account binding'
    $blocked=$false;try{Get-GMSSHExistingServices -WindowsUser 'gmssh' -ManagedAccount|Out-Null}catch{$blocked=$true}
    Assert $blocked 'Full probe accepted a missing new account'
    $script:gmsshPresent=$true
    $managed=Get-GMSSHExistingServices -WindowsUser 'gmssh' -ManagedAccount -ControllerAddress '10.20.30.40'
    Assert ($managed.accountSid -ceq $script:accountSid -and $managed.username -ceq 'gmssh' -and $script:policyAddress -ceq '10.20.30.40' -and $managed.sshPolicyScope -ceq 'user-and-controller-address') 'New account policy context or identity was lost'
    $withoutAddress=Get-GMSSHExistingServices -WindowsUser 'gmssh' -ManagedAccount 3>$null
    Assert ($withoutAddress.sshPolicyScope -like 'user-only;*') 'Missing source-address limitation was hidden'
    $safePolicy=$script:userOptions
    foreach($restriction in @('allowusers existing','denyusers gmssh','allowgroups sshusers','denygroups administrators','authenticationmethods publickey,password','authenticationmethods publickey','forcecommand internal-sftp','chrootdirectory C:\Sftp','passwordauthentication no','allowtcpforwarding no','permitopen none','disableforwarding yes')){
        $keyword=$restriction.Split(' ')[0]
        $script:userOptions=@($safePolicy|Where-Object {$_ -notlike ($keyword+' *')})+@($restriction)
        $blocked=$false;try{Get-GMSSHExistingServices -WindowsUser 'gmssh' -ManagedAccount -ControllerAddress '10.20.30.40'|Out-Null}catch{$blocked=$true}
        Assert $blocked ('Restricted new-account SSH policy accepted: '+$keyword)
    }
    $script:userOptions=@($safePolicy|Where-Object {$_ -notlike 'authenticationmethods *'})+@('authenticationmethods password publickey')
    [void](Get-GMSSHExistingServices -WindowsUser 'gmssh' -ManagedAccount -ControllerAddress '10.20.30.40')
    $script:userOptions=@($safePolicy)+@('denyusers gmssh')
    $policyQueries=$script:policyQueries
    [void](Get-GMSSHExistingServices -WindowsUser 'gmssh')
    Assert ($script:policyQueries -eq $policyQueries) 'Legacy external account named gmssh received new-account restrictions'
    $script:userOptions=$safePolicy;$script:gmsshPresent=$false
    $profile=Get-GMSSHExistingServices -WindowsUser 'Existing User'
    $space=Join-Path $fixture 'space dir';New-Item -ItemType Directory $space|Out-Null
    $literal=Join-Path $space 'sshd.exe';'fixture'|Set-Content $literal
    Assert ((Get-GMSSHExistingServicePath $literal 'sshd').binary -ceq $literal) 'Literal service path with spaces was not safely resolved'
    Assert ($profile.sshPort -eq 2222 -and $profile.accountSid -ceq $script:accountSid -and $profile.sshConfig -ceq $script:config -and $profile.sshHostPublicKey -ceq $public) 'Existing identity, custom port or config lost'
    $preflight=Join-Path $fixture 'preflight';New-Item -ItemType Directory -Path $preflight,(Join-Path $preflight 'installers')|Out-Null
    $manifest=@{rustdesk=@{sha256=('a'*64)}}
    foreach($name in @('openssh','vcredist')){
        $file=Join-Path $preflight ('installers/'+$name+'.exe');'fixture'|Set-Content $file
        $manifest[$name]=@{filename=$name+'.exe';sha256=(Get-FileHash $file).Hash.ToLowerInvariant()}
    }
    $manifest|ConvertTo-Json|Set-Content (Join-Path $preflight 'windows-installers.json') -Encoding UTF8
    'fixture'|Set-Content (Join-Path $preflight 'desktop-engine.zip')
    @{filename='desktop-engine.zip';sourceSha256=('a'*64);sha256=(Get-FileHash (Join-Path $preflight 'desktop-engine.zip')).Hash.ToLowerInvariant()}|ConvertTo-Json|Set-Content (Join-Path $preflight 'desktop-payload.json') -Encoding UTF8
    $oldOS=$env:OS
    try{
        $env:OS='Windows_NT'
        $plan=Get-GMSSHInstallPlan -SetupRoot $preflight -Dedicated $false -PreserveExisting $true -WindowsUser 'Existing User' -DataRoot (Join-Path $fixture 'new-data') -ProgramRoot (Join-Path $fixture 'new-program')
        Assert ($plan -ceq 'PreserveExisting') 'Preserved first-run plan was not selected'
        $managedPlan=@{SetupRoot=$preflight;Dedicated=$false;PreserveExisting=$true;WindowsUser='gmssh';CreateManagedAccount=$true;DataRoot=(Join-Path $fixture 'new-managed-data');ProgramRoot=(Join-Path $fixture 'new-managed-program')}
        $policyQueries=$script:policyQueries
        Assert ((Get-GMSSHInstallPlan @managedPlan) -ceq 'PreserveExisting') 'New gmssh service-only first-run plan was rejected'
        Assert ($script:policyQueries -eq $policyQueries) 'First-run preflight claimed an uncreated account'
        $script:firewallProfiles.Private=$false
        $blocked=$false;try{Get-GMSSHInstallPlan @managedPlan|Out-Null}catch{$blocked=$true}
        Assert $blocked 'Default new-account preflight accepted a disabled firewall profile'
        $managedPlan.PreserveFirewallState=$true;$managedPlan.FirewallControllerAddress='10.20.30.40'
        Assert ((Get-GMSSHInstallPlan @managedPlan) -ceq 'PreserveExisting') 'Explicit private-controller firewall preservation was rejected'
        $policy=Get-GMSSHNewPreservedFirewall '10.20.30.40'
        Assert ($policy.schema -eq 1 -and $policy.controllerAddress -ceq '10.20.30.40' -and $policy.profiles.Domain -is [bool] -and $policy.profiles.Domain -and -not $policy.profiles.Private -and $policy.profiles.Public) 'Firewall policy did not capture the actual three boolean profiles'
        foreach($address in @('','LocalSubnet','192.0.2.10','127.0.0.1','169.254.1.2','100.64.1.2','::1','010.20.30.40','10.1')){
            $managedPlan.FirewallControllerAddress=$address
            $blocked=$false;try{Get-GMSSHInstallPlan @managedPlan|Out-Null}catch{$blocked=$true}
            Assert $blocked ('Firewall exception accepted an unknown or non-private controller: '+$address)
        }
        $managedPlan.FirewallControllerAddress='10.20.30.40';$managedPlan.CreateManagedAccount=$false
        $blocked=$false;try{Get-GMSSHInstallPlan @managedPlan|Out-Null}catch{$blocked=$true}
        Assert $blocked 'External-account preserve mode accepted the firewall flag'
        $managedPlan.CreateManagedAccount=$true;$script:firewallProfiles.Private=$true
        $blocked=$false;try{Get-GMSSHInstallPlan @managedPlan|Out-Null}catch{$blocked=$true}
        Assert $blocked 'Redundant firewall exception was accepted when all profiles were enabled'
        $managedPlan.Remove('PreserveFirewallState');$managedPlan.Remove('FirewallControllerAddress')
        foreach($conflict in @('account','data','program','task','rule','port','dedicated','monitor','tray','mode','username')){
            switch($conflict){
                account{$script:gmsshPresent=$true}
                data{New-Item -ItemType Directory $managedPlan.DataRoot|Out-Null}
                program{New-Item -ItemType Directory $managedPlan.ProgramRoot|Out-Null}
                task{$script:taskConflict=$true}
                rule{$script:ruleConflict=$true}
                port{$script:portConflict=$true}
                dedicated{$managedPlan.Dedicated=$true}
                monitor{$managedPlan.MonitorOnly=$true}
                tray{$managedPlan.TrayOnly=$true}
                mode{$managedPlan.PreserveExisting=$false}
                username{$managedPlan.WindowsUser='Existing User'}
            }
            $blocked=$false;try{Get-GMSSHInstallPlan @managedPlan|Out-Null}catch{$blocked=$true}
            Assert $blocked ('New managed-account preflight accepted conflict: '+$conflict)
            $script:gmsshPresent=$false;$script:taskConflict=$false;$script:ruleConflict=$false;$script:portConflict=$false
            $managedPlan.Dedicated=$false;$managedPlan.PreserveExisting=$true;$managedPlan.WindowsUser='gmssh';$managedPlan.Remove('MonitorOnly');$managedPlan.Remove('TrayOnly')
            foreach($directory in @($managedPlan.DataRoot,$managedPlan.ProgramRoot)){if(Test-Path $directory){Remove-Item -LiteralPath $directory -Recurse -Force}}
        }
    }finally{$env:OS=$oldOS}
    $before=(Get-FileHash $script:config).Hash
    foreach($test in @('administrator','signature','listener','password','forward')){
        $oldOptions=$script:options
        switch($test){administrator{$script:administrator=$false};signature{$script:signature='NotSigned'};listener{$script:conflict=$true};password{$script:options=@($script:options|Where-Object{$_ -ne 'passwordauthentication yes'})};forward{$script:options=@($script:options|Where-Object{$_ -ne 'permitopen any'})}}
        $blocked=$false;try{Get-GMSSHExistingServices -WindowsUser 'Existing User'|Out-Null}catch{$blocked=$true}
        Assert $blocked ('Unsupported existing service accepted: '+$test)
        $script:signature='Valid';$script:conflict=$false;$script:options=$oldOptions;$script:administrator=$true
    }
    $state=@{computer=[Environment]::MachineName;username='Existing User';installationMode='preserve-existing';accountSid=$script:accountSid;trayUserSid='S-1-5-21-1-2-3-1001';unifiedPassword=$false}
    $path=Join-Path $dataRoot 'agent.json';$state|ConvertTo-Json|Set-Content $path -Encoding UTF8
    Assert ((Get-GMSSHConnectState $dataRoot).username -ceq 'Existing User') 'Preserved account rejected'
    $script:accountSid='S-1-5-21-1-2-3-9999'
    $blocked=$false;try{Get-GMSSHConnectState $dataRoot|Out-Null}catch{$blocked=$true}
    Assert $blocked 'Replaced existing account accepted'
    $script:accountSid=$state.accountSid
    $preserved=$true;$withConnectionCode=$true
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../gmssh_windows_bridge/gmssh-agent.ps1'),[ref]$tokens,[ref]$errors)
    Assert (-not $errors.Count) 'Tray source did not parse'
    $actions=@($ast.FindAll({param($node)$node -is [Management.Automation.Language.SwitchStatementAst] -and $node.Extent.Text.Contains('Start-Service RustDesk')},$true))
    Assert ($actions.Count -eq 1) 'Tray action dispatcher not found'
    $dispatch=[scriptblock]::Create($actions[0].Extent.Text)
    foreach($Action in @('Start','Stop')){. $dispatch}
    Assert ($script:connectStarts -eq 1 -and $script:connectStops -eq 1) 'Owned connect task not controlled'
    foreach($Action in @('Password','SSHPassword','IPv6Access')){
        $blocked=$false
        try{if($Action -eq 'IPv6Access'){Get-GMSSHIPv6AccessRules $root $dataRoot|Out-Null}else{. $dispatch}}catch{$blocked=$true}
        Assert $blocked ('Preserved credentials or original IPv6 rules were modifiable: '+$Action)
    }
    # Execute the production updater with fixture-owned task operations and files.
    . (Join-Path $PSScriptRoot '../gmssh_windows_bridge/setup-maintenance.ps1')
    $package=Join-Path $fixture 'package';New-Item -ItemType Directory $package|Out-Null
    foreach($name in @('gmssh-agent.ps1','setup-desktop.ps1','credential-dialog.ps1','setup-checks.ps1','setup-maintenance.ps1')){
        ('new-'+$name)|Set-Content (Join-Path $package $name)
        ('old-'+$name)|Set-Content (Join-Path $root $name)
    }
    'function Get-GMSSHExistingServices { param($WindowsUser); $script:profile }'|Set-Content (Join-Path $package 'setup-existing.ps1')
    $script:profile=$profile
    $state.engine=$profile.engine;$state.version='old';$state|ConvertTo-Json|Set-Content $path -Encoding UTF8
    $connection=@{username=$profile.username;sshBinary=$profile.sshBinary;sshConfig=$profile.sshConfig;sshPort=$profile.sshPort;sshHostPublicKey=$profile.sshHostPublicKey}
    $connection|ConvertTo-Json|Set-Content (Join-Path $dataRoot 'connection.json') -Encoding UTF8
    function Get-GMSSHInstallPlan{param($SetupRoot,$Dedicated,$DataRoot,$ProgramRoot);'Existing'}
    function Get-GMSSHReadiness{param($DataRoot,$ProgramRoot);@{readyToPair=$true}}
    function Register-GMSSHTrayTask{param($ProgramRoot,$TrayUserSid,[switch]$ValidateOnly);if($ValidateOnly){return $null};$script:connectStarts++}
    $updated=Update-GMSSHInstallation -SetupRoot $package -ProgramRoot $root -DataRoot $dataRoot -Version '0.4.0a33'
    Assert ($updated.version -ceq '0.4.0a33' -and (Get-Content (Join-Path $root 'gmssh-agent.ps1') -Raw).Trim() -ceq 'new-gmssh-agent.ps1') 'Preserved updater did not replace its own files'
    # Observe the actual dispatch without launching a process or a SYSTEM task.
    ${function:Get-GMSSHExistingSSHOptions}=$script:realSSHOptions
    $script:probeSid='S-1-5-21-1-2-3-1001';$script:sidReads=0;$script:systemCalls=0;$script:directCalls=0
    function Get-GMSSHSSHProbeSid{$script:sidReads++;$script:probeSid}
    function Invoke-GMSSHSystemSSHOptions{param($Binary,$Config,$WindowsUser,$ControllerAddress);$script:systemCalls++;'system-fixture'}
    function Invoke-GMSSHExistingSSHProcess{param($Binary,$Config,$WindowsUser,$ControllerAddress);$script:directCalls++;'direct-fixture'}
    Assert ((Get-GMSSHExistingSSHOptions $script:sshBinary $script:config gmssh '10.20.30.40') -ceq 'system-fixture') 'Administrator user context bypassed the SYSTEM adapter'
    $script:probeSid='S-1-5-18'
    Assert ((Get-GMSSHExistingSSHOptions $script:sshBinary $script:config gmssh '10.20.30.40') -ceq 'direct-fixture') 'SYSTEM context recursively scheduled another SYSTEM task'
    $sidReads=$script:sidReads;$script:probeSid='S-1-5-21-1-2-3-1001'
    Assert ((Get-GMSSHExistingSSHOptions $script:sshBinary $script:config) -ceq 'direct-fixture') 'Global SSH probe stopped using the original atomic process'
    Assert ($script:systemCalls -eq 1 -and $script:directCalls -eq 2 -and $script:sidReads -eq $sidReads) 'SSH probe routing queried identity or launched the wrong adapter'
    ${function:Invoke-GMSSHSystemSSHOptions}=$script:realSystemSSHOptions
    ${function:Invoke-GMSSHExistingSSHProcess}=$script:realSSHProcess
    # Execute the real adapter against real temporary request/result files, with
    # only task/process operations replaced by in-memory fixtures.
    function New-GMSSHSystemSSHProbeDirectory{param($Nonce,$Parent);$folder=Join-Path $Parent ('GMSSH-SSH-Policy-'+$Nonce);New-Item -ItemType Directory -Path $folder|Out-Null;[IO.File]::WriteAllText((Join-Path $folder '.nonce'),$Nonce);$folder}
    function New-ScheduledTaskAction{param($Execute,$Argument);[pscustomobject]@{Execute=$Execute;Arguments=$Argument}}
    function New-ScheduledTaskPrincipal{param($UserId,$LogonType,$RunLevel);[pscustomobject]@{UserId=$UserId;LogonType=$LogonType;RunLevel=$RunLevel}}
    function New-ScheduledTaskSettingsSet{param($MultipleInstances,$ExecutionTimeLimit,[switch]$AllowStartIfOnBatteries,[switch]$DontStopIfGoingOnBatteries);Assert ($ExecutionTimeLimit.TotalSeconds -eq 30) 'SYSTEM query extended its task lifetime';[pscustomobject]@{}}
    function Get-ScheduledTask{param($TaskName,$TaskPath,$ErrorAction);if($script:probeMode -ceq 'collision'){return [pscustomobject]@{TaskName=$TaskName}};if($script:probeTask -and $script:probeTask.TaskName -ceq $TaskName){$script:probeTask}}
    function Register-ScheduledTask{
        param($TaskName,$TaskPath,$Action,$Principal,$Settings,$Description,$ErrorAction)
        $script:probeRegisters++
        $script:probeTask=[pscustomobject]@{TaskName=$TaskName;Description=$Description;Actions=@($Action);Principal=$Principal;Triggers=@();State='Ready'}
        Assert ($Action.Arguments -match '-File "([^"\r\n]+)"$') 'Missing temporary runner path'
        $script:probeFolder=Split-Path $Matches[1]
        if($script:probeMode -ceq 'register-failure'){throw 'Synthetic uncertain registration'}
    }
    function Start-ScheduledTask{
        param($TaskName,$TaskPath,$ErrorAction)
        Assert ($TaskName -ceq $script:probeTask.TaskName -and $script:probeTask.Actions[0].Arguments -match '-ExecutionPolicy RemoteSigned -File "([^"\r\n]+)"$') 'SYSTEM task did not use the fixed RemoteSigned action'
        $runnerPath=$Matches[1];$script:probeFolder=Split-Path $runnerPath
        $tokens=$null;$errors=$null;[void][Management.Automation.Language.Parser]::ParseFile($runnerPath,[ref]$tokens,[ref]$errors)
        Assert (-not $errors.Count) 'Generated SYSTEM runner did not parse'
        $requestPath=Join-Path $script:probeFolder 'request.json'
        $request=Get-Content -LiteralPath $requestPath -Raw|ConvertFrom-Json
        Assert ($request.username -ceq 'gmssh' -and $request.binary -ceq $script:sshBinary -and $request.config -ceq $script:config -and $request.controllerAddress -ceq '10.20.30.40') 'SYSTEM task changed the read-only target context'
        Assert ($script:probeTask.Principal.UserId -ceq 'S-1-5-18' -and $script:probeTask.Actions[0].Execute -ieq (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe')) 'SYSTEM task used another principal or executable'
        if($script:probeMode -ceq 'timeout'){$script:probeTask.State='Running';return}
        if($script:probeMode -ceq 'task-identity'){$script:probeTask.Principal.UserId='BUILTIN\Users'}
        if($script:probeMode -ceq 'task-action'){$script:probeTask.Actions[0].Arguments+=' -Other'}
        if($script:probeMode -ceq 'task-nonce'){$script:probeTask.Description='foreign nonce'}
        $result=[ordered]@{schema=1;nonce=$request.nonce;requestHash=(Get-FileHash $requestPath).Hash.ToLowerInvariant();sourcePath=$request.sourcePath;sourceHash=$request.sourceHash;
            runnerHash=(Get-FileHash (Join-Path $script:probeFolder 'run.ps1')).Hash.ToLowerInvariant();binary=$request.binary;config=$request.config;username=$request.username;controllerAddress=$request.controllerAddress;runAsSid='S-1-5-18';cliExitCode=0;options=@('port 2222','passwordauthentication yes')}
        switch($script:probeMode){
            result-nonce{$result.nonce='f'*32}
            result-source{$result.sourceHash='f'*64}
            result-identity{$result.runAsSid='S-1-5-21-1-2-3-1001'}
            result-context{$result.username='Original User'}
            result-exit{$result.cliExitCode=1}
            result-type{$result.cliExitCode='0'}
            result-options{$result.options=@(5)}
            copy-changed{Add-Content -LiteralPath (Join-Path $script:probeFolder 'module.ps1') -Value '# changed fixture'}
        }
        $resultPath=Join-Path $script:probeFolder 'result.json'
        if($script:probeMode -ceq 'result-json'){'{broken'|Set-Content -LiteralPath $resultPath}
        elseif($script:probeMode -ceq 'result-oversize'){[IO.File]::WriteAllText($resultPath,('x'*786433))}
        else{$result|ConvertTo-Json -Depth 4 -Compress|Set-Content -LiteralPath $resultPath -Encoding UTF8}
    }
    function Get-ScheduledTaskInfo{param($TaskName,$TaskPath,$ErrorAction);[pscustomobject]@{LastRunTime=[DateTime]::Now;LastTaskResult=$(if($script:probeMode -ceq 'task-exit'){1}else{0})}}
    function Stop-ScheduledTask{param($TaskName,$TaskPath,$ErrorAction);Assert ($TaskName -ceq $script:probeTask.TaskName) 'Stopped another task';$script:probeStops++;$script:probeTask.State='Ready'}
    function Unregister-ScheduledTask{param($TaskName,$TaskPath,$Confirm,$ErrorAction);Assert ($TaskName -ceq $script:probeTask.TaskName) 'Deleted another task';$script:probeDeletes++;$script:probeTask=$null}
    function Complete-GMSSHSystemSSHProbeProcesses{param($Folder,$Nonce,$Binary,$CLIArguments,$PowerShell,$TaskArguments,[switch]$StopChild,[switch]$RequireRecords);$script:processWaits++;if($RequireRecords -and $script:probeMode -ceq 'missing-process-record'){throw 'Synthetic missing PID receipt'}}
    foreach($case in @('success','collision','register-failure','task-identity','task-action','task-nonce','timeout','task-exit','result-nonce','result-source','result-identity','result-context','result-exit','result-type','result-options','result-json','result-oversize','copy-changed','missing-process-record')){
        $script:probeMode=$case;$script:probeTask=$null;$script:probeFolder=$null;$script:probeRegisters=0;$script:probeStops=0;$script:probeDeletes=0;$script:processWaits=0
        $caught=$null;$output=$null
        try{$output=@(Invoke-GMSSHSystemSSHOptions $script:sshBinary $script:config gmssh '10.20.30.40' -TimeoutSeconds 1 -WorkingParent $fixture)}catch{$caught=$_.Exception}
        if($case -ceq 'success'){Assert (-not $caught -and $output -contains 'port 2222' -and $script:probeDeletes -eq 1 -and -not (Test-Path $script:probeFolder) -and $script:processWaits -eq 1) ('Valid SYSTEM query fixture failed: '+$caught.Message)}
        else{
            Assert ([bool]$caught -and -not $output) ('Untrusted SYSTEM query fixture was accepted: '+$case)
            if($case -ceq 'collision'){Assert ($script:probeRegisters -eq 0 -and $script:probeDeletes -eq 0 -and $script:probeStops -eq 0) 'A colliding task was overwritten or controlled'}
            elseif($case -in @('task-identity','task-action','task-nonce')){Assert ($script:probeDeletes -eq 0 -and $script:probeStops -eq 0 -and (Test-Path $script:probeFolder)) 'Changed task identity was controlled or its directory discarded'}
            else{Assert ($script:probeDeletes -eq 1 -and -not (Test-Path $script:probeFolder)) ('Owned failed query was not reclaimed: '+$case)}
            if($case -ceq 'timeout'){Assert ($script:probeStops -eq 1 -and $script:processWaits -eq 1) 'Timed-out task or its owned process wait was skipped'}
        }
    }
    # The process reclamation helper must never kill an old service PID.
    ${function:Complete-GMSSHSystemSSHProbeProcesses}=$script:realProbeProcesses
    $processRoot=Join-Path $fixture 'process-receipts';New-Item -ItemType Directory -Path $processRoot|Out-Null
    $nonce='a'*32;$ticks=[DateTime]::UtcNow.Ticks;$workerId=48001;$childId=48002
    @{nonce=$nonce;pid=$workerId;startTicks=$ticks}|ConvertTo-Json|Set-Content (Join-Path $processRoot 'worker.json')
    @{nonce=$nonce;pid=$childId;parentPid=$workerId;startTicks=$ticks}|ConvertTo-Json|Set-Content (Join-Path $processRoot 'child.json')
    $script:killed=@();$script:wrongParent=$false
    $script:processPowerShell=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe';$script:processTaskArgs='-NoProfile -File "synthetic-worker.ps1"'
    $script:processCLIArgs=Get-GMSSHExistingSSHArguments $script:config gmssh '10.20.30.40'
    function Get-Process{
        param($Id,$ErrorAction)
        Assert ($Id -in @(48001,48002)) 'An original service PID was queried for reclamation'
        $process=[pscustomobject]@{Id=$Id;Path=$(if($Id -eq 48001){$script:processPowerShell}else{$script:sshBinary});StartTime=[DateTime]::new($ticks,[DateTimeKind]::Utc);HasExited=$false}
        $process|Add-Member ScriptMethod Kill {$script:killed+=,$this.Id;$this.HasExited=$true}
        $process|Add-Member ScriptMethod WaitForExit {param($Milliseconds);$this.HasExited=$true;return $true}
        $process|Add-Member ScriptMethod Dispose {}
        $process
    }
    function Get-CimInstance{
        param($ClassName,$Filter,$ErrorAction)
        Assert ($ClassName -ceq 'Win32_Process') 'Unexpected system query during process reclamation'
        $id=[int]($Filter -replace '^ProcessId=','')
        $binary=if($id -eq 48001){$script:processPowerShell}else{$script:sshBinary}
        $arguments=if($id -eq 48001){$script:processTaskArgs}else{$script:processCLIArgs}
        [pscustomobject]@{CommandLine=('"'+$binary+'" '+$arguments);ParentProcessId=$(if($script:wrongParent){999}else{48001})}
    }
    Complete-GMSSHSystemSSHProbeProcesses $processRoot $nonce $script:sshBinary $script:processCLIArgs $script:processPowerShell $script:processTaskArgs -StopChild -RequireRecords
    Assert ($script:killed.Count -eq 1 -and $script:killed[0] -eq $childId) 'Reclamation killed something beyond this exact read-only child'
    $script:killed=@();$script:wrongParent=$true;$blocked=$false
    try{Complete-GMSSHSystemSSHProbeProcesses $processRoot $nonce $script:sshBinary $script:processCLIArgs $script:processPowerShell $script:processTaskArgs -StopChild}catch{$blocked=$true}
    Assert ($blocked -and $script:killed.Count -eq 0) 'Unrelated process parent was accepted for termination'
    Assert ($script:mutations -eq 0 -and (Get-FileHash $script:config).Hash -ceq $before) 'Original service, account or config changed'
    'PASS: preserved preflight/firewall/SID/SSH policy guards, administrator/SYSTEM/direct dispatch, nonce/source/context-bound SYSTEM adapter, task collision/identity/result/timeout guards, owned PID reclamation and original-service protection; fixtures only, no real tasks or users.'
}finally{if(Test-Path $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}}
