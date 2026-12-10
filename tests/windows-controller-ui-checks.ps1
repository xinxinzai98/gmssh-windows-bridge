#requires -Version 5.1
# Portable tests of production presentation state. No Windows services or credentials.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../gmssh_windows_bridge/controller-panel.ps1')
function Assert($value,[string]$message){if(-not $value){throw $message}}
$script:assertions=0
function Check($value,[string]$message){Assert $value $message;$script:assertions++}
$script:calls=[Collections.Generic.List[object]]::new()
$script:failRead=$false;$script:failWrite=$false
$script:items=@([pscustomobject]@{id='fixture-mac';name='测试 Mac';permissions=(Copy-GMSSHControllerPolicy @{view=$true})},[pscustomobject]@{id='fixture-files';name='资料读取';permissions=(Copy-GMSSHControllerPolicy @{files_read=$true})})
$script:sessions=@([pscustomobject]@{id='fixture-session';controllerId='fixture-mac';name='测试 Mac';kind='desktop';state='connected';address='192.0.2.10';started='2026-10-25T00:00:00Z'})
$request={param($value)
    $script:calls.Add($value)
    if($value.action -eq 'list'){
        if($script:failRead){throw 'Synthetic offline'}
        return [pscustomobject]@{controllers=$script:items;sessions=$script:sessions}
    }
    if($script:failWrite){throw 'Synthetic lost reply'}
    switch($value.action){
        grant{
            $script:items+=([pscustomobject]@{id='fixture-new';name=$value.name;permissions=$value.permissions})
            return [pscustomobject]@{id='fixture-new';code='synthetic-not-a-credential'}
        }
        permissions{$script:items | Where-Object {$_.id -ceq $value.id} | ForEach-Object {$_.permissions=$value.permissions}}
        revoke{$script:items=@($script:items | Where-Object {$_.id -cne $value.id})}
        disconnect{$script:sessions=@($script:sessions | Where-Object {$_.id -cne $value.id})}
    }
    [pscustomobject]@{updated=$true}
}
$yes={param($text)$true};$no={param($text)$false};$addresses={'192.0.2.22'}
$e=New-GMSSHControllerEditor $true
Check ($e.policy.view -and -not $e.policy.terminal -and -not $e.policy.input -and -not $e.policy.files) 'New default permissions broadened'
Check (-not (Get-GMSSHControllerEditorState $e).canCreate) 'Offline creation enabled'
Check (Invoke-GMSSHControllerRefresh $e $request) 'Initial read failed'
Check ($e.controllers.Count -eq 2 -and $e.policy.view -and -not $e.selectedId) 'Initial selection changed'
Check ((Get-GMSSHControllerPresence $e 'fixture-mac') -ceq '有活动通道') 'Active connection missing'
Check ((Get-GMSSHControllerPresence $e 'fixture-files') -ceq '暂无活动通道') 'Idle authorization mislabeled offline'
[void](Select-GMSSHController $e 'fixture-mac')
Check ((Get-GMSSHPermissionDescription $e 'terminal').Contains('未授权')) 'Terminal disabled reason missing'
Check (-not (Get-GMSSHControllerEditorState $e).canUpdate) 'Unchanged permission resubmit enabled'
$e.policy.terminal=$true
Check ((Get-GMSSHPermissionDescription $e 'terminal').Contains('待保存')) 'Draft presented as saved'
$before=$script:calls.Count
Check ((Invoke-GMSSHControllerEdit $e permissions $request $no $addresses) -eq 'cancelled') 'Cancel failed'
Check ($script:calls.Count -eq $before -and $e.policy.terminal -and -not $e.baseline.terminal) 'Cancel sent update or dropped draft'
# A modal confirmation pumps events; the second invocation must never issue a request.
$nested={param($text)
    Check ((Invoke-GMSSHControllerEdit $e permissions $request $yes $addresses) -eq 'ignored') 'Reentrant save was allowed'
    Check ($text.Contains('终端 / 命令执行') -and $text.Contains('关闭：')) 'Confirmation omitted concrete policy'
    return $true
}
Check ((Invoke-GMSSHControllerEdit $e permissions $request $nested $addresses) -eq 'applied') 'Save failed'
Check ($script:calls.Count -eq $before+1 -and $e.baseline.terminal) 'Save did not send exactly once'
Check ((Invoke-GMSSHControllerEdit $e permissions $request $yes $addresses) -eq 'ignored') 'Repeated unchanged save was sent'
Check (-not $script:calls[$script:calls.Count-1].permissions.power -and -not $script:calls[$script:calls.Count-1].permissions.files) 'Unselected permissions increased'
$e.policy.view=$false;$e.policy.input=$true
$before=$script:calls.Count
Check (-not (Get-GMSSHControllerEditorState $e).canUpdate) 'Invalid desktop combination accepted'
Check ((Invoke-GMSSHControllerEdit $e permissions $request $yes $addresses) -eq 'ignored' -and $script:calls.Count -eq $before) 'Invalid policy sent'
Check (-not $e.policy.view) 'Dependency silently enabled desktop view'
[void](Select-GMSSHController $e 'fixture-mac')
$e.policy.terminal=$false;$script:failRead=$true
Check (-not (Invoke-GMSSHControllerRefresh $e $request)) 'Offline read claimed success'
Check ($e.controllers.Count -eq 2 -and -not $e.policy.terminal -and $e.baseline.terminal) 'Failed read lost list or draft'
Check ((Get-GMSSHControllerPresence $e 'fixture-mac') -eq '状态未知') 'Stale session presented as online'
Check (-not (Get-GMSSHControllerEditorState $e).canUpdate -and -not (Get-GMSSHControllerEditorState $e).canRevoke) 'Offline mutations enabled'
$script:failRead=$false;[void](Invoke-GMSSHControllerRefresh $e $request)
Check ($e.policy.terminal -and -not (Get-GMSSHControllerEditorState $e).dirty) 'Explicit refresh did not load saved permissions'
$e.policy.terminal=$false;$script:failWrite=$true
Check ((Invoke-GMSSHControllerEdit $e permissions $request $yes $addresses) -eq 'uncertain') 'Lost reply not distinguished'
$before=$script:calls.Count
Check ((Invoke-GMSSHControllerEdit $e permissions $request $yes $addresses) -eq 'ignored' -and $script:calls.Count -eq $before) 'Uncertain update retried automatically'
$script:failWrite=$false;[void](Invoke-GMSSHControllerRefresh $e $request)
[void](Select-GMSSHController $e '')
$e.name='新的测试控制器'
$before=$script:calls.Count
Check ((Invoke-GMSSHControllerEdit $e grant $request $no $addresses) -eq 'cancelled' -and $script:calls.Count -eq $before) 'Cancelled create sent request'
Check ((Invoke-GMSSHControllerEdit $e grant $request $yes $addresses) -eq 'applied') 'Create failed'
Check ($e.selectedId -eq 'fixture-new' -and $e.shareCode -eq 'synthetic-not-a-credential') 'Creation result lost'
Check ((Invoke-GMSSHControllerEdit $e grant $request $yes $addresses) -eq 'ignored') 'Duplicate creation allowed'
[void](Invoke-GMSSHControllerRefresh $e $request)
Check ((Get-GMSSHControllerEditorState $e).canShare -and -not (Get-GMSSHControllerEditorState $e).canCreate) 'Copy retry requires creating another authorization'
Check ($e.policy.view -and -not $e.policy.terminal) 'Creation default expanded'
$before=$script:calls.Count
Check ((Invoke-GMSSHControllerEdit $e revoke $request $no $addresses) -eq 'cancelled' -and $script:calls.Count -eq $before) 'Cancelled revoke sent request'
Check ((Invoke-GMSSHControllerEdit $e revoke $request $yes $addresses) -eq 'applied' -and -not $e.shareCode) 'Revocation retained share code'
Check ((Invoke-GMSSHControllerEdit $e revoke $request $yes $addresses) -eq 'ignored') 'Duplicate revoke allowed'
[void](Invoke-GMSSHControllerRefresh $e $request)
[void](Select-GMSSHController $e 'fixture-mac');$e.sessionId='fixture-session'
$before=$script:calls.Count
Check ((Invoke-GMSSHControllerEdit $e disconnect $request $no $addresses) -eq 'cancelled' -and $script:calls.Count -eq $before) 'Cancelled disconnect sent request'
Check ((Invoke-GMSSHControllerEdit $e disconnect $request $yes $addresses) -eq 'applied') 'Disconnect failed'
Check ((Invoke-GMSSHControllerEdit $e disconnect $request $yes $addresses) -eq 'ignored') 'Repeated disconnect allowed'
Check ($script:items.Count -eq 2) 'Disconnect revoked a controller'
$e.policy.terminal=$false
$before=$script:calls.Count
$lostDuringConfirm={param($text)$e.ready=$false;return $true}
Check ((Invoke-GMSSHControllerEdit $e permissions $request $lostDuringConfirm $addresses) -eq 'unavailable' -and $script:calls.Count -eq $before) 'Service loss during confirmation sent a request'
$legacy=New-GMSSHControllerEditor $false
$legacy.controllers=@([pscustomobject]@{id='legacy';name='Old';permissions=(Copy-GMSSHControllerPolicy @{files=$true})})
$legacy.ready=$true;[void](Select-GMSSHController $legacy 'legacy')
Check ($legacy.policy.files -and -not $legacy.policy.files_read -and -not (Get-GMSSHControllerEditorState $legacy).dirty) 'Legacy files permission converted'
Check ((Get-GMSSHPermissionDescription $legacy files_read).Contains('组件不支持')) 'Unsupported toggle reason missing'
# All-false policy still grants existing monitor/read-only tools; preserve protocol semantics.
$legacy.policy.files=$false
Check ((Get-GMSSHControllerEditorState $legacy).canUpdate) 'Existing monitor-only authorization was blocked'
$legacy.sessions=@([pscustomobject]@{controllerId='legacy';state='auth_failed'})
Check ((Get-GMSSHControllerPresence $legacy 'legacy') -eq '认证失败') 'Auth failure hidden as generic offline'
$legacy.shareCode='synthetic-not-a-credential';$legacy.shareId='legacy'
Clear-GMSSHControllerShare $legacy
Check (-not $legacy.shareCode -and -not (Get-GMSSHControllerEditorState $legacy).canShare -and $legacy.selectedId -eq 'legacy') 'Closing UI retained authorization code or altered selection'
. (Join-Path $PSScriptRoot '../gmssh_windows_bridge/update-runtime.ps1')
$update=New-GMSSHUpdateRuntime $null
$view=Get-GMSSHUpdateRuntimeSnapshot $update $legacy $false $null
Check (-not $view.canInstall -and -not $view.automaticInstall -and $view.blocked -contains 'experiment') 'Unknown runtime allowed install'
$legacy.policy.terminal=$true
$view=Get-GMSSHUpdateRuntimeSnapshot $update $legacy $false $null
Check ($view.sources.permissions.active -eq 1) 'Unsaved permission edits missing from gate'
$legacy.maintenance=$true
Check (-not (Get-GMSSHControllerEditorState $legacy).canUpdate) 'Maintenance fence allows edits'
$before=$script:calls.Count
Check ((Invoke-GMSSHControllerEdit $legacy permissions $request {$true} $addresses) -eq 'ignored' -and $before -eq $script:calls.Count) 'Maintenance edit sent a request'
$legacy.maintenance=$false
$legacy.ready=$true
$changedDuringConfirm={param($text)$legacy.maintenance=$true;return $true}
Check ((Invoke-GMSSHControllerEdit $legacy permissions $request $changedDuringConfirm $addresses) -eq 'unavailable' -and $before -eq $script:calls.Count) 'Maintenance acquired during confirmation sent a request'
$legacy.maintenance=$false
$stale=[pscustomobject]@{schema=1;observedAt=0;sources=[pscustomobject]@{terminal=[pscustomobject]@{known=$true;active=0}}}
Check (-not (Get-GMSSHUpdateRuntimeSnapshot $update $legacy $false $stale).sources.terminal.known) 'Stale core observation accepted'
$stale.observedAt=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
$stale.sources.terminal.active=3
Check ((Get-GMSSHUpdateRuntimeSnapshot $update $legacy $false $stale).sources.terminal.active -eq 3) 'Actual core session count lost'
$notConfigured=$false
try{Start-GMSSHUpdatePreparation $update}catch{$notConfigured=$_.Exception.Message -eq 'UPDATE_NOT_CONFIGURED'}
Check $notConfigured 'Preparation enabled without source and trust policy'
Check (-not (Stop-GMSSHUpdatePreparation $update)) 'Idle cancellation invented an active preparation'
$process=[pscustomobject]@{HasExited=$false;ExitCode=0;kills=0;disposed=$false;rejectKill=$true}
$process|Add-Member ScriptMethod Kill {$this.kills++;if($this.rejectKill){throw 'Synthetic stop failure'}}
$process|Add-Member ScriptMethod Dispose {$this.disposed=$true}
$completion=[Threading.Tasks.TaskCompletionSource[string]]::new()
$completion.SetResult('{"phase":"prepared","release":"synthetic-a41","canInstall":false}')
$update.process=$process;$update.output=$completion.Task;$update.phase='preparing';$update.started=[DateTime]::UtcNow
Check ((Get-GMSSHUpdateRuntimeSnapshot $update $legacy $false $null).canCancel) 'Running preparation cannot be cancelled'
$stopFailed=$false
try{Stop-GMSSHUpdatePreparation $update|Out-Null}catch{$stopFailed=$_.Exception.Message -eq 'UPDATE_CANCEL_FAILED'}
Check ($stopFailed -and $update.process -eq $process -and $update.phase -eq 'preparing') 'Failed cancellation abandoned the live preparation'
$process.rejectKill=$false
Check (Stop-GMSSHUpdatePreparation $update) 'Active cancellation was not accepted'
Check ($update.phase -eq 'cancelling' -and -not (Get-GMSSHUpdateRuntimeSnapshot $update $legacy $false $null).canCancel) 'Cancellation falsely claimed completion'
[void](Stop-GMSSHUpdatePreparation $update)
Check ($process.kills -eq 2) 'Repeated cancellation sent another stop'
$busy=$false;try{Start-GMSSHUpdatePreparation $update}catch{$busy=$_.Exception.Message -eq 'UPDATE_BUSY'}
Check $busy 'Cancellation admitted another preparation before exit'
$process.HasExited=$true;Update-GMSSHPreparationStatus $update
Check ($update.phase -eq 'cancelled' -and -not $update.process -and $process.disposed -and -not $update.release) 'Late success replaced cancellation or retained process ownership'
$update.phase='prepared';$update.release='synthetic-a41'
Check (-not (Stop-GMSSHUpdatePreparation $update) -and $update.phase -eq 'prepared' -and $update.release -eq 'synthetic-a41') 'Late cancellation discarded a completed preparation'
if([Environment]::OSVersion.Platform -eq 'Win32NT'){
    $native=New-GMSSHUpdateRuntime $null
    $start=New-Object Diagnostics.ProcessStartInfo
    $start.FileName=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $command='[Threading.Thread]::Sleep(60000)'
    $start.Arguments='-NoLogo -NoProfile -NonInteractive -EncodedCommand '+[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
    $child=New-Object Diagnostics.Process;$child.StartInfo=$start
    try{
        [void]$child.Start();$native.process=$child;$native.output=$child.StandardOutput.ReadToEndAsync();$null=$child.StandardError.ReadToEndAsync()
        $native.phase='preparing';$native.started=[DateTime]::UtcNow
        Check (Stop-GMSSHUpdatePreparation $native) 'Native child cancellation failed'
        Check ($child.WaitForExit(5000)) 'Owned native preparation child remained alive'
        Update-GMSSHPreparationStatus $native
        Check ($native.phase -eq 'cancelled' -and -not $native.process) 'Native cancellation did not release the preparation'
    }finally{Close-GMSSHUpdateRuntime $native}
}
Close-GMSSHUpdateRuntime $update
foreach($code in @('UPDATE_INVALID','UPDATE_UNTRUSTED','UPDATE_INCOMPATIBLE','UPDATE_REPLAY','UPDATE_BUSY','UPDATE_NOT_CONFIGURED','UPDATE_EXPIRED','UPDATE_RECOVERY_REQUIRED','UPDATE_CANCELLED','UPDATE_TIMEOUT','UPDATE_PREPARE_FAILED')){
    Check ((Get-GMSSHPreparationErrorCode ($code+"`r`n")) -ceq $code) ('Fixed worker code lost: '+$code)
}
foreach($text in @("UPDATE_UNTRUSTED`n/synthetic-private-path",'UPDATE_UNKNOWN','update_timeout',('UPDATE_TIMEOUT'+(' '*129)),'')){
    Check ((Get-GMSSHPreparationErrorCode $text) -eq 'UPDATE_PREPARE_FAILED') 'Unknown diagnostics were exposed as a trusted worker code'
}
foreach($case in @(
    @{body='';error="UPDATE_EXPIRED`r`n";exit=1;expected='UPDATE_EXPIRED'},
    @{body='';error="UPDATE_UNTRUSTED`n/synthetic-private-path";exit=1;expected='UPDATE_PREPARE_FAILED'},
    @{body='{"phase":"prepared","release":"synthetic-a41","canInstall":false}';error='';exit=0;expected='UPDATE_INVALID'},
    @{body=('{"phase":"prepared","release":"synthetic-a41","digest":"'+('a'*64)+'","canInstall":0}');error='';exit=0;expected='UPDATE_INVALID'},
    @{body=('[{"phase":"prepared","release":"synthetic-a41","digest":"'+('a'*64)+'","canInstall":false}]');error='';exit=0;expected='UPDATE_INVALID'},
    @{body=('{"phase":"prepared","release":"synthetic-a41","digest":"'+('a'*64)+'","canInstall":false}');error='UPDATE_UNTRUSTED';exit=0;expected='UPDATE_INVALID'}
)){
    $attempt=New-GMSSHUpdateRuntime $null;$attempt.phase='preparing'
    $attempt.process=[pscustomobject]@{HasExited=$true;ExitCode=$case.exit;disposed=$false}
    $attempt.process|Add-Member ScriptMethod Dispose {$this.disposed=$true}
    $out=[Threading.Tasks.TaskCompletionSource[string]]::new();$out.SetResult($case.body)
    $err=[Threading.Tasks.TaskCompletionSource[string]]::new();$err.SetResult($case.error)
    $attempt.output=$out.Task;$attempt.errorOutput=$err.Task
    Update-GMSSHPreparationStatus $attempt
    $state=Get-GMSSHUpdateRuntimeSnapshot $attempt $null $false $null
    Check ($state.phase -eq 'failed' -and $state.code -eq $case.expected -and -not $state.canInstall -and -not $attempt.process) 'Invalid success or worker failure was misclassified'
    Check (-not (($state|ConvertTo-Json -Depth 8 -Compress).Contains('synthetic-private-path'))) 'Raw stderr reached the update snapshot'
}
$attempt=New-GMSSHUpdateRuntime $null;$attempt.phase='preparing';$attempt.started=[DateTime]::UtcNow.AddMinutes(-12)
$attempt.process=[pscustomobject]@{HasExited=$false;ExitCode=0}
$attempt.process|Add-Member ScriptMethod Kill {$this.HasExited=$true}
$attempt.process|Add-Member ScriptMethod Dispose {}
Update-GMSSHPreparationStatus $attempt
Check ($attempt.process -and $attempt.code -eq 'UPDATE_TIMEOUT') 'Deadline abandoned the tracked worker before exit'
Update-GMSSHPreparationStatus $attempt
Check ($attempt.phase -eq 'failed' -and $attempt.code -eq 'UPDATE_TIMEOUT' -and -not $attempt.process) 'Late completion replaced the timeout'
$agentSource=[IO.File]::ReadAllText((Join-Path $PSScriptRoot '../gmssh_windows_bridge/gmssh-agent.ps1'))
$tokens=$null;$errors=$null
$agentAst=[Management.Automation.Language.Parser]::ParseInput($agentSource,[ref]$tokens,[ref]$errors)
$messageFunction=@($agentAst.FindAll({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-GMSSHUpdatePreparationMessage'},$true))
Check ($messageFunction.Count -eq 1) 'Update feedback is not shipped with the UI component'
. ([scriptblock]::Create($messageFunction[0].Extent.Text))
Check ((Get-GMSSHUpdatePreparationMessage ([pscustomobject]@{phase='failed';code='UPDATE_UNTRUSTED'})).Contains('签名')) 'Signature failure hidden behind generic feedback'
Check ((Get-GMSSHUpdatePreparationMessage ([pscustomobject]@{phase='failed';code='UPDATE_EXPIRED'})).Contains('过期')) 'Expired feed feedback missing'
Check ((Get-GMSSHUpdatePreparationMessage ([pscustomobject]@{phase='failed';code='UPDATE_TIMEOUT'})).Contains('超时')) 'Timeout feedback missing'
Check (-not (Get-GMSSHUpdatePreparationMessage ([pscustomobject]@{phase='failed';code='/synthetic-private-path'})).Contains('synthetic-private-path')) 'Unknown error text appeared in feedback'
Check ([bool](Get-GMSSHUpdatePreparationMessage ([pscustomobject]@{phase='failed'}))) 'Older runtime without a code cannot show update status'
$loader=[regex]::Match($agentSource,'(?s)\$controllerView=\$null\r?\n(.*?)\r?\nif \(Test-Path \(Join-Path \$root ''controller-panel.ps1''\)\)')
Check $loader.Success 'Cannot locate actual optional update-module loader'
$root=Join-Path ([IO.Path]::GetTempPath()) ('gmssh-missing-module-'+[Guid]::NewGuid().ToString('N'))
. ([scriptblock]::Create($loader.Groups[1].Value))
Check (-not $updateRuntime) 'Older installation without update module cannot retain normal tray startup'
foreach($file in @('gmssh-agent.ps1','controller-panel.ps1','update-runtime.ps1','setup-windows.ps1','setup-maintenance.ps1','setup-uninstall.ps1')){
    $tokens=$null;$errors=$null
    [void][Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot ('../gmssh_windows_bridge/'+$file)),[ref]$tokens,[ref]$errors)
    Check (-not $errors.Count) ($file+' parse errors: '+($errors.Message -join '; '))
}
$tokens=$null;$errors=$null
[void][Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'windows-controller-ui-preview.ps1'),[ref]$tokens,[ref]$errors)
Check (-not $errors.Count) ('Native preview parse errors: '+($errors.Message -join '; '))
'PASS: '+$script:assertions+' controller UI state assertions; synthetic requests only.'
