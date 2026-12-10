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
# Reject invalid combinations without broadening the saved authorization.
$legacy.policy.files=$true;$legacy.policy.files_read=$true
Check (-not (Get-GMSSHControllerEditorState $legacy).canUpdate) 'Conflicting file permissions were accepted'
$legacy.policy.files_read=$false;$legacy.policy.files=$false
$legacy.policy.clipboard=$true;$legacy.policy.view=$false
Check (-not (Get-GMSSHControllerEditorState $legacy).canUpdate -and -not $legacy.policy.view) 'Clipboard implicitly granted desktop view'
$legacy.policy.clipboard=$false
$legacy.controllers=@(1..32 | ForEach-Object {[pscustomobject]@{id=('limit-'+$_);name='Synthetic';permissions=(Copy-GMSSHControllerPolicy @{})}})
[void](Select-GMSSHController $legacy '');$legacy.name='Over limit'
Check (-not (Get-GMSSHControllerEditorState $legacy).canCreate) 'Authorization limit was lost'
# Inspect shipped entry points without starting the tray or a service.
$tokens=$null;$errors=$null
$agentAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../gmssh_windows_bridge/gmssh-agent.ps1'),[ref]$tokens,[ref]$errors)
Check (-not $errors.Count) 'Agent parse failed'
Check ($agentAst.ParamBlock.Parameters.Count -eq 1 -and $agentAst.ParamBlock.Parameters[0].Name.VariablePath.UserPath -ceq 'Action') 'Tray acquired an unrelated entry point'
$hooks=@($agentAst.FindAll({param($node)
    ($node -is [Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -match '^(update|maintenance|isolated)') -or
    ($node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -match 'GMSSH.*(Update|Maintenance|Probe)')
},$true))
Check ($hooks.Count -eq 0) 'Tray includes an unrelated background hook'
$close=@($agentAst.EndBlock.Statements | Where-Object {$_.Extent.Text -match '^\$panel\.Add_FormClosing\('})
Check ($close.Count -eq 1 -and $close[0].Extent.Text.Contains('Clear-GMSSHControllerShare')) 'Closing the window does not clear temporary sharing'
Check ($agentAst.Extent.Text.Contains('if (-not $preserved -and $state.managedAccountSid -and -not $state.unifiedPassword)')) 'Preserved-mode SSH password entry protection was lost'
Check ($agentAst.Extent.Text.Contains("FormBorderStyle = 'Sizable'") -and $agentAst.Extent.Text.Contains('WorkingArea.Width') -and $agentAst.Extent.Text.Contains('WorkingArea.Height')) 'Window no longer adapts to the working screen'
foreach($file in @('gmssh-agent.ps1','controller-panel.ps1','setup-windows.ps1','setup-maintenance.ps1','setup-uninstall.ps1','../tests/windows-controller-ui-preview-data.ps1')){
    $tokens=$null;$errors=$null
    [void][Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot ('../gmssh_windows_bridge/'+$file)),[ref]$tokens,[ref]$errors)
    Check (-not $errors.Count) ($file+' parse errors: '+($errors.Message -join '; '))
}
$tokens=$null;$errors=$null
[void][Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'windows-controller-ui-preview.ps1'),[ref]$tokens,[ref]$errors)
Check (-not $errors.Count) ('Native preview parse errors: '+($errors.Message -join '; '))
'PASS: '+$script:assertions+' controller UI state assertions; synthetic requests only.'
