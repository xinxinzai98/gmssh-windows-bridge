#requires -Version 5.1
# Synthetic presentation snapshots from production state functions, for the HTML layout review.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../gmssh_windows_bridge/controller-panel.ps1')
$e=New-GMSSHControllerEditor $true
$e.controllers=@(
    [pscustomobject]@{id='demo-mac';name='Mac 工作台';permissions=(Copy-GMSSHControllerPolicy @{view=$true;input=$true;files=$true;clipboard=$true})},
    [pscustomobject]@{id='demo-read';name='资料读取电脑';permissions=(Copy-GMSSHControllerPolicy @{files_read=$true})})
$e.sessions=@([pscustomobject]@{id='demo-session';controllerId='demo-mac';name='Mac 工作台';state='connected';kind='desktop';address='192.0.2.10';started='2026-10-25T06:30:00Z'})
$e.ready=$true;$e.observed='14:30:00';$e.message='已刷新。活动通道不等同设备在线检测；无活动通道不代表权限被撤销。'
function Snapshot([string]$Id,[string]$Label){
    $view=Get-GMSSHControllerEditorState $e
    [pscustomobject]@{id=$Id;label=$Label;name=$e.name;selected=$e.selectedId;ready=$e.ready;dirty=$view.dirty;reason=$view.reason;message=$e.message;
        canSave=$view.canUpdate -or $view.canCreate;canRevoke=$view.canRevoke;observed=$e.observed;
        controllers=@($e.controllers | ForEach-Object {[pscustomobject]@{id=$_.id;name=$_.name;state=(Get-GMSSHControllerPresence $e $_.id)}});
        permissions=@((Get-GMSSHPermissionLabels).Keys | ForEach-Object {[pscustomobject]@{key=$_;label=(Get-GMSSHPermissionLabels)[$_];checked=[bool]$e.policy.$_;enabled=$view.editable;description=(Get-GMSSHPermissionDescription $e $_)}})}
}
$states=@()
[void](Select-GMSSHController $e 'demo-mac');$states+=Snapshot ready '已保存 · 终端未授权'
$e.policy.terminal=$true;$states+=Snapshot draft '终端待保存'
$e.ready=$false;$e.message='无法读取管理服务，保留上次列表和未保存选择。请检查服务概览后刷新；不会自动更改授权。';$states+=Snapshot offline '服务不可用'
$e.ready=$true;[void](Select-GMSSHController $e 'demo-read');$e.message='已读取保存的权限。';$states+=Snapshot readonly '文件只读控制器'
[void](Select-GMSSHController $e '');$e.message='填写新授权名称；创建前不会发出授权请求。';$states+=Snapshot new '新建默认权限'
ConvertTo-Json -InputObject $states -Depth 8
