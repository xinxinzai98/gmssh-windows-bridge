#requires -Version 5.1
# Transient, default-off supervisor. It only operates on explicitly isolated
# copies. Probe processes never start a listener, AI worker, or device session.
function Assert-GMSSHNativePath([string]$Path,[switch]$Directory) {
    if(-not [IO.Path]::IsPathRooted($Path) -or $Path -match '["\x00-\x1f]' -or $Path.EndsWith('\')){throw 'UPDATE_PATH_INVALID'}
    $item=Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if(($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.PSIsContainer -ne [bool]$Directory){throw 'UPDATE_PATH_INVALID'}
    $parent=if($Directory){$item.Parent}else{$item.Directory}
    while($parent){if($parent.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'UPDATE_PATH_INVALID'};$parent=$parent.Parent}
    return $item
}
function Read-GMSSHNativeRecord([string]$Path) {
    $item=Assert-GMSSHNativePath $Path
    if($item.Length -gt 131072){throw 'UPDATE_RECORD_INVALID'}
    $result=[IO.File]::ReadAllText($Path) | ConvertFrom-Json
    if(-not $result){throw 'UPDATE_RECORD_INVALID'}
    return $result
}
function Save-GMSSHNativeRecord([string]$Path,$Value) {
    $null=Assert-GMSSHNativePath (Split-Path $Path) -Directory
    if(Test-Path -LiteralPath $Path){$null=Assert-GMSSHNativePath $Path}
    $temporary=$Path+'.'+[Guid]::NewGuid().ToString('N')+'.tmp'
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes(($Value | ConvertTo-Json -Depth 12 -Compress))
    $file=[IO.File]::Open($temporary,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try{$file.Write($bytes,0,$bytes.Length);$file.Flush($true)}finally{$file.Dispose()}
    if([Environment]::OSVersion.Platform -eq 'Win32NT'){
        if(-not ('GMSSHNativeAtomic' -as [type])){
            Add-Type -TypeDefinition 'using System;using System.Runtime.InteropServices;public static class GMSSHNativeAtomic{[DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)]public static extern bool MoveFileEx(string source,string target,int flags);}'
        }
        if(-not [GMSSHNativeAtomic]::MoveFileEx($temporary,$Path,9)){throw 'UPDATE_FENCE_WRITE_FAILED'}
    }elseif(Test-Path -LiteralPath $Path){[IO.File]::Replace($temporary,$Path,[NullString]::Value)}else{[IO.File]::Move($temporary,$Path)}
}
function New-GMSSHNativeSupervisor([string]$Root) {
    $directory=Assert-GMSSHNativePath $Root -Directory
    $Root=$directory.FullName
    $marker=Join-Path $Root 'native-isolation-kind';$null=Assert-GMSSHNativePath $marker
    if([IO.File]::ReadAllText($marker) -cne "gmssh-native-isolation-v1`n"){throw 'UPDATE_ISOLATION_REQUIRED'}
    # Never adopt real credentials or a service installation as a fixture.
    foreach($name in @('agent.json','connection.json','private')){if(Test-Path -LiteralPath (Join-Path $Root $name)){throw 'UPDATE_ISOLATION_REQUIRED'}}
    $installed=Read-GMSSHNativeRecord (Join-Path $Root 'installed.json')
    if($installed.schema -ne 1 -or $installed.platform -cne 'windows-amd64' -or $installed.component -cnotin @('windows-ui','windows-core')){throw 'UPDATE_INCOMPATIBLE'}
    [pscustomobject]@{root=$Root;component=$installed.component;recordPath=(Join-Path $Root 'native-state.json');record=$null;process=$null;healthy=$false}
}
function Assert-GMSSHNativeFiles($Runtime) {
    $installed=Read-GMSSHNativeRecord (Join-Path $Runtime.root 'installed.json')
    $expected=if($Runtime.component -ceq 'windows-ui'){@('gmssh-agent.ps1','controller-panel.ps1')}else{@('gmssh-connect.exe','connect-payload.json')}
    if($installed.component -cne $Runtime.component -or @($installed.files).Count -ne 2){throw 'UPDATE_INCOMPATIBLE'}
    foreach($name in $expected){
        $spec=@($installed.files | Where-Object {$_.path -ceq $name})
        $file=Join-Path $Runtime.root $name;$item=Assert-GMSSHNativePath $file
        if($spec.Count -ne 1 -or $spec[0].size -ne $item.Length -or $spec[0].sha256 -cnotmatch '^[a-f0-9]{64}$' -or (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant() -cne $spec[0].sha256){throw 'UPDATE_PACKAGE_CHANGED'}
    }
    return $installed
}
function Get-GMSSHNativeRecord($Runtime) {
    $record=Read-GMSSHNativeRecord $Runtime.recordPath
    $raw=[IO.File]::ReadAllText($Runtime.recordPath)
    if(@($record.psobject.Properties).Count -ne 8){throw 'UPDATE_RECORD_INVALID'}
    foreach($property in $record.psobject.Properties){if($property.Name -cnotin @('schema','token','component','root','closed','pid','startTicks','image')){throw 'UPDATE_RECORD_INVALID'}}
    foreach($name in @('schema','token','component','root','closed','pid','startTicks','image')){
        if([regex]::Matches($raw,('"'+$name+'"\s*:')).Count -ne 1){throw 'UPDATE_RECORD_INVALID'}
    }
    if($record.schema -ne 1 -or $record.token -cnotmatch '^[a-f0-9]{32}$' -or $record.component -cne $Runtime.component -or $record.root -cne $Runtime.root -or $record.closed -isnot [bool]){throw 'UPDATE_RECORD_INVALID'}
    return $record
}
function Stop-GMSSHNativeOwnedProcess($Runtime) {
    $record=Get-GMSSHNativeRecord $Runtime
    $process=$Runtime.process
    if(-not $process -and $record.pid -gt 0){
        try{$process=[Diagnostics.Process]::GetProcessById([int]$record.pid)}catch [ArgumentException]{return}
        if($process.HasExited){$process.Dispose();return}
        # A recovered supervisor must check both PID birth time and executable
        # using the opened process handle. A recycled PID is never signalled.
        if($process.StartTime.ToUniversalTime().Ticks.ToString() -cne [string]$record.startTicks -or $process.MainModule.FileName -cne [string]$record.image){$process.Dispose();throw 'UPDATE_PROCESS_IDENTITY_CHANGED'}
        if([Environment]::OSVersion.Platform -eq 'Win32NT' -and $Runtime.component -ceq 'windows-ui'){
            $command=(Get-CimInstance Win32_Process -Filter ('ProcessId = '+$record.pid)).CommandLine
            if(-not $command -or -not $command.Contains('"'+(Join-Path $Runtime.root 'gmssh-agent.ps1')+'"') -or -not $command.Contains($record.token)){$process.Dispose();throw 'UPDATE_PROCESS_IDENTITY_CHANGED'}
        }
    }
    if(-not $process){return}
    try{
        if(-not $process.HasExited){
            if($Runtime.process){$process.StandardInput.Close()}
            if(-not $process.WaitForExit(5000)){$process.Kill();if(-not $process.WaitForExit(5000)){throw 'UPDATE_STOP_FAILED'}}
        }
    }finally{$process.Dispose();$Runtime.process=$null;$Runtime.healthy=$false}
}
function Start-GMSSHNativeProbe($Runtime,[string]$Version) {
    $record=Get-GMSSHNativeRecord $Runtime
    if(-not $record.closed){throw 'UPDATE_FENCE_REQUIRED'}
    $installed=Assert-GMSSHNativeFiles $Runtime
    if($installed.version -cne $Version -or $Version -cnotmatch '^[0-9A-Za-z][0-9A-Za-z.+-]{0,63}$'){throw 'UPDATE_VERSION_CHANGED'}
    if($Runtime.process -and -not $Runtime.process.HasExited){throw 'UPDATE_BUSY'}
    $receipt=Join-Path $Runtime.root ('native-health-'+$record.token+'.json')
    if(Test-Path -LiteralPath $receipt){$null=Assert-GMSSHNativePath $receipt;[IO.File]::Delete($receipt)}
    $start=New-Object Diagnostics.ProcessStartInfo
    if($Runtime.component -ceq 'windows-ui'){
        if([Environment]::OSVersion.Platform -ne 'Win32NT'){throw 'UPDATE_NATIVE_WINDOWS_REQUIRED'}
        $start.FileName=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
        $start.Arguments='-NoLogo -NoProfile -NonInteractive -STA -File "'+(Join-Path $Runtime.root 'gmssh-agent.ps1')+'" -IsolatedRoot "'+$Runtime.root+'" -MaintenanceProbe '+$record.token
    }else{
        $start.FileName=Join-Path $Runtime.root 'gmssh-connect.exe'
        $start.Arguments='maintenance-probe --state "'+$Runtime.root+'" --probe-token '+$record.token
    }
    $start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.WorkingDirectory=$Runtime.root
    $start.RedirectStandardInput=$start.RedirectStandardOutput=$start.RedirectStandardError=$true
    $process=New-Object Diagnostics.Process;$process.StartInfo=$start
    try{
        if(-not $process.Start()){throw 'UPDATE_START_FAILED'}
        $Runtime.process=$process
        $null=$process.StandardOutput.ReadToEndAsync();$null=$process.StandardError.ReadToEndAsync()
        $record.pid=$process.Id;$record.startTicks=$process.StartTime.ToUniversalTime().Ticks.ToString();$record.image=$start.FileName
        Save-GMSSHNativeRecord $Runtime.recordPath $record
    }catch{if(-not $process.HasExited){$process.Kill()};$process.Dispose();$Runtime.process=$null;throw}
}
function Test-GMSSHNativeHealth($Runtime,[string]$Version) {
    $record=Get-GMSSHNativeRecord $Runtime
    if(-not $record.closed){throw 'UPDATE_FENCE_REQUIRED'}
    $installed=Assert-GMSSHNativeFiles $Runtime
    if($installed.version -cne $Version){throw 'UPDATE_VERSION_CHANGED'}
    $receipt=Join-Path $Runtime.root ('native-health-'+$record.token+'.json');$deadline=[DateTime]::UtcNow.AddSeconds(12)
    while(-not (Test-Path -LiteralPath $receipt)){
        if(-not $Runtime.process -or $Runtime.process.HasExited -or [DateTime]::UtcNow -ge $deadline){throw 'UPDATE_HEALTH_FAILED'}
        Start-Sleep -Milliseconds 25
    }
    $health=Read-GMSSHNativeRecord $receipt
    if(-not $Runtime.process -or $Runtime.process.HasExited -or $health.schema -ne 1 -or $health.token -cne $record.token -or $health.pid -ne $Runtime.process.Id -or $health.version -cne $Version -or $health.protocol -ne $installed.protocol -or $health.configSchema -ne $installed.configSchema -or $health.probeOnly -ne $true -or $health.networking -ne $false){throw 'UPDATE_HEALTH_FAILED'}
    $Runtime.healthy=$true
}
function Invoke-GMSSHNativeOperation($Runtime,$Request) {
    $operation=[string]$Request.operation
    if($operation -in @('acquire','stop','start','health') -and $Request.component -cne $Runtime.component){throw 'UPDATE_INCOMPATIBLE'}
    switch -CaseSensitive ($operation) {
        acquire {
            if(Test-Path -LiteralPath $Runtime.recordPath){$record=Get-GMSSHNativeRecord $Runtime;if($record.closed -and -not $Request.recovery){throw 'UPDATE_RECOVERY_REQUIRED'}}
            if(-not $record -or -not $record.closed){
                $record=[pscustomobject]@{schema=1;root=$Runtime.root;component=$Runtime.component;token=[Guid]::NewGuid().ToString('N');closed=$true;pid=0;startTicks='';image=''}
                Save-GMSSHNativeRecord $Runtime.recordPath $record
            }
            $Runtime.record=$record;return $record.token
        }
        fence { $record=Get-GMSSHNativeRecord $Runtime;if(-not $record.closed -or $record.token -cne $Request.lease){throw 'UPDATE_FENCE_REQUIRED'} }
        stop { Stop-GMSSHNativeOwnedProcess $Runtime }
        start { Start-GMSSHNativeProbe $Runtime $Request.version }
        health {
            # Worker/supervisor interruption may leave no owned child. Restart
            # only the confined probe, never replay an application operation.
            if(-not $Runtime.process){Stop-GMSSHNativeOwnedProcess $Runtime;Start-GMSSHNativeProbe $Runtime $Request.version}
            Test-GMSSHNativeHealth $Runtime $Request.version
        }
        release {
            $record=Get-GMSSHNativeRecord $Runtime
            if($record.token -cne $Request.lease -or -not $Runtime.healthy){throw 'UPDATE_FENCE_HELD'}
            Stop-GMSSHNativeOwnedProcess $Runtime
            $record.closed=$false;$record.pid=0;Save-GMSSHNativeRecord $Runtime.recordPath $record
        }
        default {throw 'UPDATE_PROTOCOL_INVALID'}
    }
    return ''
}
function Invoke-GMSSHNativeSwitch {
    param([string]$Root,[string]$Worker,[string]$WorkerSHA256,[string]$Policy,[string]$Cache,[switch]$Recover)
    $Runtime=New-GMSSHNativeSupervisor $Root
    $item=Assert-GMSSHNativePath $Worker
    if($item.Length -gt 67108864 -or $WorkerSHA256 -cnotmatch '^[a-f0-9]{64}$' -or (Get-FileHash -LiteralPath $Worker -Algorithm SHA256).Hash.ToLowerInvariant() -cne $WorkerSHA256){throw 'UPDATE_WORKER_UNTRUSTED'}
    $lockPath=Join-Path $Runtime.root '.native-supervisor.lock'
    if(Test-Path -LiteralPath $lockPath){$null=Assert-GMSSHNativePath $lockPath}
    $lock=[IO.File]::Open($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $process=$null
    try{
        $start=New-Object Diagnostics.ProcessStartInfo;$start.FileName=$Worker
        if($Recover){$start.Arguments='recover-development --target "'+$Runtime.root+'"'}
        else{
            $null=Assert-GMSSHNativePath $Policy;$null=Assert-GMSSHNativePath $Cache -Directory
            $start.Arguments='switch-development --target "'+$Runtime.root+'" --policy "'+$Policy+'" --cache "'+$Cache+'"'
        }
        $start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.RedirectStandardInput=$start.RedirectStandardOutput=$start.RedirectStandardError=$true
        $process=New-Object Diagnostics.Process;$process.StartInfo=$start
        if(-not $process.Start()){throw 'UPDATE_WORKER_FAILED'}
        $null=$process.StandardError.ReadToEndAsync();$last=0;$result=$null
        while($true){
            $read=$process.StandardOutput.ReadLineAsync()
            if(-not $read.Wait(35000)){throw 'UPDATE_WORKER_TIMEOUT'}
            $line=$read.Result;if($null -eq $line){break}
            if($line.Length -gt 131072){throw 'UPDATE_PROTOCOL_INVALID'}
            $request=$line | ConvertFrom-Json
            if($request.type -cne 'runtime'){$result=$request;continue}
            if($request.id -ne $last+1){throw 'UPDATE_PROTOCOL_INVALID'};$last=$request.id
            $reply=@{id=$last;ok=$true}
            try{$lease=Invoke-GMSSHNativeOperation $Runtime $request;if($lease){$reply.lease=$lease}}catch{$reply.ok=$false}
            $process.StandardInput.WriteLine(($reply | ConvertTo-Json -Compress));$process.StandardInput.Flush()
        }
        if(-not $process.WaitForExit(5000) -or $process.ExitCode -ne 0 -or -not $result){throw 'UPDATE_SWITCH_FAILED_RETAIN_RECOVERY_STATE'}
        return $result
    }finally{
        if($process){if(-not $process.HasExited){$process.Kill();$null=$process.WaitForExit(5000)};$process.Dispose()}
        # A failed switch keeps the durable fence. Only our own transient child
        # is stopped; no process-name kill, task registration or service edit.
        if($Runtime.process){try{Stop-GMSSHNativeOwnedProcess $Runtime}catch{}}
        $lock.Dispose()
    }
}
function Invoke-GMSSHUIProbe([string]$Root,[string]$Token) {
    if([Environment]::OSVersion.Platform -ne 'Win32NT'){throw 'UPDATE_NATIVE_WINDOWS_REQUIRED'}
    $runtime=New-GMSSHNativeSupervisor $Root;$record=Get-GMSSHNativeRecord $runtime
    if($runtime.component -cne 'windows-ui' -or -not $record.closed -or $record.token -cne $Token -or $Token -cnotmatch '^[a-f0-9]{32}$'){throw 'UPDATE_FENCE_REQUIRED'}
    $installed=Assert-GMSSHNativeFiles $runtime
    Add-Type -AssemblyName System.Windows.Forms
    . (Join-Path $Root 'controller-panel.ps1')
    $form=New-Object Windows.Forms.Form
    try{
        $null=$form.Handle
        $health=@{schema=1;token=$Token;pid=$PID;version=$installed.version;protocol=$installed.protocol;configSchema=$installed.configSchema;probeOnly=$true;networking=$false}
        Save-GMSSHNativeRecord (Join-Path $Root ('native-health-'+$Token+'.json')) $health
        $null=[Console]::In.ReadToEnd()
    }finally{$form.Dispose()}
}
