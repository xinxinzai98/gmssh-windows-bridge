#requires -Version 5.1
# Presentation state only. The existing helper remains the authorization boundary.
function Get-GMSSHPermissionLabels {
    [ordered]@{view='查看桌面';input='键盘与鼠标';files_read='文件仅读取';files='文件读写';clipboard='文本剪贴板';terminal='终端 / 命令执行';power='电源操作'}
}
function Copy-GMSSHControllerPolicy($Policy) {
    $copy=[ordered]@{}
    foreach($key in (Get-GMSSHPermissionLabels).Keys){$copy[$key]=[bool]$Policy.$key}
    [pscustomobject]$copy
}
function Test-GMSSHControllerPolicyEqual($Left,$Right) {
    foreach($key in (Get-GMSSHPermissionLabels).Keys){if([bool]$Left.$key -ne [bool]$Right.$key){return $false}}
    return $true
}
function New-GMSSHControllerEditor([bool]$SupportsReadOnly) {
    [pscustomobject]@{ready=$false;busy=$false;maintenance=$false;loading=$false;supportsReadOnly=$SupportsReadOnly;controllers=@();sessions=@();selectedId='';name='';
        policy=(Copy-GMSSHControllerPolicy @{view=$true});baseline=(Copy-GMSSHControllerPolicy @{view=$true});
        shareCode=$null;shareId='';sessionId='';observed='尚未读取';message='正在读取控制器与活动通道…'}
}
function Clear-GMSSHControllerShare($Editor) {
    $Editor.shareCode=$null;$Editor.shareId=''
}
function Select-GMSSHController($Editor,[string]$Id) {
    $item=@($Editor.controllers | Where-Object {$_.id -ceq $Id} | Select-Object -First 1)
    if($Id -and -not $item.Count){return $false}
    $Editor.selectedId=$Id
    $Editor.name=if($Id){[string]$item[0].name}else{''}
    $Editor.policy=Copy-GMSSHControllerPolicy $(if($Id){$item[0].permissions}else{@{view=$true}})
    $Editor.baseline=Copy-GMSSHControllerPolicy $Editor.policy
    if($Editor.shareId -cne $Id){Clear-GMSSHControllerShare $Editor}
    return $true
}
function Get-GMSSHControllerEditorState($Editor) {
    $dirty=-not (Test-GMSSHControllerPolicyEqual $Editor.policy $Editor.baseline)
    $invalid=if(-not $Editor.policy.view -and ($Editor.policy.input -or $Editor.policy.clipboard)){'键鼠和剪贴板需要查看桌面；请明确勾选查看桌面，或关闭这两项。'}
        elseif($Editor.policy.files -and $Editor.policy.files_read){'文件仅读取与文件读写不能同时选择。'}else{''}
    $reason=if($Editor.busy){'正在处理，请稍候。'}elseif(-not $Editor.ready){'管理服务未就绪或读取失败。请刷新；当前显示可能已过期。'}elseif($invalid){$invalid}elseif(-not $Editor.selectedId -and @($Editor.controllers).Count -ge 32){'已达到 32 个独立授权上限。请核对并撤销不再使用的授权。'}else{''}
    if($Editor.maintenance){$reason='正在维护，请等待更新或恢复完成。'}
    $usable=$Editor.ready -and -not $Editor.busy -and -not $Editor.maintenance
    [pscustomobject]@{dirty=$dirty;invalid=$invalid;reason=$reason;editable=$usable;
        canCreate=($usable -and -not $Editor.selectedId -and -not $invalid -and $Editor.name.Trim().Length -gt 0 -and @($Editor.controllers).Count -lt 32);
        canUpdate=($usable -and [bool]$Editor.selectedId -and $dirty -and -not $invalid);
        canRevoke=($usable -and [bool]$Editor.selectedId);
        canDisconnect=($usable -and [bool]$Editor.sessionId);
        canShare=($usable -and [bool]$Editor.shareCode -and $Editor.shareId -ceq $Editor.selectedId)}
}
function Get-GMSSHControllerPresence($Editor,[string]$Id) {
    if(-not $Editor.ready){return '状态未知'}
    $sessions=@($Editor.sessions | Where-Object {$_.controllerId -ceq $Id})
    if(@($sessions | Where-Object {$_.state -in @('connected','ready')}).Count){return '有活动通道'}
    if(@($sessions | Where-Object {$_.state -in @('handshaking','authenticating')}).Count){return '正在连接'}
    if(@($sessions | Where-Object {$_.state -eq 'auth_failed'}).Count){return '认证失败'}
    return '暂无活动通道'
}
function Get-GMSSHPermissionDescription($Editor,[string]$Key) {
    if($Key -eq 'files_read' -and -not $Editor.supportsReadOnly){return '组件不支持文件只读，请升级 / 修复。'}
    $allowed=[bool]$Editor.policy.$Key
    $saved=[bool]$Editor.baseline.$Key
    if($allowed -ne $saved){return $(if($allowed){'待保存：开启此权限'}else{'待保存：关闭此权限'})}
    if(-not $Editor.selectedId){return $(if($allowed){'新授权默认开启；创建后生效'}else{'新授权默认关闭'})}
    if(-not $allowed){
        if($Key -eq 'terminal'){return '未授权：此控制器不能打开终端或执行命令。'}
        if($Key -in @('input','clipboard') -and -not $Editor.policy.view){return '未授权；启用时还需明确允许查看桌面。'}
        return '未授权：此控制器不能使用该功能。'
    }
    if(-not $Editor.ready){return '已保存为开启；当前服务状态未知。'}
    return '已授权；实际可用性仍取决于服务和连接。'
}
function Invoke-GMSSHControllerRefresh($Editor,[scriptblock]$Request) {
    if($Editor.busy){return $false}
    $Editor.busy=$true
    try {
        $value=& $Request @{action='list'}
        $Editor.controllers=@($value.controllers);$Editor.sessions=@($value.sessions);$Editor.ready=$true
        if(-not (Select-GMSSHController $Editor $Editor.selectedId)){[void](Select-GMSSHController $Editor '')}
        $Editor.sessionId='';$Editor.observed=[DateTime]::Now.ToString('HH:mm:ss')
        $Editor.message='已刷新。活动通道不等同设备在线检测；无活动通道不代表权限被撤销。'
        return $true
    } catch {
        $Editor.ready=$false;$Editor.message='无法读取管理服务，保留上次列表和未保存选择。请检查服务概览后刷新；不会自动更改授权。'
        return $false
    } finally {$Editor.busy=$false}
}
function Invoke-GMSSHControllerEdit($Editor,[string]$Action,[scriptblock]$Request,[scriptblock]$Confirm,[scriptblock]$Addresses,[scriptblock]$Changed={}) {
    $view=Get-GMSSHControllerEditorState $Editor
    $allowed=switch($Action){grant{$view.canCreate};permissions{$view.canUpdate};revoke{$view.canRevoke};disconnect{$view.canDisconnect};default{$false}}
    if(-not $allowed){return 'ignored'}
    # Set the guard before a modal confirmation pumps any further UI events.
    $Editor.busy=$true
    try {
        & $Changed
        $description=switch($Action){
            grant{'创建“'+$Editor.name.Trim()+'”的长期授权？仅向对应控制器分享。'}
            permissions{'保存“'+$Editor.name+'”的权限？该控制器的现有通道将结束，后续连接按新权限校验。'}
            revoke{'撤销“'+$Editor.name+'”？该授权码立即失效，活动通道将断开。其他控制器和共享密码接入不受影响。'}
            disconnect{'断开选中的活动通道？授权继续保留，控制器可以重新连接。'}
        }
        if($Action -in @('grant','permissions')){
            $labels=Get-GMSSHPermissionLabels
            $enabled=@($labels.Keys | Where-Object {$Editor.policy.$_} | ForEach-Object {$labels[$_]})
            $disabled=@($labels.Keys | Where-Object {-not $Editor.policy.$_} | ForEach-Object {$labels[$_]})
            $description+="`r`n`r`n开启："+$(if($enabled.Count){$enabled -join '、'}else{'无额外通道'})+"`r`n关闭："+($disabled -join '、')
        }
        if(-not (& $Confirm $description)){$Editor.message='已取消，未发送更改；表单选择仍保留。';return 'cancelled'}
        if(-not $Editor.ready -or $Editor.maintenance){$Editor.message='确认期间管理服务或维护状态已变化。请刷新核对后再操作。';return 'unavailable'}
        $payload=@{action=$Action}
        switch($Action){
            grant{$payload.name=$Editor.name.Trim();$payload.permissions=Copy-GMSSHControllerPolicy $Editor.policy;$payload.addresses=@(& $Addresses)}
            permissions{$payload.id=$Editor.selectedId;$payload.permissions=Copy-GMSSHControllerPolicy $Editor.policy}
            revoke{$payload.id=$Editor.selectedId}
            disconnect{$payload.id=$Editor.sessionId}
        }
        $value=& $Request $payload
        if($Action -eq 'grant'){
            $Editor.selectedId=[string]$value.id;$Editor.shareId=$Editor.selectedId;$Editor.shareCode=[string]$value.code
            $Editor.baseline=Copy-GMSSHControllerPolicy $Editor.policy
        }
        if($Action -eq 'permissions'){$Editor.baseline=Copy-GMSSHControllerPolicy $Editor.policy}
        if($Action -eq 'revoke'){Clear-GMSSHControllerShare $Editor;[void](Select-GMSSHController $Editor '')}
        $Editor.sessionId=''
        $Editor.message=switch($Action){grant{'授权已创建。请复制授权码或显示二维码，只交给对应控制器。'};permissions{'权限已保存，该控制器的旧通道正在结束。'};revoke{'授权已撤销，旧授权码不能再连接。'};disconnect{'已请求断开通道，授权仍保留。'}}
        return 'applied'
    } catch {
        # No automatic retries: a lost reply can follow a successful mutation.
        $Editor.ready=$false
        $Editor.message='未能确认操作结果。请先刷新核对列表；不要重复创建授权。原有权限不会因界面刷新自动开启。'
        return 'uncertain'
    } finally {$Editor.busy=$false;& $Changed}
}

function New-GMSSHControllersView($Parent) {
    $supports=$false;$compatible=$false
    try {
        [void](Get-GMSSHConnectHelper $root)
        $manifest=Get-Content (Join-Path $root 'connect-payload.json') -Raw | ConvertFrom-Json
        $compatible=$manifest.controllerProtocol -eq 2
        $supports=$manifest.PSObject.Properties['fileReadOnlyProtocol'] -and $manifest.fileReadOnlyProtocol -eq 1
    } catch {}
    $editor=New-GMSSHControllerEditor $supports
    $ui=@{editor=$editor;compatible=$compatible;checks=@{};reasons=@{}}
    $hostPanel=New-Object Windows.Forms.Panel
    $hostPanel.Dock='Fill';$hostPanel.AutoScroll=$true;$hostPanel.AutoScrollMinSize=New-Object Drawing.Size(980,566);$hostPanel.BackColor=$background
    $Parent.Controls.Add($hostPanel)
    $ui.host=$hostPanel
    $title=New-AgentLabel $hostPanel '控制器与权限' 20 16 600 30
    $title.Font=New-Object Drawing.Font('Segoe UI',15,[Drawing.FontStyle]::Bold)
    $ui.observed=New-AgentLabel $hostPanel '尚未读取' 620 21 340 24;$ui.observed.TextAlign='MiddleRight';$ui.observed.ForeColor=$muted
    $scope=New-AgentLabel $hostPanel '仅显示独立授权通道。共享密码与外部 RustDesk 接入由各自通道管理。' 20 52 940 24;$scope.ForeColor=$muted
    $ui.list=New-Object Windows.Forms.ListView
    $ui.list.SetBounds(20,94,300,280);$ui.list.View='Details';$ui.list.FullRowSelect=$true;$ui.list.MultiSelect=$false;$ui.list.HideSelection=$false;$ui.list.ShowItemToolTips=$true
    $ui.list.BackColor=$surface;$ui.list.ForeColor=[Drawing.Color]::WhiteSmoke;$ui.list.BorderStyle='None';$ui.list.AccessibleName='控制器列表'
    [void]$ui.list.Columns.Add('控制器',172);[void]$ui.list.Columns.Add('通道状态',124);$hostPanel.Controls.Add($ui.list)
    $ui.new=New-AgentButton $hostPanel '新建授权' 20 386 142 34
    $ui.refresh=New-AgentButton $hostPanel '刷新状态' 174 386 146 34
    $ui.listHint=New-AgentLabel $hostPanel '尚未读取控制器列表' 20 434 300 56;$ui.listHint.ForeColor=$muted
    $ui.heading=New-AgentLabel $hostPanel '新建授权' 344 94 610 26;$ui.heading.Font=New-Object Drawing.Font('Segoe UI',12,[Drawing.FontStyle]::Bold)
    $ui.name=New-Object Windows.Forms.TextBox;$ui.name.SetBounds(344,128,610,28);$ui.name.MaxLength=80;$ui.name.AccessibleName='新授权名称';$hostPanel.Controls.Add($ui.name)
    $ui.saved=New-AgentLabel $hostPanel '' 344 164 610 24;$ui.saved.ForeColor=$muted
    $i=0
    foreach($key in (Get-GMSSHPermissionLabels).Keys){
        $check=New-Object Windows.Forms.CheckBox
        $check.Text=(Get-GMSSHPermissionLabels)[$key];$check.SetBounds(344,(198+$i*34),180,28);$check.ForeColor=[Drawing.Color]::WhiteSmoke;$check.Tag=$key
        $hostPanel.Controls.Add($check);$ui.checks[$key]=$check
        $ui.reasons[$key]=New-AgentLabel $hostPanel '' 528 (201+$i*34) 426 28
        $check.Add_CheckedChanged({
            param($sender,$event)
            if($editor.loading){return}
            $key=[string]$sender.Tag;$editor.policy.$key=$sender.Checked
            if($sender.Checked -and $key -eq 'files'){$editor.policy.files_read=$false}
            if($sender.Checked -and $key -eq 'files_read'){$editor.policy.files=$false}
            & $ui.render
        }.GetNewClosure());$i++
    }
    $ui.save=New-AgentButton $hostPanel '创建授权' 344 448 154 36 $true
    $ui.cancel=New-AgentButton $hostPanel '还原选择' 510 448 132 36
    $ui.revoke=New-AgentButton $hostPanel '撤销授权' 654 448 132 36
    $ui.preset=New-AgentButton $hostPanel '填写只读预设' 798 448 156 36
    $ui.message=New-AgentLabel $hostPanel '' 344 494 610 60;$ui.message.ForeColor=$warning
    $notice=if($preserved){'文件通道以 SYSTEM 身份运行，命令使用既有账号令牌；权限不是 Windows 文件沙箱。'}else{'所有授权可读取监控和只读工具；命令或键鼠可修改系统，权限不是 Windows 系统沙箱。'}
    $warningLabel=New-AgentLabel $hostPanel $notice 20 560 940 42;$warningLabel.ForeColor=$muted
    $sessionTitle=New-AgentLabel $hostPanel '活动通道' 20 610 450 28;$sessionTitle.Font=New-Object Drawing.Font('Segoe UI',12,[Drawing.FontStyle]::Bold)
    $ui.sessions=New-Object Windows.Forms.ListView
    $ui.sessions.SetBounds(20,648,934,128);$ui.sessions.View='Details';$ui.sessions.FullRowSelect=$true;$ui.sessions.MultiSelect=$false;$ui.sessions.HideSelection=$false
    $ui.sessions.BackColor=$surface;$ui.sessions.ForeColor=[Drawing.Color]::WhiteSmoke;$ui.sessions.BorderStyle='None'
    foreach($column in @(@('控制器',190),@('通道',100),@('状态',135),@('来源',230),@('开始时间',270))){[void]$ui.sessions.Columns.Add($column[0],$column[1])}
    $hostPanel.Controls.Add($ui.sessions)
    $ui.disconnect=New-AgentButton $hostPanel '断开选中通道' 20 790 160 34
    $ui.copy=New-AgentButton $hostPanel '复制刚创建的授权码' 550 790 230 34
    $ui.qr=New-AgentButton $hostPanel '显示二维码' 792 790 162 34
    $end=New-AgentLabel $hostPanel '关闭窗口后后台服务继续运行。' 20 836 934 26;$end.ForeColor=$muted
    $ui.request={param($value)
        $raw=Invoke-GMSSHConnectHelper -ProgramRoot $root -DataRoot $dataRoot -Operation manage -InputJson ($value | ConvertTo-Json -Depth 6 -Compress)
        $reply=$raw | ConvertFrom-Json
        if(-not $reply.ok){throw 'Management request failed'}
        $reply.result
    }.GetNewClosure()
    $ui.confirm={param($description)
        [Windows.Forms.MessageBox]::Show($hostPanel.FindForm(),$description,'GMSSH Windows · 确认操作','OKCancel','Warning') -eq 'OK'
    }.GetNewClosure()
    $ui.discard={
        $dirty=(Get-GMSSHControllerEditorState $editor).dirty -or (-not $editor.selectedId -and $editor.name.Trim())
        if(-not $dirty){return $true}
        return (& $ui.confirm '放弃当前未保存的选择？已保存的权限保持不变。')
    }.GetNewClosure()
    $ui.render={
        $view=Get-GMSSHControllerEditorState $editor
        $editor.loading=$true
        try {
            $ui.heading.Text=if($editor.selectedId){$editor.name+' · '+(Get-GMSSHControllerPresence $editor $editor.selectedId)}else{'新建授权'}
            $ui.name.Visible=-not [bool]$editor.selectedId;$ui.name.Enabled=$view.editable
            $ui.name.Text=$editor.name
            $ui.saved.Text=if($view.dirty){'有未保存的权限更改；保存前不会生效'}elseif($editor.selectedId){'以下为已保存的权限；勾选后需点击保存'}else{'填写新授权名称；默认仅允许查看桌面'}
            foreach($key in $ui.checks.Keys){
                $ui.checks[$key].Checked=[bool]$editor.policy.$key
                $ui.checks[$key].Enabled=$view.editable -and ($key -ne 'files_read' -or $editor.supportsReadOnly)
                $ui.reasons[$key].Text=Get-GMSSHPermissionDescription $editor $key
                $ui.reasons[$key].ForeColor=if([bool]$editor.policy.$key -ne [bool]$editor.baseline.$key){$warning}else{$muted}
            }
            $ui.save.Text=if($editor.selectedId){'保存权限'}else{'创建授权'}
            $ui.save.Enabled=if($editor.selectedId){$view.canUpdate}else{$view.canCreate}
            $ui.revoke.Enabled=$view.canRevoke;$ui.cancel.Enabled=$view.editable -and $view.dirty
            $ui.preset.Enabled=$view.editable -and $editor.supportsReadOnly
            $ui.new.Enabled=$view.editable;$ui.list.Enabled=-not $editor.busy
            $ui.refresh.Enabled=-not $editor.busy -and $ui.compatible
            $ui.disconnect.Enabled=$view.canDisconnect;$ui.copy.Enabled=$ui.qr.Enabled=$view.canShare
            $ui.observed.Text='上次读取：'+$editor.observed+$(if(-not $editor.ready){' · 状态未知'}else{''})
            $ui.message.Text=if($view.reason){$view.reason+"`r`n"+$editor.message}else{$editor.message}
            $ui.listHint.Text=if(-not $ui.compatible){'组件不支持独立授权，请运行升级 / 修复。'}elseif(-not $editor.ready){'无法确认当前状态。上次数据仅供参考。'}elseif(-not @($editor.controllers).Count){'还没有独立授权控制器。新建授权后，由对应控制器添加。'}else{[string]@($editor.controllers).Count+' 个已授权控制器。暂无通道不代表设备离线。'}
            $hostPanel.UseWaitCursor=$editor.busy
            if($editor.busy){$hostPanel.Refresh()}
        } finally {$editor.loading=$false}
    }.GetNewClosure()
    $ui.populate={
        $editor.loading=$true
        try {
            $ui.list.Items.Clear()
            foreach($item in $editor.controllers){
                $row=New-Object Windows.Forms.ListViewItem([string]$item.name);$row.Tag=$item.id;$row.ToolTipText=[string]$item.name
                [void]$row.SubItems.Add((Get-GMSSHControllerPresence $editor $item.id));[void]$ui.list.Items.Add($row)
                if($item.id -ceq $editor.selectedId){$row.Selected=$true}
            }
            $ui.sessions.Items.Clear()
            $channels=@{desktop='桌面';files='文件';terminal='终端';power='电源'}
            $states=@{handshaking='握手中';authenticating='认证中';connected='已连接';auth_failed='认证失败';ready='通道就绪';disconnected='已断开';closing='正在结束'}
            foreach($session in $editor.sessions){
                $row=New-Object Windows.Forms.ListViewItem([string]$session.name);$row.Tag=$session.id
                [void]$row.SubItems.Add($(if($channels.ContainsKey($session.kind)){$channels[$session.kind]}else{[string]$session.kind}))
                [void]$row.SubItems.Add($(if($states.ContainsKey($session.state)){$states[$session.state]}else{'未知'}))
                [void]$row.SubItems.Add([string]$session.address)
                $started='未知';try{$started=[DateTime]::Parse($session.started).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')}catch{}
                [void]$row.SubItems.Add($started);[void]$ui.sessions.Items.Add($row)
            }
        } finally {$editor.loading=$false}
        & $ui.render
    }.GetNewClosure()
    $ui.refreshAction={
        if(-not $ui.compatible -or $editor.busy){& $ui.render;return}
        [void](Invoke-GMSSHControllerRefresh $editor $ui.request);& $ui.populate
    }.GetNewClosure()
    $ui.list.Add_SelectedIndexChanged({
        if($editor.loading -or $editor.busy -or $ui.list.SelectedItems.Count -ne 1){return}
        $id=[string]$ui.list.SelectedItems[0].Tag
        if($id -ceq $editor.selectedId){return}
        if(& $ui.discard){[void](Select-GMSSHController $editor $id)}
        & $ui.populate
    }.GetNewClosure())
    $ui.sessions.Add_SelectedIndexChanged({
        if($editor.loading){return}
        $editor.sessionId=if($ui.sessions.SelectedItems.Count -eq 1){[string]$ui.sessions.SelectedItems[0].Tag}else{''}
        & $ui.render
    }.GetNewClosure())
    $ui.name.Add_TextChanged({if(-not $editor.loading){$editor.name=$ui.name.Text;& $ui.render}}.GetNewClosure())
    $ui.new.Add_Click({if(& $ui.discard){[void](Select-GMSSHController $editor '');& $ui.populate;$ui.name.Focus()}}.GetNewClosure())
    $ui.refresh.Add_Click({if(& $ui.discard){& $ui.refreshAction}}.GetNewClosure())
    $ui.cancel.Add_Click({[void](Select-GMSSHController $editor $editor.selectedId);$editor.message='已还原为保存的权限，未发送更改。';& $ui.render}.GetNewClosure())
    $ui.preset.Add_Click({
        foreach($key in (Get-GMSSHPermissionLabels).Keys){$editor.policy.$key=$key -in @('view','files_read')}
        $editor.message='只读预设已填写，保存 / 创建后生效。命令、键鼠、剪贴板、电源保持关闭。';& $ui.render
    }.GetNewClosure())
    $ui.perform={param($action)
        $outcome=Invoke-GMSSHControllerEdit $editor $action $ui.request $ui.confirm { (Get-GMSSHConnectionInfo -DataRoot $dataRoot).addresses } $ui.render
        if($outcome -eq 'applied'){
            $message=$editor.message;& $ui.refreshAction
            $editor.message=$message+$(if(-not $editor.ready){' 列表刷新失败，请刷新后核对。'}else{''})
            if($action -eq 'grant' -and $editor.shareCode){& $ui.copyAction}
        }
        & $ui.render
    }.GetNewClosure()
    $ui.copyAction={
        if(-not $editor.shareCode){return}
        try{[Windows.Forms.Clipboard]::SetText($editor.shareCode);$editor.message='授权码已复制，只交给对应控制器。无需再次创建。'}
        catch{$editor.message='授权已创建，但剪贴板复制失败。请点击“复制刚创建的授权码”或显示二维码，不要再次创建。'}
        & $ui.render
    }.GetNewClosure()
    $ui.save.Add_Click({& $ui.perform $(if($editor.selectedId){'permissions'}else{'grant'})}.GetNewClosure())
    $ui.revoke.Add_Click({& $ui.perform 'revoke'}.GetNewClosure())
    $ui.disconnect.Add_Click({& $ui.perform 'disconnect'}.GetNewClosure())
    $ui.copy.Add_Click({& $ui.copyAction}.GetNewClosure())
    $ui.qr.Add_Click({if($editor.shareCode){Show-GMSSHControllerQR $editor.shareCode $hostPanel.FindForm()}}.GetNewClosure())
    $hostPanel.Add_Disposed({Clear-GMSSHControllerShare $editor}.GetNewClosure())
    & $ui.render
    return $ui
}
function Show-GMSSHControllers {
    Show-Panel
    $mainTabs.SelectedTab=$controllersTab
    if(-not $controllerView.editor.ready -and -not (Get-GMSSHControllerEditorState $controllerView.editor).dirty){& $controllerView.refreshAction}
}
function Show-GMSSHControllerQR([string]$Code,$Owner) {
    $qrForm=$null;$image=$null;$stream=$null
    try {
        $encoded=Invoke-GMSSHConnectHelper -ProgramRoot $root -DataRoot $dataRoot -Operation qr -InputJson (@{text=$Code} | ConvertTo-Json -Compress)
        $stream=[IO.MemoryStream]::new([Convert]::FromBase64String($encoded));$image=[Drawing.Image]::FromStream($stream)
        $qrForm=New-Object Windows.Forms.Form;$qrForm.Text='GMSSH · 独立授权二维码';$qrForm.ClientSize=New-Object Drawing.Size(540,610)
        $qrForm.StartPosition='CenterParent';$qrForm.BackColor=$background;$qrForm.ForeColor=[Drawing.Color]::WhiteSmoke
        $qrForm.Font=New-Object Drawing.Font('Segoe UI',10);Set-GMSSHDarkTitleBar $qrForm
        $picture=New-Object Windows.Forms.PictureBox;$picture.SetBounds(20,20,500,500);$picture.SizeMode='Zoom';$picture.BackColor=[Drawing.Color]::White;$picture.Image=$image;$qrForm.Controls.Add($picture)
        [void](New-AgentLabel $qrForm '此二维码包含刚创建的长期授权，仅分享给对应控制器。撤销该授权后，旧二维码不能再连接。' 20 538 500 56)
        [void]$qrForm.ShowDialog($Owner)
    } catch {[void][Windows.Forms.MessageBox]::Show($Owner,'二维码生成未完成，可继续使用复制授权码。','GMSSH Windows')}
    finally {if($qrForm){$qrForm.Dispose()};if($image){$image.Dispose()};if($stream){$stream.Dispose()};$Code=$null}
}
