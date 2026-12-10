#requires -Version 5.1
# Attach to existing services without editing their config, credentials or state.
function ConvertTo-GMSSHPrivateControllerIPv4([string]$Address) {
    $parsed=$null
    if($Address -cnotmatch '^(?:[0-9]{1,3}\.){3}[0-9]{1,3}$' -or -not [Net.IPAddress]::TryParse($Address,[ref]$parsed) -or
        $parsed.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or $parsed.ToString() -cne $Address){throw '保留防火墙原状需要明确的控制端私网 IPv4，不能使用 LocalSubnet 或推测地址。'}
    $bytes=$parsed.GetAddressBytes()
    if(-not ($bytes[0] -eq 10 -or ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) -or
        ($bytes[0] -eq 192 -and $bytes[1] -eq 168))){throw '保留防火墙原状仅支持实际控制端的 RFC1918 私网 IPv4。'}
    $parsed.ToString()
}

function Get-GMSSHFirewallControllerAddress([string]$ControllerAddress,[string]$SSHControllerAddress='') {
    $candidate=if($env:SSH_CONNECTION){($env:SSH_CONNECTION -split '\s+')[0]}elseif($SSHControllerAddress){$SSHControllerAddress}else{$ControllerAddress}
    ConvertTo-GMSSHPrivateControllerIPv4 $candidate
}

function Get-GMSSHFirewallProfiles {
    $rows=@(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop)
    if($rows.Count -ne 3){throw '无法核对 Windows 防火墙的三个实际配置文件，本次未修改。'}
    $result=[ordered]@{}
    foreach($name in @('Domain','Private','Public')){
        $row=@($rows|Where-Object {$_.Name -ceq $name})
        if($row.Count -ne 1 -or [string]$row[0].Enabled -cnotin @('True','False')){throw 'Windows 防火墙配置文件名称或开关状态无法核对，本次未修改。'}
        $result[$name]=[string]$row[0].Enabled -ceq 'True'
    }
    [pscustomobject]$result
}

function Get-GMSSHNewPreservedFirewall([string]$ControllerAddress) {
    $address=ConvertTo-GMSSHPrivateControllerIPv4 $ControllerAddress
    $profiles=Get-GMSSHFirewallProfiles
    if($profiles.Domain -and $profiles.Private -and $profiles.Public){throw 'Windows 防火墙已全部启用，无需 PreserveFirewallState；请使用默认安全流程。'}
    [pscustomobject]@{schema=1;controllerAddress=$address;profiles=$profiles}
}

function Assert-GMSSHFirewallState($State=$null) {
    $record=[pscustomobject]$State
    $names=@($record.PSObject.Properties.Name)
    $hasPolicy=$names -icontains 'preservedFirewall'
    if($hasPolicy){
        $policy=[pscustomobject]$record.preservedFirewall
        $keys=@($policy.PSObject.Properties.Name)
        $profiles=[pscustomobject]$policy.profiles
        $profileNames=@($profiles.PSObject.Properties.Name)
        if($names -cnotcontains 'preservedFirewall' -or $keys.Count -ne 3 -or $keys -cnotcontains 'schema' -or
            $keys -cnotcontains 'controllerAddress' -or $keys -cnotcontains 'profiles' -or
            ($policy.schema -isnot [int] -and $policy.schema -isnot [long]) -or $policy.schema -ne 1 -or
            $profileNames.Count -ne 3 -or $profileNames -cnotcontains 'Domain' -or $profileNames -cnotcontains 'Private' -or $profileNames -cnotcontains 'Public' -or
            $record.installationMode -cne 'preserve-existing' -or $record.username -cne 'gmssh' -or $record.unifiedPassword -ne $false -or
            $record.managedAccountSid -cnotmatch '^S-1-5-21-[0-9]+-[0-9]+-[0-9]+-[0-9]+$' -or $record.accountSid -cne $record.managedAccountSid){
            throw '保留防火墙策略缺损或不属于本安装创建的 gmssh 账号，已停止接入。'
        }
        $address=ConvertTo-GMSSHPrivateControllerIPv4 $policy.controllerAddress
        if($record.managedSSHControllerAddress -cne $address){throw '保留防火墙策略与实际 SSH 控制端记录冲突，已停止接入。'}
        foreach($name in @('Domain','Private','Public')){if($profiles.$name -isnot [bool]){throw '保留防火墙策略必须记录三个真实布尔开关，已停止接入。'}}
        if($profiles.Domain -and $profiles.Private -and $profiles.Public){throw '防火墙全开记录不需要保留例外，已停止接入。'}
    }
    $current=Get-GMSSHFirewallProfiles
    if($hasPolicy){
        foreach($name in @('Domain','Private','Public')){if($current.$name -ne $profiles.$name){throw 'Windows 防火墙实际状态与保留记录不一致，已停止接入；本次不会切换配置文件。'}}
        $closed=@(@('Domain','Private','Public')|Where-Object {-not $current.$_}) -join ', '
        return [pscustomobject]@{profiles=$current;preserved=$true;detail=('防火墙 '+$closed+' 仍关闭，保持原状；GMSSH 依靠控制端 '+$address+' 的应用来源限制、TLS 和独立授权；旧 SSH/桌面保护状态不由本程序保证')}
    }
    if(-not $current.Domain -or -not $current.Private -or -not $current.Public){throw 'Windows 防火墙未全部启用；默认安装与接入仍拒绝，本次未修改。'}
    [pscustomobject]@{profiles=$current;preserved=$false;detail='Windows 防火墙三个配置文件均已启用；原 SSH 与桌面规则保持不变'}
}

function Get-GMSSHExistingServicePath([string]$Command,[string]$Name) {
    $commandLine=[Environment]::ExpandEnvironmentVariables($Command).Trim()
    $config=$null
    if($Name -eq 'sshd') {
        if($commandLine -match '^"([^"\r\n]+)"(?:\s+-f\s+"([^"\r\n]+)")?\s*$') {
            $binary=$Matches[1];if($Matches[2]){$config=$Matches[2]}
        } elseif($commandLine -match '^([^"\r\n]+\.exe)\s*$') { $binary=$Matches[1] }
        else {throw '既有 SSH 服务参数暂不支持；请保留原服务并由管理员核对启动命令。'}
    } else {
        if($commandLine -notmatch '^"([^"\r\n]+)"\s+--service\s*$'){throw '既有桌面服务启动命令无法核对。'}
        $binary=$Matches[1]
    }
    if(-not [IO.Path]::IsPathRooted($binary) -or [IO.Path]::GetFileName($binary) -ine $(if($Name -eq 'sshd'){'sshd.exe'}else{'rustdesk.exe'}) -or
        -not (Test-Path -LiteralPath $binary -PathType Leaf) -or (Get-AuthenticodeSignature -LiteralPath $binary).Status -ne 'Valid') {
        throw '既有服务程序不存在或未通过签名检查。'
    }
    [pscustomobject]@{binary=[IO.Path]::GetFullPath($binary);config=$config;command=$commandLine}
}

function Get-GMSSHExistingSSHArguments([string]$Config,[string]$WindowsUser,[string]$ControllerAddress) {
    if($Config -match '["\x00-\x1f]'){throw '既有 SSH 配置路径无效。'}
    $arguments='-T -f "'+$Config+'"'
    if($WindowsUser){
        if($WindowsUser -cne 'gmssh'){throw '新增账号的 SSH 策略检查仅支持 gmssh。'}
        $context='user=gmssh'
        if($ControllerAddress){
            $address=$null
            if(-not [Net.IPAddress]::TryParse($ControllerAddress,[ref]$address)){throw 'SSH 策略检查需要真实控制端 IP 地址。'}
            $context+=',addr='+$address.ToString()
        }
        $arguments+=' -C "'+$context+'"'
    } elseif($ControllerAddress){throw 'SSH 策略检查缺少账号上下文。'}
    $arguments
}

function Get-GMSSHSSHProbeSid { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }

function Assert-GMSSHSSHProbeFile([string]$Path,[long]$MaximumLength=1048576) {
    if($Path -notmatch '^[A-Za-z]:\\' -or $Path -match '["\x00-\x1f]' -or -not (Test-Path -LiteralPath $Path -PathType Leaf)){throw 'SSH 策略查询文件不是可核对的本机绝对路径。'}
    $item=Get-Item -LiteralPath $Path -ErrorAction Stop
    if($item.Length -lt 1 -or $item.Length -gt $MaximumLength){throw 'SSH 策略查询文件长度无效。'}
    while($item){
        if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'SSH 策略查询路径含重解析点。'}
        $item=if($item.PSIsContainer){$item.Parent}else{$item.Directory}
    }
}

function New-GMSSHSystemSSHProbeDirectory([string]$Nonce,[string]$Parent=([Environment]::GetFolderPath('CommonApplicationData'))) {
    $folder=Join-Path $Parent ('GMSSH-SSH-Policy-'+$Nonce)
    if($Nonce -cnotmatch '^[a-f0-9]{32}$' -or (Test-Path -LiteralPath $folder)){throw '临时 SSH 策略目录发生冲突，本次未覆盖。'}
    $security=New-Object Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true,$false)
    foreach($sid in @('S-1-5-18','S-1-5-32-544')){
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($sid),'FullControl','ContainerInherit,ObjectInherit','None','Allow'))
    }
    [void][IO.Directory]::CreateDirectory($folder,$security)
    $acl=Get-Acl -LiteralPath $folder
    $rules=@($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]))
    if(-not $acl.AreAccessRulesProtected -or $rules.Count -ne 2 -or
        @($rules|Where-Object {$_.IdentityReference.Value -notin @('S-1-5-18','S-1-5-32-544') -or $_.AccessControlType -ne 'Allow' -or $_.FileSystemRights -ne 'FullControl'}).Count){throw '临时 SSH 策略目录权限未限定为 SYSTEM 与管理员。'}
    [IO.File]::WriteAllText((Join-Path $folder '.nonce'),$Nonce,[Text.UTF8Encoding]::new($false))
    $folder
}

function Assert-GMSSHSystemSSHProbeTask([string]$TaskName,[string]$Description,[string]$PowerShell,[string]$Arguments) {
    $task=Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction Stop
    $sid=[string]$task.Principal.UserId
    if($sid -cne 'S-1-5-18'){
        try{$sid=(New-Object Security.Principal.NTAccount($sid)).Translate([Security.Principal.SecurityIdentifier]).Value}catch{throw '临时 SSH 策略任务身份无法核对。'}
    }
    if($task.TaskName -cne $TaskName -or $task.Description -cne $Description -or $sid -cne 'S-1-5-18' -or
        $task.Principal.LogonType -ne 'ServiceAccount' -or $task.Principal.RunLevel -ne 'Highest' -or
        @($task.Actions).Count -ne 1 -or $task.Actions[0].Execute -ine $PowerShell -or $task.Actions[0].Arguments -cne $Arguments -or
        @($task.Triggers|Where-Object {$null -ne $_}).Count -ne 0){throw '临时 SSH 策略任务的 nonce、动作或 SYSTEM 归属已变化，未操作该任务。'}
    $task
}

function Complete-GMSSHSystemSSHProbeProcesses([string]$Folder,[string]$Nonce,[string]$Binary,[string]$CLIArguments,[string]$PowerShell,[string]$TaskArguments,[switch]$StopChild,[switch]$RequireRecords) {
    $worker=$null
    $workerPath=Join-Path $Folder 'worker.json'
    if(Test-Path -LiteralPath $workerPath){
        Assert-GMSSHSSHProbeFile $workerPath 4096
        $worker=[IO.File]::ReadAllText($workerPath,[Text.Encoding]::UTF8)|ConvertFrom-Json
        if($worker.nonce -cne $Nonce -or $worker.pid -lt 1 -or $worker.startTicks -lt 1){throw '临时 SSH 查询工作进程归属记录无效。'}
    }
    $unrecordedChild=$null
    if($worker -and $StopChild -and -not (Test-Path -LiteralPath (Join-Path $Folder 'child.json'))){
        # A cancellation between Start() and the atomic PID receipt must still reclaim only this read-only child.
        $children=@(Get-CimInstance Win32_Process -Filter ('ParentProcessId='+$worker.pid) -ErrorAction Stop|Where-Object {$_.ExecutablePath -ieq $Binary})
        if($children.Count -gt 1){throw '临时 SSH 查询出现多个同名子进程，未操作这些进程。'}
        if($children.Count -eq 1){
            $process=Get-Process -Id $children[0].ProcessId -ErrorAction Stop
            try{
                if($process.StartTime.ToUniversalTime().Ticks -lt $worker.startTicks){throw '临时 SSH 查询子进程的创建时间不匹配。'}
                $unrecordedChild=[pscustomobject]@{nonce=$Nonce;pid=$process.Id;parentPid=$worker.pid;startTicks=$process.StartTime.ToUniversalTime().Ticks}
            }finally{$process.Dispose()}
        }
    }
    foreach($name in @('child','worker')){
        $path=Join-Path $Folder ($name+'.json')
        if($name -ceq 'child' -and $unrecordedChild){$record=$unrecordedChild}else{
            if(-not (Test-Path -LiteralPath $path)){if($RequireRecords){throw '临时 SSH 查询缺少实际子进程归属记录。'};continue}
            Assert-GMSSHSSHProbeFile $path 4096
            $record=[IO.File]::ReadAllText($path,[Text.Encoding]::UTF8)|ConvertFrom-Json
        }
        if($record.nonce -cne $Nonce -or $record.pid -lt 1 -or $record.startTicks -lt 1){throw '临时 SSH 查询子进程归属记录无效。'}
        if($name -ceq 'child' -and (-not $worker -or $worker.nonce -cne $Nonce -or $record.parentPid -ne $worker.pid)){throw '临时 SSH 查询子进程父身份无法核对。'}
        $process=Get-Process -Id $record.pid -ErrorAction SilentlyContinue
        if(-not $process){continue}
        try{
            $expected=if($name -ceq 'worker'){$PowerShell}else{$Binary}
            $arguments=if($name -ceq 'worker'){$TaskArguments}else{$CLIArguments}
            $spec=Get-CimInstance Win32_Process -Filter ('ProcessId='+$record.pid) -ErrorAction Stop
            $command='^(?:"'+[regex]::Escape($expected)+'"|'+[regex]::Escape($expected)+')\s+'+[regex]::Escape($arguments)+'$'
            if($process.Path -ine $expected -or $process.StartTime.ToUniversalTime().Ticks -ne $record.startTicks -or
                -not $spec -or $spec.CommandLine -notmatch $command -or ($name -ceq 'child' -and $spec.ParentProcessId -ne $worker.pid)){
                throw '临时 SSH 查询进程身份已变化，未结束任何其他进程。'
            }
            if($name -ceq 'child' -and $StopChild -and -not $process.HasExited){$process.Kill()}
            if(-not $process.WaitForExit(3000)){throw '本轮 SSH 策略查询进程尚未退出，保留临时目录。'}
        }finally{$process.Dispose()}
    }
}

function Invoke-GMSSHExistingSSHProcess([string]$Binary,[string]$Config,[string]$WindowsUser,[string]$ControllerAddress,[string]$ProcessRecordPath,[string]$Nonce) {
    $start=New-Object Diagnostics.ProcessStartInfo
    $start.FileName=$Binary;$start.Arguments=Get-GMSSHExistingSSHArguments $Config $WindowsUser $ControllerAddress
    $start.UseShellExecute=$false;$start.CreateNoWindow=$true
    $start.RedirectStandardOutput=$start.RedirectStandardError=$true
    $process=New-Object Diagnostics.Process;$process.StartInfo=$start;$started=$false
    try {
        if(-not $process.Start()){throw '无法只读检查既有 SSH 配置。'}
        $started=$true
        if($ProcessRecordPath){
            $receipt=@{nonce=$Nonce;pid=$process.Id;parentPid=$PID;startTicks=$process.StartTime.ToUniversalTime().Ticks}|ConvertTo-Json -Compress
            [IO.File]::WriteAllText(($ProcessRecordPath+'.tmp'),$receipt,[Text.UTF8Encoding]::new($false))
            [IO.File]::Move(($ProcessRecordPath+'.tmp'),$ProcessRecordPath)
        }
        $stdout=$process.StandardOutput.ReadToEndAsync();$stderr=$process.StandardError.ReadToEndAsync()
        if(-not $process.WaitForExit(10000)){$process.Kill();[void]$process.WaitForExit(3000);throw '既有 SSH 配置检查超时，原服务未更改。'}
        $text=$stdout.GetAwaiter().GetResult();[void]$stderr.GetAwaiter().GetResult()
        if($process.ExitCode -ne 0 -or $text.Length -gt 131072){throw '既有 SSH 配置未通过只读检查，原服务未更改。'}
        $text -split '\r?\n'
    } finally {
        try{if($started -and -not $process.HasExited){$process.Kill();if(-not $process.WaitForExit(3000)){throw '本轮 SSH 查询子进程尚未退出，原服务未操作。'}}}
        finally{$process.Dispose()}
    }
}

function Invoke-GMSSHSystemSSHProbeWorker([string]$Folder,[string]$Nonce,[string]$RequestHash) {
    if((Get-GMSSHSSHProbeSid) -cne 'S-1-5-18'){throw 'SSH 用户上下文查询必须以 SYSTEM 身份执行。'}
    $request=[IO.File]::ReadAllText((Join-Path $Folder 'request.json'),[Text.Encoding]::UTF8)|ConvertFrom-Json
    if($request.nonce -cne $Nonce -or $request.username -cne 'gmssh'){throw 'SSH 策略查询请求归属无效。'}
    Assert-GMSSHSSHProbeFile $request.binary 33554432
    Assert-GMSSHSSHProbeFile $request.config
    $options=@(Invoke-GMSSHExistingSSHProcess $request.binary $request.config $request.username $request.controllerAddress (Join-Path $Folder 'child.json') $Nonce)
    $result=[ordered]@{schema=1;nonce=$Nonce;requestHash=$RequestHash;sourcePath=$request.sourcePath;
        sourceHash=(Get-FileHash -LiteralPath (Join-Path $Folder 'module.ps1') -Algorithm SHA256).Hash.ToLowerInvariant();
        runnerHash=(Get-FileHash -LiteralPath (Join-Path $Folder 'run.ps1') -Algorithm SHA256).Hash.ToLowerInvariant();
        binary=$request.binary;config=$request.config;username=$request.username;controllerAddress=$request.controllerAddress;
        runAsSid=(Get-GMSSHSSHProbeSid);cliExitCode=0;options=$options}
    $json=$result|ConvertTo-Json -Depth 4 -Compress
    if([Text.Encoding]::UTF8.GetByteCount($json) -gt 786432){throw 'SSH 策略查询结果超出限制。'}
    $temporary=Join-Path $Folder 'result.tmp'
    [IO.File]::WriteAllText($temporary,$json,[Text.UTF8Encoding]::new($false))
    [IO.File]::Move($temporary,(Join-Path $Folder 'result.json'))
}

function Invoke-GMSSHSystemSSHOptions([string]$Binary,[string]$Config,[string]$WindowsUser,[string]$ControllerAddress,[ValidateRange(1,30)][int]$TimeoutSeconds=30,
    [string]$WorkingParent=([Environment]::GetFolderPath('CommonApplicationData'))) {
    $cliArguments=Get-GMSSHExistingSSHArguments $Config $WindowsUser $ControllerAddress
    if($WindowsUser -cne 'gmssh'){throw '临时 SYSTEM 查询只允许 gmssh 用户上下文。'}
    Assert-GMSSHSSHProbeFile $Binary 33554432
    Assert-GMSSHSSHProbeFile $Config
    if([IO.Path]::GetFileName($Binary) -ine 'sshd.exe' -or (Get-AuthenticodeSignature -LiteralPath $Binary).Status -ne 'Valid'){throw '既有 SSH 程序未通过查询前核对。'}
    $service=Get-CimInstance Win32_Service -Filter "Name='sshd'" -ErrorAction Stop
    $servicePath=Get-GMSSHExistingServicePath ([string]$service.PathName) 'sshd'
    $serviceConfig=if($servicePath.config){$servicePath.config}else{Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'ssh\sshd_config'}
    if($service.StartName -notin @('LocalSystem','NT AUTHORITY\SYSTEM') -or $servicePath.binary -ine $Binary -or
        [IO.Path]::GetFullPath($serviceConfig) -ine [IO.Path]::GetFullPath($Config)){throw '临时 SYSTEM 查询与原 SSH 服务身份、程序或配置不一致。'}
    $ast=$MyInvocation.MyCommand.ScriptBlock.Ast
    while($ast.Parent){$ast=$ast.Parent}
    $sourcePath=[string]$ast.Extent.File
    Assert-GMSSHSSHProbeFile $sourcePath
    $sourceText=[IO.File]::ReadAllText($sourcePath,[Text.Encoding]::UTF8)
    if($sourceText.TrimStart([char]0xfeff).TrimEnd([char[]]"`r`n") -cne $ast.Extent.Text.TrimStart([char]0xfeff).TrimEnd([char[]]"`r`n")){throw 'SSH 策略模块物理源码与本轮执行源码不一致。'}
    $sourceHash=(Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash.ToLowerInvariant()
    $nonce=[Guid]::NewGuid().ToString('N');$taskName='GMSSH SSH Policy '+$nonce
    if(Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue){throw '临时 SSH 策略任务名已被占用，本次未覆盖。'}
    $folder=$null;$registrationAttempted=$false;$description='';$arguments='';$options=$null;$processesComplete=$false
    $powershell=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    try{
        $folder=Join-Path $WorkingParent ('GMSSH-SSH-Policy-'+$nonce)
        [void](New-GMSSHSystemSSHProbeDirectory $nonce $WorkingParent)
        [IO.File]::WriteAllBytes((Join-Path $folder 'module.ps1'),[IO.File]::ReadAllBytes($sourcePath))
        if((Get-FileHash -LiteralPath (Join-Path $folder 'module.ps1') -Algorithm SHA256).Hash.ToLowerInvariant() -cne $sourceHash){throw 'SSH 策略模块复制期间发生变化。'}
        $request=[ordered]@{schema=1;nonce=$nonce;sourcePath=$sourcePath;sourceHash=$sourceHash;binary=$Binary;config=$Config;username=$WindowsUser;controllerAddress=$ControllerAddress}
        [IO.File]::WriteAllText((Join-Path $folder 'request.json'),($request|ConvertTo-Json -Depth 3 -Compress),[Text.UTF8Encoding]::new($false))
        $requestHash=(Get-FileHash -LiteralPath (Join-Path $folder 'request.json') -Algorithm SHA256).Hash.ToLowerInvariant()
        $runner=@'
#requires -Version 5.1
$ErrorActionPreference='Stop'
try{
    if([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -cne 'S-1-5-18'){throw 'SYSTEM required'}
    $folder=$PSScriptRoot
    if([IO.File]::ReadAllText((Join-Path $folder '.nonce')) -cne '__NONCE__'){throw 'Owner mismatch'}
    $receipt=@{nonce='__NONCE__';pid=$PID;startTicks=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks}|ConvertTo-Json -Compress
    [IO.File]::WriteAllText((Join-Path $folder 'worker.tmp'),$receipt,[Text.UTF8Encoding]::new($false))
    [IO.File]::Move((Join-Path $folder 'worker.tmp'),(Join-Path $folder 'worker.json'))
    foreach($path in @('__SOURCE_PATH__',(Join-Path $folder 'module.ps1'),(Join-Path $folder 'request.json'))){
        $item=Get-Item -LiteralPath $path -ErrorAction Stop
        if($item.PSIsContainer -or $item.Length -lt 1 -or $item.Length -gt 1048576){throw 'Source length invalid'}
        while($item){if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Reparse rejected'};$item=if($item.PSIsContainer){$item.Parent}else{$item.Directory}}
        $expected=if([IO.Path]::GetFileName($path) -ceq 'request.json'){'__REQUEST_HASH__'}else{'__SOURCE_HASH__'}
        if((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() -cne $expected){throw 'Source changed'}
    }
    . (Join-Path $folder 'module.ps1')
    Invoke-GMSSHSystemSSHProbeWorker $folder '__NONCE__' '__REQUEST_HASH__'
    exit 0
}catch{exit 1}
'@
        $runner=$runner.Replace('__SOURCE_PATH__',$sourcePath.Replace("'","''")).Replace('__NONCE__',$nonce).Replace('__SOURCE_HASH__',$sourceHash).Replace('__REQUEST_HASH__',$requestHash)
        $runnerPath=Join-Path $folder 'run.ps1'
        [IO.File]::WriteAllText($runnerPath,$runner,[Text.UTF8Encoding]::new($true))
        Assert-GMSSHSSHProbeFile $runnerPath
        $runnerHash=(Get-FileHash -LiteralPath $runnerPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $arguments='-NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "'+$runnerPath+'"'
        $description='GMSSH read-only SSH policy '+$nonce+' '+$sourceHash+' '+$requestHash+' '+$runnerHash
        $action=New-ScheduledTaskAction -Execute $powershell -Argument $arguments
        $principal=New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
        $settings=New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::FromSeconds(30)) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        $registrationAttempted=$true
        Register-ScheduledTask -TaskName $taskName -TaskPath '\' -Action $action -Principal $principal -Settings $settings -Description $description -ErrorAction Stop|Out-Null
        [void](Assert-GMSSHSystemSSHProbeTask $taskName $description $powershell $arguments)
        $started=[DateTime]::Now
        Start-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
        $deadline=[DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
        while($true){
            $task=Assert-GMSSHSystemSSHProbeTask $taskName $description $powershell $arguments
            $info=Get-ScheduledTaskInfo -TaskName $taskName -TaskPath '\' -ErrorAction Stop
            if($task.State -notin @('Running','Queued') -and $info.LastRunTime -ge $started.AddSeconds(-2)){
                if($info.LastTaskResult -ne 0){throw '临时 SYSTEM SSH 策略查询失败，原服务未操作。'}
                break
            }
            if([DateTime]::UtcNow -ge $deadline){throw '临时 SYSTEM SSH 策略查询超时，原服务未操作。'}
            Start-Sleep -Milliseconds 100
        }
        $resultPath=Join-Path $folder 'result.json'
        foreach($pair in @(@($sourcePath,$sourceHash),@((Join-Path $folder 'module.ps1'),$sourceHash),@((Join-Path $folder 'request.json'),$requestHash),@($runnerPath,$runnerHash))){
            Assert-GMSSHSSHProbeFile $pair[0]
            if((Get-FileHash -LiteralPath $pair[0] -Algorithm SHA256).Hash.ToLowerInvariant() -cne $pair[1]){throw 'SSH 策略查询源码或请求在执行期间发生变化。'}
        }
        Assert-GMSSHSSHProbeFile $resultPath 786432
        $result=[IO.File]::ReadAllText($resultPath,[Text.Encoding]::UTF8)|ConvertFrom-Json
        $keys=@($result.PSObject.Properties.Name)
        if($keys.Count -ne 13 -or $keys -cnotcontains 'schema' -or $keys -cnotcontains 'cliExitCode' -or $keys -cnotcontains 'options' -or
            @('nonce','requestHash','sourcePath','sourceHash','runnerHash','binary','config','username','controllerAddress','runAsSid'|Where-Object {$keys -cnotcontains $_ -or $result.$_ -isnot [string]}).Count -or
            ($result.schema -isnot [int] -and $result.schema -isnot [long]) -or $result.schema -ne 1 -or
            ($result.cliExitCode -isnot [int] -and $result.cliExitCode -isnot [long]) -or
            $result.nonce -cne $nonce -or $result.requestHash -cne $requestHash -or
            $result.sourcePath -cne $sourcePath -or $result.sourceHash -cne $sourceHash -or $result.runnerHash -cne $runnerHash -or
            $result.binary -cne $Binary -or $result.config -cne $Config -or $result.username -cne $WindowsUser -or $result.controllerAddress -cne $ControllerAddress -or
            $result.runAsSid -cne 'S-1-5-18' -or $result.cliExitCode -ne 0 -or $result.options -isnot [array] -or
            @($result.options|Where-Object {$_ -isnot [string]}).Count -or -not @($result.options|Where-Object {$_.Length -gt 0}).Count -or
            ($result.options -join "`n").Length -gt 131072){throw '临时 SSH 策略结果未通过 nonce、来源、上下文或退出状态核对。'}
        Complete-GMSSHSystemSSHProbeProcesses $folder $nonce $Binary $cliArguments $powershell $arguments -RequireRecords
        $processesComplete=$true;$options=$result.options
    }finally{
        $cleanupFailed=$false
        if($registrationAttempted){
            try{
                $task=Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
                if($task){
                    $task=Assert-GMSSHSystemSSHProbeTask $taskName $description $powershell $arguments
                    if($task.State -in @('Running','Queued')){Stop-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop}
                }
                if(-not $processesComplete){Complete-GMSSHSystemSSHProbeProcesses $folder $nonce $Binary $cliArguments $powershell $arguments -StopChild}
                if($task){
                    [void](Assert-GMSSHSystemSSHProbeTask $taskName $description $powershell $arguments)
                    Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false -ErrorAction Stop
                }
            }catch{$cleanupFailed=$true}
        }
        if($folder -and -not $cleanupFailed){
            try{
                $marker=Join-Path $folder '.nonce';Assert-GMSSHSSHProbeFile $marker 32
                if([IO.File]::ReadAllText($marker) -cne $nonce -or @(@(Get-Item -LiteralPath $folder)+@(Get-ChildItem -LiteralPath $folder -Recurse -Force)|Where-Object {$_.Attributes -band [IO.FileAttributes]::ReparsePoint}).Count){throw 'Owner changed'}
                Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction Stop
            }catch{$cleanupFailed=$true}
        }
        if($cleanupFailed){throw '临时 SSH 策略任务或目录无法确认安全收口，请保留现场；原服务未操作。'}
    }
    $options
}

function Get-GMSSHExistingSSHOptions([string]$Binary,[string]$Config,[string]$WindowsUser,[string]$ControllerAddress) {
    [void](Get-GMSSHExistingSSHArguments $Config $WindowsUser $ControllerAddress)
    if($WindowsUser -and (Get-GMSSHSSHProbeSid) -cne 'S-1-5-18'){
        return Invoke-GMSSHSystemSSHOptions $Binary $Config $WindowsUser $ControllerAddress
    }
    Invoke-GMSSHExistingSSHProcess $Binary $Config $WindowsUser $ControllerAddress
}

function Assert-GMSSHExistingSSHAccess([string[]]$Options) {
    if($Options -notcontains 'passwordauthentication yes'){throw '既有 SSH 未允许密码认证；请使用原有方式管理，本次未放宽认证设置。'}
    if(-not @($Options|Where-Object {$_ -match '^subsystem sftp (?:sftp-server\.exe|internal-sftp|"?[^"\r\n]+[\\/]sftp-server\.exe"?)(?:\s|$)'}).Count){throw '既有 SSH 缺少可识别的 SFTP 子系统，本次未修改。'}
    $forward=@($Options|Where-Object {$_ -match '^allowtcpforwarding (yes|local)$'})
    $permit=@($Options|Where-Object {$_ -eq 'permitopen any' -or $_ -match '^permitopen (?:\S+ )*127\.0\.0\.1:21118(?: |$)'})
    if(-not $forward.Count -or -not $permit.Count -or $Options -contains 'disableforwarding yes'){throw '既有 SSH 不允许所需的本机桌面隧道，本次未放宽转发设置。'}
}

function Get-GMSSHExistingServices {
    param([string]$WindowsUser,[string]$SSHRoot=(Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'ssh'),
          [switch]$ServiceOnly,[string]$ControllerAddress,[switch]$ManagedAccount)
    if($ManagedAccount -and ($ServiceOnly -or $WindowsUser -cne 'gmssh')){throw '受控账号检查需要真实 gmssh 账号，不能使用服务预检代替。'}
    $account=$null
    if(-not $ServiceOnly){
        $account=Get-LocalUser -Name $WindowsUser -ErrorAction Stop
        if(-not $account.Enabled -or $account.SID.Value -notmatch '^S-1-[0-9]+(?:-[0-9]+){1,15}$' -or $account.Name -ine $WindowsUser){throw '所选本地账号未启用或身份无法核对。'}
        $administrators=Get-LocalGroup -SID 'S-1-5-32-544' -ErrorAction Stop
        if(-not @(Get-LocalGroupMember -Group $administrators.Name -ErrorAction Stop|Where-Object{$_.SID.Value -ceq $account.SID.Value}).Count){
            throw '独立文件通道以服务身份工作，保留模式仅支持本地管理员账号；本次不会提升原账号权限。'
        }
    }
    $paths=@{}
    foreach($name in @('sshd','RustDesk')) {
        $service=Get-Service $name -ErrorAction Stop
        if($service.Status -ne 'Running' -or $service.StartType -ne 'Automatic') {
            throw ('保留模式需要原 '+$name+' 服务已运行且自动启动；请在原服务中处理，本次未修改。')
        }
        $spec=Get-CimInstance Win32_Service -Filter ("Name='"+$name+"'") -ErrorAction Stop
        $paths[$name]=Get-GMSSHExistingServicePath ([string]$spec.PathName) $name
    }
    $config=$paths.sshd.config
    if(-not $config){$config=Join-Path $SSHRoot 'sshd_config'}
    if(-not [IO.Path]::IsPathRooted($config) -or -not (Test-Path -LiteralPath $config -PathType Leaf)){throw '无法读取既有 SSH 配置。'}
    $options=@(Get-GMSSHExistingSSHOptions $paths.sshd.binary $config)
    $ports=@($options|Where-Object {$_ -match '^port [0-9]+$'}|ForEach-Object {[int]($_.Substring(5))}|Select-Object -Unique)
    if($ports.Count -ne 1 -or $ports[0] -lt 1 -or $ports[0] -gt 65535){throw '保留模式暂时需要一个明确的既有 SSH 监听端口。'}
    Assert-GMSSHExistingSSHAccess $options
    $policyScope='service-only'
    if($ManagedAccount){
        $effective=@(Get-GMSSHExistingSSHOptions $paths.sshd.binary $config $WindowsUser $ControllerAddress)
        Assert-GMSSHExistingSSHAccess $effective
        # Do not guess how existing account/group patterns or restricted shells apply to a new account.
        if(@($effective|Where-Object {$_ -match '^(allowusers|denyusers|allowgroups|denygroups)\s+\S' -or
            ($_ -match '^forcecommand ' -and $_ -cne 'forcecommand none') -or
            ($_ -match '^chrootdirectory ' -and $_ -cne 'chrootdirectory none')}).Count){
            throw '既有 SSH 对 gmssh 设置了用户、组、强制命令或目录限制，无法安全确认兼容性；请由原管理员核对，本次未修改。'
        }
        $methods=@($effective|Where-Object {$_ -match '^authenticationmethods '})
        if($methods.Count -ne 1 -or ($methods[0] -cne 'authenticationmethods any' -and
            ($methods[0].Substring(22) -split '\s+') -cnotcontains 'password')){
            throw '既有 SSH 对 gmssh 要求额外认证方式，不能仅用新账号密码接入；本次未放宽认证设置。'
        }
        $policyScope=if($ControllerAddress){'user-and-controller-address'}else{'user-only; source-address and source-host Match rules require controller verification'}
        if(-not $ControllerAddress){Write-Warning '已检查 gmssh 用户上下文，但没有真实控制端 IP，尚未覆盖来源地址或主机名 Match 规则；仍需控制端真实 SSH 登录验收。'}
    } elseif(-not $ServiceOnly){$policyScope='legacy-account; controller login required'}
    foreach($item in @(@($ports[0],$paths.sshd.binary),@(21118,$paths.RustDesk.binary))) {
        $listeners=@(Get-NetTCPConnection -State Listen -LocalPort $item[0] -ErrorAction SilentlyContinue)
        $owned=@($listeners|Where-Object { try { (Get-Process -Id $_.OwningProcess -ErrorAction Stop).Path -ieq $item[1] } catch {$false} })
        if(-not $owned.Count){throw ('既有 TCP '+$item[0]+' 未由对应服务程序监听；请在原程序中处理，本次未修改。')}
    }
    $keys=@($options|Where-Object {$_ -match '^hostkey .+'}|ForEach-Object {$_.Substring(8).Trim('"')})
    $public=$null
    foreach($key in $keys) {
        $file=[Environment]::ExpandEnvironmentVariables($key.Replace('__PROGRAMDATA__',[Environment]::GetFolderPath('CommonApplicationData')))+'.pub'
        if(Test-Path -LiteralPath $file -PathType Leaf) {
            $candidate=[IO.File]::ReadAllText($file).Trim()
            if($candidate -match '^ssh-ed25519 [A-Za-z0-9+/=]+(?: .*)?$'){$public=$candidate;break}
        }
    }
    if(-not $public){throw '既有 SSH 缺少可读取的 Ed25519 公钥；本次不会生成或替换主机密钥。'}
    $blob=[Convert]::FromBase64String($public.Split(' ')[1])
    if($blob.Length -ne 51 -or [BitConverter]::ToString($blob,0,4) -cne '00-00-00-0B' -or
        [Text.Encoding]::ASCII.GetString($blob,4,11) -cne 'ssh-ed25519' -or [BitConverter]::ToString($blob,15,4) -cne '00-00-00-20'){throw '既有 Ed25519 公钥格式无效。'}
    $hash=[Security.Cryptography.SHA256]::Create()
    try {$fingerprint='SHA256:'+ [Convert]::ToBase64String($hash.ComputeHash($blob)).TrimEnd('=')}finally{$hash.Dispose()}
    [pscustomobject]@{username=$(if($account){$account.Name}else{$null});accountSid=$(if($account){$account.SID.Value}else{$null});sshPort=$ports[0];sshBinary=$paths.sshd.binary;
        sshConfig=[IO.Path]::GetFullPath($config);sshHostPublicKey=$public;sshHostFingerprint=$fingerprint;
        engine=$paths.RustDesk.binary;sshServiceCommand=$paths.sshd.command;desktopServiceCommand=$paths.RustDesk.command;
        sshPolicyScope=$policyScope;sshPolicyControllerAddress=$ControllerAddress}
}

function Save-GMSSHExistingConnection {
    param($Profile,[string]$DataRoot,[string]$ControllerAddress,[string]$SetupNonce='')
    if(-not $Profile.username -or -not $Profile.accountSid){throw '服务预检没有账号归属，不能保存为连接配置。'}
    if(Test-Path -LiteralPath $DataRoot){throw '保留接入需要新的 GMSSH 数据目录；发现已有目录，未覆盖。'}
    if($SetupNonce -and $SetupNonce -cnotmatch '^[a-f0-9]{32}$'){throw '安装事务标记无效。'}
    New-Item -ItemType Directory -Path $DataRoot | Out-Null
    if($SetupNonce){[IO.File]::WriteAllText((Join-Path $DataRoot '.gmssh-managed-setup'),$SetupNonce)}
    & (Join-Path ([Environment]::SystemDirectory) 'icacls.exe') $DataRoot /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
    if($LASTEXITCODE -ne 0){throw '无法保护新接入记录目录。'}
    $public=[ordered]@{schema=1;computer=[Environment]::MachineName;username=$Profile.username;addresses=@(Get-GMSSHAddresses);
        sshPort=$Profile.sshPort;controller=$ControllerAddress;sshHostPublicKey=$Profile.sshHostPublicKey;
        sshHostFingerprint=$Profile.sshHostFingerprint;sshBinary=$Profile.sshBinary;sshConfig=$Profile.sshConfig;
        sshStatus='Running';sshStartup='Automatic';desktopAuth='manual'}
    $public | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $DataRoot 'connection.json') -Encoding UTF8
}

function Get-GMSSHSetupAccountSid($Account) {
    if($Account.SID.Value){return [string]$Account.SID.Value}
    return [string]$Account.SID
}

function Remove-GMSSHCreatedSetupAccount($Account) {
    $sid=Get-GMSSHSetupAccountSid $Account
    if($Account.Name -cne 'gmssh' -or $sid -cnotmatch '^S-1-5-21-[0-9]+-[0-9]+-[0-9]+-[0-9]+$'){throw '新增账号的归属记录无效，未删除任何账号。'}
    $current=Get-LocalUser -Name gmssh -ErrorAction SilentlyContinue
    if(-not $current){return}
    if((Get-GMSSHSetupAccountSid $current) -cne $sid){throw 'gmssh 账号身份已变化，未删除同名账号。'}
    Remove-LocalUser -SID $sid -ErrorAction Stop
}

function New-GMSSHManagedSetupAccount([Security.SecureString]$Password) {
    if(-not $Password -or (Get-LocalUser -Name gmssh -ErrorAction SilentlyContinue)){throw '专用账号密码缺失或 gmssh 已存在，本次未覆盖。'}
    $created=New-LocalUser -Name gmssh -Password $Password -AccountNeverExpires -PasswordNeverExpires -Description 'GMSSH dedicated remote-management account'
    try {
        $sid=Get-GMSSHSetupAccountSid $created
        if($created.Name -cne 'gmssh' -or $sid -cnotmatch '^S-1-5-21-[0-9]+-[0-9]+-[0-9]+-[0-9]+$'){throw '新建账号返回的身份无效。'}
        $users=Get-LocalGroup -SID 'S-1-5-32-545'
        $admins=Get-LocalGroup -SID 'S-1-5-32-544'
        foreach($group in @($users,$admins)){
            if(-not @(Get-LocalGroupMember -Group $group.Name|Where-Object{(Get-GMSSHSetupAccountSid $_) -ceq $sid}).Count){
                Add-LocalGroupMember -Group $group.Name -Member $sid -ErrorAction Stop
            }
        }
        $actual=Get-LocalUser -Name gmssh -ErrorAction Stop
        if($actual.Name -cne 'gmssh' -or -not $actual.Enabled -or (Get-GMSSHSetupAccountSid $actual) -cne $sid -or
            -not @(Get-LocalGroupMember -Group $admins.Name|Where-Object{(Get-GMSSHSetupAccountSid $_) -ceq $sid}).Count){throw '新增专用账号的 SID 或管理员归属未确认。'}
        return $actual
    } catch {
        try{Remove-GMSSHCreatedSetupAccount $created}catch{throw '专用账号创建未完成且无法确认安全回收，请保留现场；原服务未操作。'}
        throw
    }
}

function Install-GMSSHManagedPreserved {
    param([string]$SetupRoot,[string]$ProgramRoot,[string]$DataRoot,[string]$ExpectedComputer,
          [string]$TrayUserSid,[string]$ControllerAddress='LocalSubnet',[string]$SSHControllerAddress='',
          [Security.SecureString]$AccountPassword,[Security.SecureString]$DesktopPassword,[switch]$PreserveFirewallState)
    if($ExpectedComputer -ine [Environment]::MachineName -or $TrayUserSid -cnotmatch '^S-1-[0-9]+(?:-[0-9]+){1,15}$' -or
        -not $AccountPassword -or $AccountPassword.Length -lt 8 -or $AccountPassword.Length -gt 1024 -or
        -not $DesktopPassword -or $DesktopPassword.Length -lt 1 -or $DesktopPassword.Length -gt 1024){throw '专用账号保留安装缺少目标、原托盘用户身份或明确凭据。'}
    if($PreserveFirewallState){$SSHControllerAddress=Get-GMSSHFirewallControllerAddress $ControllerAddress $SSHControllerAddress}
    $plan=Get-GMSSHInstallPlan -SetupRoot $SetupRoot -Dedicated:$false -MonitorOnly:$false -TrayOnly:$false -PreserveExisting:$true -WindowsUser gmssh -DataRoot $DataRoot -ProgramRoot $ProgramRoot -CreateManagedAccount:$true -PreserveFirewallState:([bool]$PreserveFirewallState) -FirewallControllerAddress $SSHControllerAddress
    if($plan -cne 'PreserveExisting'){throw '此入口只允许新的专用账号保留安装，不迁移或覆盖既有安装。'}
    $firewallPolicy=if($PreserveFirewallState){Get-GMSSHNewPreservedFirewall $SSHControllerAddress}else{$null}
    if(-not $PreserveFirewallState){[void](Assert-GMSSHFirewallState)}
    $version=(Get-Content -LiteralPath (Join-Path $SetupRoot 'setup-config.json') -Raw|ConvertFrom-Json).version
    if($version -cnotmatch '^[0-9A-Za-z][0-9A-Za-z.+-]{0,31}$'){throw '安装包版本无效。'}
    $items=@('gmssh-agent.ps1','controller-panel.ps1','update-runtime.ps1','update-native.ps1','collector.ps1','login.ps1','system-info.ps1','readonly-tools.ps1','ai-context.ps1','ai-desktop.ps1','setup-desktop.ps1','credential-dialog.ps1','setup-checks.ps1','setup-existing.ps1','setup-network.ps1','setup-maintenance.ps1','setup-connect.ps1','gmssh-connect.exe','connect-payload.json','setup-uninstall.ps1','uninstall-windows.ps1','windows-installers.json')
    foreach($item in $items){
        $path=Join-Path $SetupRoot $item
        if(-not (Test-Path -LiteralPath $path -PathType Leaf) -or ((Get-Item -LiteralPath $path).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw '安装包缺件或包含重解析点，本次尚未创建账号。'}
    }
    foreach($folder in @('brand','third-party-licenses')){
        $path=Join-Path $SetupRoot $folder
        if(-not (Test-Path -LiteralPath $path -PathType Container) -or @(@(Get-Item -LiteralPath $path)+@(Get-ChildItem -LiteralPath $path -Recurse -Force)|Where-Object{$_.Attributes -band [IO.FileAttributes]::ReparsePoint}).Count){throw '安装资源目录无效，本次尚未创建账号。'}
    }
    $nonce=[Guid]::NewGuid().ToString('N')
    $account=$null;$committed=$false
    try {
        $account=New-GMSSHManagedSetupAccount $AccountPassword
        $sid=Get-GMSSHSetupAccountSid $account
        $profile=Get-GMSSHExistingServices -WindowsUser gmssh -ManagedAccount -ControllerAddress $SSHControllerAddress
        if($profile.accountSid -cne $sid){throw '创建后的专用账号绑定未通过。'}
        Save-GMSSHExistingConnection -Profile $profile -DataRoot $DataRoot -ControllerAddress $ControllerAddress -SetupNonce $nonce
        if(Test-Path -LiteralPath $ProgramRoot){throw '程序目录在预检后已出现，本次未覆盖。'}
        New-Item -ItemType Directory -Path $ProgramRoot|Out-Null
        [IO.File]::WriteAllText((Join-Path $ProgramRoot '.gmssh-managed-setup'),$nonce)
        foreach($item in $items){Copy-Item -LiteralPath (Join-Path $SetupRoot $item) -Destination (Join-Path $ProgramRoot $item) -ErrorAction Stop}
        foreach($folder in @('brand','third-party-licenses')){Copy-Item -LiteralPath (Join-Path $SetupRoot $folder) -Destination $ProgramRoot -Recurse -ErrorAction Stop}
        $state=[ordered]@{schema=1;computer=$ExpectedComputer;username='gmssh';engine=$profile.engine;managedAccountSid=$sid;accountSid=$sid;accountRole='Administrator';unifiedPassword=$false;trayUserSid=$TrayUserSid;version=$version;installationMode='preserve-existing';managedSSHControllerAddress=$SSHControllerAddress}
        if($PreserveFirewallState){$state.preservedFirewall=$firewallPolicy}
        [void](Assert-GMSSHFirewallState ([pscustomobject]$state))
        $statePath=Join-Path $DataRoot 'agent.json'
        $temporary=$statePath+'.'+$nonce+'.tmp'
        try{$state|ConvertTo-Json -Depth 6|Set-Content -LiteralPath $temporary -Encoding UTF8;[IO.File]::Move($temporary,$statePath)}
        finally{if(Test-Path -LiteralPath $temporary){Remove-Item -LiteralPath $temporary}}
        $committed=$true
        foreach($path in @((Join-Path $ProgramRoot '.gmssh-managed-setup'),(Join-Path $DataRoot '.gmssh-managed-setup'))){
            if([IO.File]::ReadAllText($path) -cne $nonce){throw '安装提交后的目录标记不一致，请保留现场。'}
            Remove-Item -LiteralPath $path
        }
    } catch {
        if(-not $committed){
            $rollbackIncomplete=$false
            foreach($folder in @($ProgramRoot,$DataRoot)){
                $marker=Join-Path $folder '.gmssh-managed-setup'
                try{
                    if(Test-Path -LiteralPath $folder){
                        if((Test-Path -LiteralPath $marker) -and [IO.File]::ReadAllText($marker) -ceq $nonce){[IO.Directory]::Move($folder,($folder+'.failed-'+$nonce))}
                        else{$rollbackIncomplete=$true}
                    }
                }catch{$rollbackIncomplete=$true}
            }
            if($account){try{Remove-GMSSHCreatedSetupAccount $account}catch{$rollbackIncomplete=$true}}
            if($rollbackIncomplete){throw '专用账号安装未完成，部分本次目录或账号未能安全回收；请保留现场，原服务未操作。'}
        }
        throw
    }
    . (Join-Path $ProgramRoot 'setup-maintenance.ps1')
    . (Join-Path $ProgramRoot 'setup-uninstall.ps1')
    . (Join-Path $ProgramRoot 'setup-connect.ps1')
    $activationError=$null
    try{Enable-GMSSHExistingCredentials -ProgramRoot $ProgramRoot -DataRoot $DataRoot -WindowsPassword $AccountPassword -DesktopPassword $DesktopPassword -NoUI}
    catch{$activationError='GMSSH_CREDENTIAL_ACTIVATION_PENDING'}
    Register-GMSSHTrayTask -ProgramRoot $ProgramRoot -TrayUserSid $TrayUserSid|Out-Null
    Register-GMSSHUninstaller $ProgramRoot $version
    $readiness=Get-GMSSHReadiness -DataRoot $DataRoot -ProgramRoot $ProgramRoot
    $readiness|ConvertTo-Json -Depth 6|Set-Content -LiteralPath (Join-Path $DataRoot 'readiness.json') -Encoding UTF8
    [pscustomobject]@{installed=$true;version=$version;mode='preserve-existing';username='gmssh';accountCreated=$true;accountSid=$sid;trayUserSid=$TrayUserSid;activationComplete=(-not $activationError);activationError=$activationError;readyToPair=[bool]$readiness.readyToPair;originalServicesManaged=$false;sshPolicyScope=$profile.sshPolicyScope;sourceContextLimited=(-not [bool]$SSHControllerAddress)}
}
