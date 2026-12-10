#requires -Version 5.1
# Opt-in development preparation. No scheduler, trust material or feed is created.
function New-GMSSHUpdateRuntime($Configuration) {
    [pscustomobject]@{configuration=$Configuration;process=$null;output=$null;errorOutput=$null;started=[DateTime]::MinValue;fenced=$false;closed=$false;phase='not-configured';release='';code=''}
}
function Get-GMSSHPreparationErrorCode([string]$Text) {
    $known=@('UPDATE_INVALID','UPDATE_UNTRUSTED','UPDATE_INCOMPATIBLE','UPDATE_REPLAY','UPDATE_BUSY',
        'UPDATE_NOT_CONFIGURED','UPDATE_EXPIRED','UPDATE_RECOVERY_REQUIRED','UPDATE_CANCELLED','UPDATE_TIMEOUT','UPDATE_PREPARE_FAILED')
    if($Text -and [Text.Encoding]::UTF8.GetByteCount($Text) -le 128 -and $known -ccontains $Text.Trim()){return $Text.Trim()}
    return 'UPDATE_PREPARE_FAILED'
}
function Get-GMSSHUpdateRuntimeSnapshot($Runtime,$Editor,[bool]$ServiceBusy,$Core) {
    $sources=[ordered]@{}
    if($Core -and $Core.schema -eq 1 -and $Core.observedAt -ge ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()-10000) -and $Core.observedAt -le ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()+1000)){
        foreach($property in $Core.sources.psobject.Properties){$sources[$property.Name]=$property.Value}
    }
    foreach($name in @('terminal','transfer','backup','pairing','permissions','ai-command','ai-desktop','configuration','ui','external-sessions','experiment')){
        if(-not $sources.Contains($name)){$sources[$name]=[pscustomobject]@{known=$false;active=0}}
    }
    $draft=$false
    if($Editor){$draft=(Get-GMSSHControllerEditorState $Editor).dirty -or [bool]$Editor.shareCode -or (-not $Editor.selectedId -and [bool]$Editor.name)}
    $sources['permissions']=[pscustomobject]@{known=[bool]$Editor;active=[int]([bool]$Editor.busy -or $draft)}
    $sources['configuration']=[pscustomobject]@{known=$true;active=[int]$ServiceBusy}
    $sources['ui']=[pscustomobject]@{known=$true;active=[int]($ServiceBusy -or [bool]$Editor.busy)}
    # The desktop worker can still finish an operation after a broker timeout.
    # A zero broker count is therefore insufficient to stop its tray parent.
    $sources['ai-desktop']=[pscustomobject]@{known=$false;active=0}
    $blocked=@($sources.Keys | Where-Object {$sources[$_].known -ne $true -or $sources[$_].active -ne 0})
    [pscustomobject]@{automaticInstall=$false;canInstall=$false;canCancel=[bool]($Runtime.process -and -not $Runtime.closed -and $Runtime.phase -ne 'cancelling');sources=$sources;blocked=$blocked;phase=$Runtime.phase;release=$Runtime.release;code=$Runtime.code;fenced=$Runtime.fenced}
}
function Start-GMSSHUpdatePreparation($Runtime) {
    if($Runtime.closed -or $Runtime.fenced){throw 'UPDATE_DEFERRED'}
    if($Runtime.process){throw 'UPDATE_BUSY'}
    $config=$Runtime.configuration
    if(-not $config -or $config.enabled -isnot [bool] -or $config.enabled -ne $true){throw 'UPDATE_NOT_CONFIGURED'}
    foreach($key in @('worker','policy','cache')){
        if(-not [IO.Path]::IsPathRooted([string]$config.$key) -or [string]$config.$key -match '["\x00-\x1f]' -or ([string]$config.$key).EndsWith('\')){throw 'UPDATE_NOT_CONFIGURED'}
    }
    if([string]$config.manifestURL -notmatch '^https://[^"\\\s]+$' -or [string]$config.workerSHA256 -cnotmatch '^[a-f0-9]{64}$'){throw 'UPDATE_NOT_CONFIGURED'}
    $worker=Get-Item -LiteralPath $config.worker -ErrorAction Stop
    if($worker.PSIsContainer -or $worker.Length -gt 67108864 -or ($worker.Attributes -band [IO.FileAttributes]::ReparsePoint) -or (Get-FileHash -LiteralPath $config.worker -Algorithm SHA256).Hash.ToLowerInvariant() -cne $config.workerSHA256){throw 'UPDATE_UNTRUSTED'}
    $start=New-Object Diagnostics.ProcessStartInfo
    $start.FileName=$config.worker
    $start.Arguments='prepare --cache "'+$config.cache+'" --policy "'+$config.policy+'" --manifest-url "'+$config.manifestURL+'"'
    $start.UseShellExecute=$false;$start.CreateNoWindow=$true
    $start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
    $process=New-Object Diagnostics.Process;$process.StartInfo=$start
    try {
        if(-not $process.Start()){throw 'UPDATE_UNAVAILABLE'}
        $Runtime.process=$process;$Runtime.output=$process.StandardOutput.ReadToEndAsync()
        # Expose only an exact fixed worker code, never raw stderr.
        $Runtime.errorOutput=$process.StandardError.ReadToEndAsync()
        $Runtime.started=[DateTime]::UtcNow;$Runtime.phase='preparing';$Runtime.release='';$Runtime.code=''
    } catch {$process.Dispose();throw}
}
function Update-GMSSHPreparationStatus($Runtime) {
    $process=$Runtime.process
    if(-not $process){return}
    if(-not $process.HasExited){
        if(([DateTime]::UtcNow-$Runtime.started).TotalMinutes -gt 11){$Runtime.code='UPDATE_TIMEOUT';$process.Kill()}
        return
    }
    try {
        if($Runtime.phase -eq 'cancelling'){$Runtime.phase='cancelled';$Runtime.release='';$Runtime.code='UPDATE_CANCELLED';return}
        if($Runtime.code -eq 'UPDATE_TIMEOUT'){$Runtime.phase='failed';return}
        $body=$Runtime.output.GetAwaiter().GetResult()
        $errorText=if($Runtime.errorOutput){$Runtime.errorOutput.GetAwaiter().GetResult()}else{''}
        if($process.ExitCode -ne 0){
            $Runtime.code=Get-GMSSHPreparationErrorCode $errorText
            $Runtime.phase=if($Runtime.code -eq 'UPDATE_CANCELLED'){'cancelled'}else{'failed'}
            return
        }
        if([Text.Encoding]::UTF8.GetByteCount($body) -gt 65536 -or $errorText.Length -or -not $body.TrimStart().StartsWith('{')){throw 'UPDATE_INVALID'}
        $reply=$body | ConvertFrom-Json
        if($reply.phase -cne 'prepared' -or $reply.canInstall -isnot [bool] -or $reply.canInstall -ne $false -or
            $reply.release -isnot [string] -or $reply.release -cnotmatch '^[0-9A-Za-z][0-9A-Za-z.+-]{0,63}$' -or
            $reply.digest -isnot [string] -or $reply.digest -cnotmatch '^[a-f0-9]{64}$'){throw 'UPDATE_INVALID'}
        $Runtime.phase='prepared';$Runtime.release=$reply.release;$Runtime.code=''
    } catch {$Runtime.phase='failed';$Runtime.code='UPDATE_INVALID'}
    finally {$process.Dispose();$Runtime.process=$null;$Runtime.output=$null;$Runtime.errorOutput=$null}
}
function Stop-GMSSHUpdatePreparation($Runtime) {
    Update-GMSSHPreparationStatus $Runtime
    if(-not $Runtime.process -or $Runtime.closed){return $false}
    if($Runtime.phase -eq 'cancelling'){return $true}
    $Runtime.phase='cancelling'
    try{$Runtime.process.Kill()}catch{$Runtime.phase='preparing';throw 'UPDATE_CANCEL_FAILED'}
    return $true
}
function Close-GMSSHUpdateRuntime($Runtime) {
    $Runtime.closed=$true
    if($Runtime.process){try{if(-not $Runtime.process.HasExited){$Runtime.process.Kill()}}finally{$Runtime.process.Dispose();$Runtime.process=$null;$Runtime.output=$null;$Runtime.errorOutput=$null;$Runtime.phase='cancelled';$Runtime.code='UPDATE_CANCELLED'}}
}
