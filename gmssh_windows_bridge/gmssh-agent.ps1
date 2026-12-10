#requires -Version 5.1
[CmdletBinding()]
param([ValidateSet('Tray','Start','Stop','Password','SSHPassword','Check','EnableCode','ResetCode','EnablePing','DisablePing','IPv6Access')][string]$Action = 'Tray',
      [string]$IsolatedRoot='', [string]$MaintenanceProbe='')
$ErrorActionPreference = 'Stop'
if($IsolatedRoot -or $MaintenanceProbe){
    if(-not $IsolatedRoot -or -not $MaintenanceProbe -or $Action -cne 'Tray' -or [IO.Path]::GetFullPath($IsolatedRoot) -cne $PSScriptRoot){throw 'UPDATE_ISOLATION_REQUIRED'}
    . (Join-Path $PSScriptRoot 'update-native.ps1')
    Invoke-GMSSHUIProbe $IsolatedRoot $MaintenanceProbe
    return
}
if(Test-Path -LiteralPath (Join-Path $PSScriptRoot 'native-isolation-kind')){throw 'UPDATE_ISOLATED_PROBE_ONLY'}
$env:PSModulePath = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\Modules'
$root = Split-Path $PSCommandPath
$agentScript = $PSCommandPath
$statePath = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'GMSSHWindowsBridge\agent.json'
if (-not (Test-Path $statePath)) { throw 'GMSSH Windows has not been configured.' }
$state = Get-Content $statePath -Raw | ConvertFrom-Json
$preserved = $state.installationMode -ceq 'preserve-existing'
$withConnectionCode = [bool]($state.unifiedPassword -or $preserved)
$dataRoot = Split-Path $statePath
. (Join-Path $root 'setup-checks.ps1')
if (Test-Path (Join-Path $root 'setup-network.ps1')) { . (Join-Path $root 'setup-network.ps1') }
if (Test-Path (Join-Path $root 'setup-connect.ps1')) { . (Join-Path $root 'setup-connect.ps1') }
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if ($Action -ne 'Tray') {
    if (-not $admin) { throw 'Administrator approval is required for this operation.' }
    try {
        switch ($Action) {
            IPv6Access { . (Join-Path $root 'credential-dialog.ps1'); Show-GMSSHIPv6Access $root $dataRoot }
            EnablePing { Set-GMSSHPingAccess $true }
            DisablePing { Set-GMSSHPingAccess $false }
            Start {
                if(-not $preserved){Start-Service RustDesk;Start-Service sshd}
                if($preserved -and -not (Test-Path (Join-Path $dataRoot 'private\connect-meta.dat'))){Enable-GMSSHExistingCredentials $root $dataRoot}
                elseif($withConnectionCode -and (Test-Path (Join-Path $root 'gmssh-connect.exe'))){Register-GMSSHConnectTask -ProgramRoot $root -DataRoot $dataRoot}
            }
            Stop { if (Test-Path (Join-Path $root 'gmssh-connect.exe')) { Stop-GMSSHConnectTask $root $dataRoot }; if(-not $preserved){Stop-Service sshd; Stop-Service RustDesk} }
            EnableCode {
                [void](Get-GMSSHConnectState $dataRoot)
                if($preserved){Enable-GMSSHExistingCredentials $root $dataRoot;break}
                . (Join-Path $root 'credential-dialog.ps1')
                $secret = Read-GMSSHPassword 'GMSSH Windows · 启用连接码' '请输入当前 GMSSH 连接密码。验证后将加密保存在本机，用于一键接入；不会修改密码。' $false
                try { Set-GMSSHConnectPassword $root $dataRoot $secret } finally { $secret.Dispose() }
            }
            ResetCode {
                Add-Type -AssemblyName System.Windows.Forms
                $resetDescription=if($preserved){'重置后旧 SSH 接入码不能再添加设备。已保存的原 SSH 密码和连接不会因此失效，请由原服务管理员管理；独立授权在「会话与授权」中撤销。'}else{'重置后旧连接码将无法再用于添加设备。已保存的共享密码连接保留；如需使其失效，请修改连接密码。独立授权请在「会话与授权」中撤销。'}
                if ([Windows.Forms.MessageBox]::Show($resetDescription,'GMSSH Windows · 重置连接码','OKCancel') -ne 'OK') { return }
                Reset-GMSSHConnectCode $root $dataRoot
                [Windows.Forms.Clipboard]::SetText((Get-GMSSHConnectCode $root $dataRoot))
                [void][Windows.Forms.MessageBox]::Show('新连接码已复制，旧码已失效。','GMSSH Windows')
            }
            Check {
                Add-Type -AssemblyName System.Windows.Forms
                [void][Windows.Forms.MessageBox]::Show((Format-GMSSHReadiness (Get-GMSSHReadiness)), 'GMSSH Windows · 接入自检')
            }
            Password {
                if($preserved){throw '保留模式不修改原账号和桌面密码；请使用「更新接入凭据」。'}
                $options = @{ RustDesk=$state.engine; ChangePasswordOnly=$true }
                if ($state.unifiedPassword) { $options.ManagedAccount = $state.username }
                & (Join-Path $root 'setup-desktop.ps1') @options
            }
            SSHPassword {
                if($preserved){throw '保留模式不修改既有账号密码。'}
                if ($state.unifiedPassword) { throw '此设备使用统一密码，请选择「修改连接密码」。' }
                $account = Get-LocalUser -Name gmssh
                if ($state.username -cne 'gmssh' -or $state.managedAccountSid -cne $account.SID.Value) { throw 'Account is not managed by this program.' }
                . (Join-Path $root 'credential-dialog.ps1')
                $secret = Read-GMSSHPassword 'GMSSH Windows · 修改 SSH 密码' '仅更新专用 gmssh 账号密码，已有桌面密码保持不变。'
                try { Set-LocalUser -Name gmssh -Password $secret } finally { $secret.Dispose() }
                [void][Windows.Forms.MessageBox]::Show('SSH 密码已修改。请在控制端更新记住的密码。','GMSSH Windows')
            }
        }
    } catch {
        . (Join-Path $root 'credential-dialog.ps1')
        if($_.Exception -is [OperationCanceledException]){
            Show-GMSSHNotice 'GMSSH Windows · 已取消' '已取消密码输入，未更新保存的凭据。' 'Information'
            exit 2
        }
        Show-GMSSHNotice 'GMSSH Windows · 操作未完成' $_.Exception.Message 'Warning'
        exit 1
    }
    return
}
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
. (Join-Path $root 'credential-dialog.ps1')
$created = $false
$mutex = New-Object Threading.Mutex($true, 'Local\GMSSHWindowsTray', [ref]$created)
if (-not $created) { $mutex.Dispose(); return }
[Windows.Forms.Application]::EnableVisualStyles()
$context = New-Object Windows.Forms.ApplicationContext
$tray = New-Object Windows.Forms.NotifyIcon
$brandIcon = $null
$iconPath = Join-Path $root 'brand\gmssh.ico'
if (Test-Path $iconPath) { try { $brandIcon = New-Object Drawing.Icon($iconPath) } catch { } }
$tray.Icon = if ($brandIcon) { $brandIcon } else { [Drawing.SystemIcons]::Application }
$tray.Text = 'GMSSH Windows'
$tray.Visible = $true
$menu = New-Object Windows.Forms.ContextMenuStrip
$tray.ContextMenuStrip = $menu
$script:aiWorker=$null;$script:aiWorkerAttempt=[DateTime]::MinValue
$aiPausePath=Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'GMSSHWindowsBridge\ai-paused'
function Start-AIWorker {
    if($script:aiWorker -and -not $script:aiWorker.HasExited){return}
    if(([DateTime]::UtcNow-$script:aiWorkerAttempt).TotalSeconds -lt 30){return}
    $script:aiWorkerAttempt=[DateTime]::UtcNow
    $file=Join-Path $root 'ai-desktop.ps1'
    if(Test-Path -LiteralPath $file -PathType Leaf){
        try{
            if($script:aiWorker){$script:aiWorker.Dispose()}
            $parentStart=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
            $script:aiWorker=Start-Process (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe') -ArgumentList @('-NoLogo','-NoProfile','-NonInteractive','-STA','-WindowStyle','Hidden','-File',('"'+$file+'"'),'-Worker','-ParentProcessId',[string]$PID,'-ParentStartTicks',[string]$parentStart) -WindowStyle Hidden -PassThru
        }catch{$script:aiWorker=$null}
    }
}
$background = [Drawing.ColorTranslator]::FromHtml('#141414')
$surface = [Drawing.ColorTranslator]::FromHtml('#202020')
$muted = [Drawing.ColorTranslator]::FromHtml('#a7a7af')
$accent = [Drawing.ColorTranslator]::FromHtml('#5667ff')
$border = [Drawing.ColorTranslator]::FromHtml('#36363e')
$online = [Drawing.ColorTranslator]::FromHtml('#69d68b')
$warning = [Drawing.ColorTranslator]::FromHtml('#f5c36b')
$menu.BackColor = $surface; $menu.ForeColor = [Drawing.Color]::WhiteSmoke
$menu.Font = New-Object Drawing.Font('Segoe UI', 10)
$panel = New-Object Windows.Forms.Form
$panel.Text = 'GMSSH Windows'
$initialWidth=[Math]::Min([int]1060,[int]([Windows.Forms.Screen]::PrimaryScreen.WorkingArea.Width-48))
$initialHeight=[Math]::Min([int]820,[int]([Windows.Forms.Screen]::PrimaryScreen.WorkingArea.Height-80))
$panel.ClientSize = New-Object Drawing.Size($initialWidth,$initialHeight)
$panel.MinimumSize = New-Object Drawing.Size(820, 640)
$panel.AutoScaleMode = 'Font'
$panel.StartPosition = 'CenterScreen'
$panel.Font = New-Object Drawing.Font('Segoe UI', 10)
$panel.BackColor = $background; $panel.ForeColor = [Drawing.Color]::WhiteSmoke
$panel.FormBorderStyle = 'Sizable'; $panel.MaximizeBox = $true
$panel.Icon = $tray.Icon
Set-GMSSHDarkTitleBar $panel
function New-AgentLabel($Parent, [string]$Text, [int]$X, [int]$Y, [int]$Width, [int]$Height) {
    $label = New-Object Windows.Forms.Label
    $label.Text = $Text; $label.SetBounds($X, $Y, $Width, $Height)
    $label.AutoEllipsis = $true; $Parent.Controls.Add($label)
    return $label
}
function New-AgentButton($Parent, [string]$Text, [int]$X, [int]$Y, [int]$Width, [int]$Height, [bool]$Primary=$false) {
    $button = New-Object Windows.Forms.Button
    $button.Text = $Text; $button.SetBounds($X, $Y, $Width, $Height)
    $button.FlatStyle = 'Flat'; $button.UseVisualStyleBackColor = $false
    $button.BackColor = if ($Primary) { $accent } else { $surface }
    $button.ForeColor = [Drawing.Color]::WhiteSmoke; $button.FlatAppearance.BorderColor = $border
    if ($Primary) { $button.FlatAppearance.BorderSize = 0 }
    $button.FlatAppearance.MouseOverBackColor = [Drawing.ColorTranslator]::FromHtml($(if ($Primary) { '#6777ff' } else { '#303030' }))
    $button.Cursor = [Windows.Forms.Cursors]::Hand; $Parent.Controls.Add($button)
    return $button
}
function New-AgentCard([int]$X, [int]$Y, [int]$Width, [int]$Height) {
    $card = New-Object Windows.Forms.Panel
    $card.SetBounds($X, $Y, $Width, $Height); $card.BackColor = $surface
    $panel.Controls.Add($card)
    return $card
}
# This block only constructs controls; the synthetic Windows preview runs it with fixtures.
$buildAgentDashboard = {
$logo = New-Object Windows.Forms.PictureBox
$logo.SetBounds(24, 22, 40, 40); $logo.SizeMode = 'Zoom'
try { $logo.Image = [Drawing.Image]::FromFile((Join-Path $root 'brand\gmssh.png')) }
catch { $logo.Image = $panel.Icon.ToBitmap() }
$panel.Controls.Add($logo)
$title = New-AgentLabel $panel 'GMSSH Windows' 76 16 480 32
$title.Font = New-Object Drawing.Font('Segoe UI', 18, [Drawing.FontStyle]::Bold)
$subtitle = New-AgentLabel $panel ($state.computer+'  ·  '+$state.version+'  ·  '+$(if($preserved){'保留既有服务'}else{'本机服务管理'})) 77 52 650 24
$subtitle.ForeColor = $muted
$overall = New-AgentLabel $panel '正在读取状态' ($panel.ClientSize.Width-280) 28 252 28
$overall.TextAlign = 'MiddleRight';$overall.Anchor='Top, Right'
$sshCard = New-AgentCard 24 94 328 100
$sshPort=22
try{$sshPort=(Get-GMSSHConnectionInfo).sshPort}catch{}
$sshTitle = New-AgentLabel $sshCard ('SSH 服务 · TCP '+$sshPort) 16 12 296 22
$sshStatus = New-AgentLabel $sshCard '正在读取…' 16 42 296 28
$sshStatus.Font = New-Object Drawing.Font('Segoe UI', 14, [Drawing.FontStyle]::Bold)
$sshHint=New-AgentLabel $sshCard '共享密码 / 手动 SSH 通道' 16 74 296 20;$sshHint.ForeColor=$muted
$desktopCard = New-AgentCard 364 94 328 100
$desktopTitle = New-AgentLabel $desktopCard '桌面服务' 16 12 296 22
$desktopStatus = New-AgentLabel $desktopCard '正在读取…' 16 42 296 28
$desktopStatus.Font = New-Object Drawing.Font('Segoe UI', 14, [Drawing.FontStyle]::Bold)
$desktopHint=New-AgentLabel $desktopCard '服务运行不代表控制器已获桌面权限' 16 74 296 20;$desktopHint.ForeColor=$muted
$connectCard = New-AgentCard 704 94 328 100
$connectTitle = New-AgentLabel $connectCard 'GMSSH 接入服务' 16 12 296 22
$connectStatus = New-AgentLabel $connectCard '正在读取…' 16 42 296 28
$connectStatus.Font = New-Object Drawing.Font('Segoe UI', 14, [Drawing.FontStyle]::Bold)
$connectHint=New-AgentLabel $connectCard '连接码、独立控制器与权限管理' 16 74 296 20;$connectHint.ForeColor=$muted
$serviceGrid=New-Object Windows.Forms.TableLayoutPanel
$serviceGrid.SetBounds(18,94,($panel.ClientSize.Width-40),100);$serviceGrid.Anchor='Top, Left, Right';$serviceGrid.ColumnCount=3;$serviceGrid.RowCount=1
for($column=0;$column -lt 3;$column++){[void]$serviceGrid.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Percent',([single](100.0/3)))))}
$panel.Controls.Add($serviceGrid)
$column=0
foreach($card in @($sshCard,$desktopCard,$connectCard)){
    $card.Margin=New-Object Windows.Forms.Padding(6,0,6,0)
    foreach($label in $card.Controls){$label.Anchor='Top, Left, Right'}
    $serviceGrid.Controls.Add($card,$column,0);$column++
    $card.Dock='Fill'
}
$mainTabs=New-Object Windows.Forms.TabControl
$mainTabs.SetBounds(20,212,($panel.ClientSize.Width-44),($panel.ClientSize.Height-232));$mainTabs.Anchor='Top, Bottom, Left, Right';$mainTabs.Padding=New-Object Drawing.Point(22,8)
$controllersTab=New-Object Windows.Forms.TabPage;$controllersTab.Text='控制器与权限';$controllersTab.BackColor=$background
$overviewTab=New-Object Windows.Forms.TabPage;$overviewTab.Text='服务与接入';$overviewTab.BackColor=$background;$overviewTab.AutoScroll=$true
$mainTabs.TabPages.Add($controllersTab);$mainTabs.TabPages.Add($overviewTab);$panel.Controls.Add($mainTabs)
$mainTabs.SelectedTab=$overviewTab
$details=New-Object Windows.Forms.Panel;$details.SetBounds(0,0,980,558);$overviewTab.Controls.Add($details)
$machineName = New-AgentLabel $details '本机接入信息' 24 20 700 30
$machineName.Font = New-Object Drawing.Font('Segoe UI', 14, [Drawing.FontStyle]::Bold)
$ipCaption = New-AgentLabel $details 'IPv4 / IPv6' 24 66 132 24;$ipCaption.ForeColor=$muted
$addressesLabel=New-AgentLabel $details '正在读取…' 160 66 794 42
$accountCaption=New-AgentLabel $details '连接账号' 24 118 132 24;$accountCaption.ForeColor=$muted
$role=if($state.accountRole -eq 'Administrator'){'管理员'}else{'已有账号'}
$accountLabel=New-AgentLabel $details ($state.username+'（'+$role+'）') 160 118 794 24
$passwordNote=if($preserved){'保留既有账号与服务；GMSSH 不修改原密码。暂停接入只关闭 GMSSH 通道。'}elseif($state.unifiedPassword){'SSH 与桌面使用同一连接密码。'}else{'SSH 与桌面使用各自的密码。'}
$passwordHint=New-AgentLabel $details $passwordNote 24 158 930 40;$passwordHint.ForeColor=$muted
$passwordLabel=if($preserved){'更新接入凭据'}elseif($state.unifiedPassword){'修改连接密码'}else{'修改桌面密码'}
$copyLabel=if($preserved){'创建接入授权'}elseif($withConnectionCode){'复制连接码'}else{'复制连接信息'}
$copy=New-AgentButton $details $copyLabel 24 212 216 38 $true
$share=New-AgentButton $details $(if($preserved){'授权与二维码'}else{'二维码分享'}) 252 212 216 38
$change=New-AgentButton $details $passwordLabel 480 212 216 38
$sessionsButton=New-AgentButton $details '管理控制器权限' 708 212 246 38
$capabilityText=if($preserved){'新建授权默认只允许查看桌面；终端、文件和键鼠请在“控制器与权限”中明确选择并保存。'}elseif($withConnectionCode){'连接码可反复使用，仅交给信任的人。独立授权控制器的权限在另一页单独管理。'}else{'键鼠、文本剪贴板通过桌面端；文件通过 SSH。可用性以控制端连接为准。'}
$capabilityNote=New-AgentLabel $details $capabilityText 24 264 930 40;$capabilityNote.ForeColor=$muted
$startButton=New-AgentButton $details $(if($preserved){'启用 GMSSH 接入'}else{'启动后台服务'}) 24 320 216 36
$stopButton=New-AgentButton $details $(if($preserved){'暂停 GMSSH 接入'}else{'停止后台服务'}) 252 320 216 36
$checkButton=New-AgentButton $details '接入自检' 480 320 216 36
$closeHint=New-AgentLabel $details '关闭窗口后服务继续运行' 708 324 246 28;$closeHint.ForeColor=$muted
$pingStatus=New-AgentLabel $details 'ping（IPv4 / IPv6）：正在读取…' 24 378 430 42;$pingStatus.ForeColor=$muted
$ipv6Button=New-AgentButton $details 'IPv6 接入' 480 378 216 34;$ipv6Button.Visible=[bool]$state.unifiedPassword
$pingButton=New-AgentButton $details '允许 ping' 708 378 246 34
$activityTitle=New-AgentLabel $details '最近操作 · 仅本次托盘会话' 24 442 930 24
$activity=New-Object Windows.Forms.TextBox
$activity.SetBounds(24,476,930,60);$activity.Multiline=$true;$activity.ReadOnly=$true;$activity.TabStop=$false;$activity.ScrollBars='Vertical'
$activity.BorderStyle='None';$activity.BackColor=$surface;$activity.ForeColor=$muted;$activity.Font=New-Object Drawing.Font('Segoe UI',9);$details.Controls.Add($activity)
$tooltip=New-Object Windows.Forms.ToolTip
$tooltip.SetToolTip($pingButton,'允许任何来源向本机发送 IPv4 / IPv6 ping 回显请求。仅管理 GMSSH 自身的回显规则；实际可达性仍以控制端测试为准。')
$tooltip.SetToolTip($ipv6Button,'局域网 IPv6 自动支持；跨网段时指定允许接入的管理端 IPv6 来源。')
}
. $buildAgentDashboard
$ipv6Button.Add_Click({ Invoke-AgentAction IPv6Access })
$script:lastServiceStatus = ''
$script:lastStatusError = ''
function Add-AgentActivity([string]$Message) {
    $activity.Lines = @(@($activity.Lines | Select-Object -Last 7) + ([DateTime]::Now.ToString('HH:mm:ss') + '  ' + $Message))
    $activity.SelectionStart = $activity.TextLength; $activity.ScrollToCaret()
}
function Set-ServiceLabel($Label, $Service) {
    $Label.Text = if (-not $Service) { '未安装' } else { switch ([string]$Service.Status) {
        Running { '运行中' }; Stopped { '已停止' }; StartPending { '正在启动' }; StopPending { '正在停止' }; default { [string]$Service.Status }
    } }
    $Label.ForeColor = if ($Service -and $Service.Status -eq 'Running') { $online } else { $warning }
}
function Refresh-Status {
    try {
        $ssh = Get-Service sshd -ErrorAction SilentlyContinue
        $desktop = Get-Service RustDesk -ErrorAction SilentlyContinue
        $addresses = @(Get-GMSSHAddresses)
        $addressesLabel.Text = if ($addresses.Count) { $addresses -join ', ' } else { '未发现可用的 IPv4 / IPv6 地址' }
        $tooltip.SetToolTip($addressesLabel,($addresses -join "`r`n"))
        Set-ServiceLabel $sshStatus $ssh; Set-ServiceLabel $desktopStatus $desktop
        $codeHealth = if (-not $withConnectionCode) { [pscustomobject]@{ready=$true;state='手动接入';detail='此安装保留手动连接'} }
            elseif (Get-Command Get-GMSSHConnectHealth -ErrorAction SilentlyContinue) { Get-GMSSHConnectHealth $root $dataRoot }
            else { [pscustomobject]@{ready=$false;state='组件待修复';detail='请运行本版本的升级 / 修复以补齐连接码组件'} }
        $connectStatus.Text = $codeHealth.state
        $connectStatus.ForeColor = if ($codeHealth.ready) { $online } else { $warning }
        $tooltip.SetToolTip($connectStatus,$codeHealth.detail)
        if($controllerView -and -not $codeHealth.ready){
            $controllerView.editor.ready=$false
            $controllerView.editor.message='接入服务未就绪。已保留表单选择；服务恢复后请刷新核对。'
            & $controllerView.populate
        }
        $ready = $ssh.Status -eq 'Running' -and $desktop.Status -eq 'Running' -and $codeHealth.ready
        $overall.Text = if ($ready) { '服务运行中 · 权限单独管理' } elseif ($codeHealth.state -eq '未启用') { '连接码待启用' } else { '部分服务未就绪' }
        $overall.ForeColor = if ($ready) { $online } else { $warning }
        $tray.Text = 'GMSSH Windows · ' + $overall.Text
        $connectHint.Text = if($codeHealth.ready){'管理服务就绪 · 控制器权限单独保存'}else{$codeHealth.detail}
        $startButton.Enabled = $start.Enabled = [bool]($ssh -and $desktop -and ($ssh.Status -ne 'Running' -or $desktop.Status -ne 'Running' -or $codeHealth.state -eq '未就绪'))
        $stopButton.Enabled = $stop.Enabled = [bool]($ssh -and $desktop -and ($ssh.Status -eq 'Running' -or $desktop.Status -eq 'Running' -or ($state.unifiedPassword -and $codeHealth.ready)))
        if($preserved){$startButton.Enabled=$start.Enabled=-not $codeHealth.ready;$stopButton.Enabled=$stop.Enabled=$codeHealth.ready}
        $current = 'SSH：' + $sshStatus.Text + '；桌面：' + $desktopStatus.Text + '；连接码：' + $connectStatus.Text + '。'
        if ($current -cne $script:lastServiceStatus) { Add-AgentActivity $current; $script:lastServiceStatus = $current }
        $script:lastStatusError = ''
    } catch {
        $overall.Text = '状态读取失败'; $overall.ForeColor = $warning
        foreach($label in @($sshStatus,$desktopStatus,$connectStatus)){$label.Text='状态未知';$label.ForeColor=$warning}
        $connectHint.Text='请运行接入自检或稍后刷新'
        if($controllerView){$controllerView.editor.ready=$false;& $controllerView.populate}
        $tray.Text = 'GMSSH Windows · 状态读取失败'
        $startButton.Enabled = $start.Enabled = $false
        $stopButton.Enabled = $stop.Enabled = $false
        if (-not $script:lastStatusError) { Add-AgentActivity '状态读取未完成，请检查本机网络和服务。'; $script:lastStatusError = 'failed' }
    }
    try {
        $ping = Get-GMSSHPingStatus
        $pingStatus.Text = 'GMSSH ping（IPv4 / IPv6）：'+$ping.state
        $pingButton.Text = $pingMenu.Text = if ($ping.enabled) { '关闭 ping' } else { '允许 ping' }
        $pingButton.Enabled = $pingMenu.Enabled = $true
    } catch {
        $pingStatus.Text = 'ping 规则无法核对，请运行升级 / 修复或检查防火墙'
        $pingButton.Enabled = $pingMenu.Enabled = $false
    }
}
function Invoke-AgentAction([string]$Name) {
    if($script:agentActionBusy){return $false}
    $script:agentActionBusy=$true
    $operation=$null;$panelWasEnabled=$panel.Enabled;$menuWasEnabled=$menu.Enabled
    try {
        $panel.Enabled=$menu.Enabled=$false;$panel.UseWaitCursor=$true
        Add-AgentActivity $(if($Name -eq 'EnableCode' -and $preserved){'正在等待管理员确认并验证接入凭据，请在操作窗口中完成。'}else{'正在处理操作，请查看操作窗口。'})
        $panel.Refresh()
        $arguments = '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $agentScript + '" -Action ' + $Name
        $operation = Start-Process (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $arguments -Verb RunAs -PassThru
        while(-not $operation.WaitForExit(100)){[Windows.Forms.Application]::DoEvents()}
        if($operation.ExitCode -eq 2){Add-AgentActivity '已取消，未更新保存的凭据。';Refresh-Status;return $false}
        if ($operation.ExitCode -ne 0) {
            Add-AgentActivity '操作未完成，详情请查看操作窗口提示。'
            Refresh-Status
            return $false
        }
        Add-AgentActivity $(switch ($Name) { IPv6Access { 'IPv6 接入设置已关闭，保存结果见设置窗口提示。' }; EnablePing { '已允许 IPv4 / IPv6 ping 回显请求。' }; DisablePing { 'GMSSH 的 ping 回显规则已关闭。' }; Start { '启动服务操作已完成。' }; Stop { '停止服务操作已完成。' }; Check { '接入自检已完成；检查结果见自检窗口。' }; EnableCode { if($preserved){'Windows 账号与桌面验证通过，接入凭据已更新。'}else{'长效连接码已启用。'} }; ResetCode { '连接码设置窗口已关闭。' }; default { '密码窗口已关闭；修改结果见窗口提示。' } })
        Refresh-Status
        return $true
    } catch {
        Add-AgentActivity '操作未完成，请检查管理员授权和服务状态。'
        [void][Windows.Forms.MessageBox]::Show('操作未完成，请检查管理员授权和服务状态。', 'GMSSH Windows')
        Refresh-Status
        return $false
    } finally {$script:agentActionBusy=$false;$panel.UseWaitCursor=$false;$panel.Enabled=$panelWasEnabled;$menu.Enabled=$menuWasEnabled;if($operation){$operation.Dispose()}}
}
function Show-Panel {
    Refresh-Status
    $panel.Show()
    $panel.WindowState = 'Normal'
    $panel.Activate()
}
$open = $menu.Items.Add('打开管理面板'); $open.Add_Click({ Show-Panel })
$aiPause=$menu.Items.Add('暂停 AI 桌面控制')
$aiPause.CheckOnClick=$false
$aiPause.Add_Click({
    try{
        if(Test-Path -LiteralPath $aiPausePath){Remove-Item -LiteralPath $aiPausePath -Force}
        else{[void][IO.Directory]::CreateDirectory((Split-Path $aiPausePath));[IO.File]::WriteAllText($aiPausePath,'paused')}
        $aiPause.Text=if(Test-Path -LiteralPath $aiPausePath){'恢复 AI 桌面控制'}else{'暂停 AI 桌面控制'}
        Add-AgentActivity $(if(Test-Path -LiteralPath $aiPausePath){'已暂停 AI 桌面控制。'}else{'已恢复 AI 桌面控制。'})
    }catch{Add-AgentActivity 'AI 控制状态未能修改。'}
})
$aiPause.Text=if(Test-Path -LiteralPath $aiPausePath){'恢复 AI 桌面控制'}else{'暂停 AI 桌面控制'}
$controllerView=$null
$updateRuntime=$null
$updateModule=Join-Path $root 'update-runtime.ps1'
$updateConfiguration=$null
$updateConfigurationPath=Join-Path $root 'update-development.json'
if(Test-Path -LiteralPath $updateConfigurationPath -PathType Leaf){
    try{if((Get-Item -LiteralPath $updateConfigurationPath).Length -le 65536){$updateConfiguration=Get-Content -LiteralPath $updateConfigurationPath -Raw | ConvertFrom-Json}}catch{}
}
if(Test-Path -LiteralPath $updateModule -PathType Leaf){
    . $updateModule
    $updateRuntime=New-GMSSHUpdateRuntime $updateConfiguration
}
if (Test-Path (Join-Path $root 'controller-panel.ps1')) {
    . (Join-Path $root 'controller-panel.ps1')
    $controllerView=New-GMSSHControllersView $controllersTab
    $sessionsMenu=$menu.Items.Add('控制器与权限');$sessionsMenu.Add_Click({Show-GMSSHControllers})
    $sessionsButton.Add_Click({Show-GMSSHControllers})
    $mainTabs.Add_SelectedIndexChanged({
        if($mainTabs.SelectedTab -eq $controllersTab -and $controllerView.editor.observed -eq '尚未读取'){& $controllerView.refreshAction}
    })
} else {
    $sessionsButton.Enabled=$false
    [void](New-AgentLabel $controllersTab '独立授权组件缺失，请运行升级 / 修复。现有服务保持不变。' 24 24 920 48)
}
$password = $menu.Items.Add($passwordLabel); $password.Add_Click({ if($preserved){Invoke-AgentAction EnableCode}else{Invoke-AgentAction Password} })
function Get-GMSSHUpdatePreparationMessage($Snapshot) {
    switch -CaseSensitive ($Snapshot.phase){
        'not-configured' {return '尚未配置增强版更新。'}
        'preparing' {return '正在后台下载并校验更新包。'}
        'cancelling' {return '正在取消本次更新准备，请稍候。'}
        'cancelled' {return '本次更新准备已取消，可以手动重新准备。'}
        'prepared' {return ('更新包已校验：'+$Snapshot.release)}
    }
    switch -CaseSensitive ($Snapshot.code){
        'UPDATE_NOT_CONFIGURED' {return '尚未配置增强版更新，请先核对更新配置。'}
        'UPDATE_UNTRUSTED' {return '更新来源或签名未通过验证，请核对已配置的兼容更新源。'}
        'UPDATE_INVALID' {return '更新数据或校验回执无效，请核对兼容包后重新准备。'}
        'UPDATE_INCOMPATIBLE' {return '此更新与当前平台或版本不兼容，请使用匹配的兼容包。'}
        'UPDATE_REPLAY' {return '此更新版本低于已接受的版本，请获取较新的兼容更新包。'}
        'UPDATE_BUSY' {return '已有其他更新准备占用缓存，请等待结束后手动重试。'}
        'UPDATE_EXPIRED' {return '更新清单已过期，请获取新的更新清单后重试。'}
        'UPDATE_RECOVERY_REQUIRED' {return '上次更新尚未完成，请先确认恢复结果。'}
        'UPDATE_TIMEOUT' {return '更新准备超时，已结束本次准备，请检查连接后手动重试。'}
        'UPDATE_UNAVAILABLE' {return '更新准备组件未能运行，请检查兼容更新组件。'}
        'UPDATE_CANCEL_FAILED' {return '尚未确认取消，请查看当前状态后重试。'}
        default {return '更新准备未完成，请核对更新源和本机空间后手动重试。'}
    }
}
$updateStatus=$menu.Items.Add('增强版更新状态')
$updateStatus.Add_Click({
    if(-not $updateRuntime){[void][Windows.Forms.MessageBox]::Show('此安装尚无增强版更新组件，请使用兼容升级 / 修复包。现有服务可继续使用。','GMSSH 更新');return}
    $core=$null
    try{$reply=Invoke-GMSSHConnectHelper -ProgramRoot $root -DataRoot $dataRoot -Operation manage -InputJson '{"action":"maintenance-status"}' | ConvertFrom-Json;if($reply.ok){$core=$reply.result}}catch{}
    $snapshot=Get-GMSSHUpdateRuntimeSnapshot $updateRuntime $controllerView.editor ([bool]$script:agentActionBusy) $core
    $message=Get-GMSSHUpdatePreparationMessage $snapshot
    $message+="`r`n自动安装关闭。任务状态未完整确认时，会延后切换。"
    $labels=@{terminal='终端';transfer='文件传输';backup='备份';pairing='配对';permissions='权限编辑';'ai-command'='AI 命令';'ai-desktop'='AI 桌面操作';configuration='配置保存';ui='界面操作';'external-sessions'='其他连接';experiment='实验任务';desktop='桌面会话';requests='正在处理的请求'}
    if($snapshot.blocked.Count){$message+="`r`n待确认或忙碌："+(@($snapshot.blocked | ForEach-Object {if($labels.ContainsKey($_)){$labels[$_]}else{'其他任务'}}) -join '、')}
    [void][Windows.Forms.MessageBox]::Show($message,'GMSSH 更新')
})
if($updateRuntime -and $updateConfiguration -and $updateConfiguration.enabled -eq $true){
    $updatePrepare=$menu.Items.Add('准备已配置的增强版更新')
    $updatePrepare.Add_Click({try{Start-GMSSHUpdatePreparation $updateRuntime;Add-AgentActivity '正在后台准备并校验更新包。'}catch{Add-AgentActivity (Get-GMSSHUpdatePreparationMessage ([pscustomobject]@{phase='failed';code=$_.Exception.Message}))}})
    $updateCancel=$menu.Items.Add('取消本次更新准备')
    $updateCancel.Enabled=$false
    $updateCancel.Add_Click({
        try{
            if(Stop-GMSSHUpdatePreparation $updateRuntime){Add-AgentActivity '已请求取消本次更新准备。'}
            else{Add-AgentActivity '本次更新准备已结束，状态已刷新。'}
        }catch{Add-AgentActivity '尚未确认取消，请查看更新状态后重试。'}
    })
    $menu.Add_Opening({
        Update-GMSSHPreparationStatus $updateRuntime
        $updatePrepare.Enabled=-not [bool]$updateRuntime.process
        $updateCancel.Enabled=[bool]($updateRuntime.process -and $updateRuntime.phase -ne 'cancelling')
    })
}
if ($withConnectionCode) { $resetCode = $menu.Items.Add('重置连接码'); $resetCode.Add_Click({ Invoke-AgentAction ResetCode }) }
$publicCopy = $menu.Items.Add('复制普通连接信息（不含密码）')
$publicCopy.Add_Click({ try { [Windows.Forms.Clipboard]::SetText(((Get-GMSSHConnectionInfo) | ConvertTo-Json -Depth 5)); Add-AgentActivity '公开连接信息已复制，不含连接码或密码。' } catch { Add-AgentActivity '公开连接信息无法复制。' } })
if($preserved){
    $sshCode=$menu.Items.Add('复制 SSH 接入码（桌面需单独认证）')
    $sshCode.Add_Click({try{[Windows.Forms.Clipboard]::SetText((Get-GMSSHConnectCode $root $dataRoot))}catch{[void][Windows.Forms.MessageBox]::Show('请先更新接入凭据，再复制 SSH 接入码。','GMSSH Windows')}})
}
$qrMenu = $menu.Items.Add('二维码分享'); $qrMenu.Add_Click({ Show-ConnectionQR })
if($preserved){$qrMenu.Text='SSH 接入码二维码（桌面单独认证）'}
if (-not $preserved -and $state.managedAccountSid -and -not $state.unifiedPassword) {
    $sshPassword = $menu.Items.Add('修改 SSH 密码'); $sshPassword.Add_Click({ Invoke-AgentAction SSHPassword })
    $sshChange = New-AgentButton $details '修改 SSH 密码' 708 118 246 30
    $sshChange.Font = New-Object Drawing.Font('Segoe UI', 9)
    $sshChange.Add_Click({ Invoke-AgentAction SSHPassword })
}
[void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
$start = $menu.Items.Add('启动后台服务'); $start.Add_Click({ Invoke-AgentAction Start })
$stop = $menu.Items.Add('停止后台服务'); $stop.Add_Click({ Invoke-AgentAction Stop })
if($preserved){$start.Text='启用 GMSSH 接入';$stop.Text='暂停 GMSSH 接入'}
$check = $menu.Items.Add('接入自检（管理员）'); $check.Add_Click({ Invoke-AgentAction Check })
$pingMenu = $menu.Items.Add('允许 ping')
if ($state.unifiedPassword) { $ipv6Menu=$menu.Items.Add('IPv6 接入设置');$ipv6Menu.Add_Click({ Invoke-AgentAction IPv6Access }) }
function Invoke-PingToggle {
    try { $ping = Get-GMSSHPingStatus; Invoke-AgentAction $(if ($ping.enabled) { 'DisablePing' } else { 'EnablePing' }) }
    catch { Add-AgentActivity 'ping 规则无法核对，未修改防火墙。' }
}
$pingMenu.Add_Click({ Invoke-PingToggle }); $pingButton.Add_Click({ Invoke-PingToggle })
[void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
if(Test-Path (Join-Path $root 'uninstall-windows.ps1')){
    $uninstallMenu=$menu.Items.Add('卸载 GMSSH（系统设置）')
    $uninstallMenu.Add_Click({try{Start-Process 'ms-settings:appsfeatures'}catch{Show-GMSSHNotice '卸载 GMSSH' '请打开 Windows 设置 → 应用 → 已安装的应用，选择 GMSSH Windows → 卸载。' 'Information'}})
}
$exit = $menu.Items.Add('退出托盘（服务继续运行）'); $exit.Add_Click({ $context.ExitThread() })
$tray.Add_DoubleClick({ Show-Panel })
$panel.Add_FormClosing({
    param($sender,$event)
    $event.Cancel = $true
    if($controllerView){Clear-GMSSHControllerShare $controllerView.editor;& $controllerView.render}
    $panel.Hide()
})
$change.Add_Click({ if($preserved){Invoke-AgentAction EnableCode}else{Invoke-AgentAction Password} })
function Show-ConnectionQR {
    $form = $null; $picture = $null; $stream = $null; $bytes = $null; $image = $null; $code = $null
    try {
        if ($withConnectionCode) {
            try { $code = Get-GMSSHConnectCode $root $dataRoot }
            catch { if (-not (Invoke-AgentAction EnableCode)) { return }; $code = Get-GMSSHConnectCode $root $dataRoot }
        } else { $code = (Get-GMSSHConnectionInfo) | ConvertTo-Json -Depth 5 -Compress }
        $encoded = Invoke-GMSSHConnectHelper -ProgramRoot $root -DataRoot $dataRoot -Operation qr -InputJson (@{text=$code} | ConvertTo-Json -Compress)
        $bytes = [Convert]::FromBase64String($encoded)
        $stream = [IO.MemoryStream]::new($bytes,$false)
        $image = [Drawing.Image]::FromStream($stream)
        $form = New-Object Windows.Forms.Form
        $form.Text = 'GMSSH Windows · 二维码分享'; $form.ClientSize = New-Object Drawing.Size(560,716)
        $form.StartPosition = 'CenterParent'; $form.FormBorderStyle = 'FixedDialog'; $form.MaximizeBox = $false
        $form.BackColor = $background; $form.ForeColor = [Drawing.Color]::White
        if ($brandIcon) { $form.Icon = $brandIcon }
        $heading = New-AgentLabel $form '扫描二维码，添加这台电脑' 24 16 512 32
        $heading.Font = New-Object Drawing.Font('Segoe UI',16,[Drawing.FontStyle]::Bold)
        $device = New-AgentLabel $form ($state.computer+' · '+$state.username) 24 54 512 24
        $device.ForeColor = $muted
        $picture = New-Object Windows.Forms.PictureBox
        $picture.SetBounds(24,90,512,512); $picture.SizeMode = 'Zoom'; $picture.BackColor = [Drawing.Color]::White
        $picture.Image = New-Object Drawing.Bitmap($image); $form.Controls.Add($picture)
        $description = if ($withConnectionCode) { '二维码等同长效连接码，只分享给可信任的人。更新接入凭据或重置连接码后，旧二维码失效。' } else { '二维码包含公开连接配置，不含密码。管理端识别后需输入现有 SSH 密码。' }
        $note = New-AgentLabel $form $description 24 612 512 40; $note.ForeColor = $muted
        $copyImage = New-AgentButton $form '复制二维码' 24 662 164 34 $true
        $saveImage = New-AgentButton $form '保存图片' 200 662 164 34
        $done = New-AgentButton $form '关闭' 376 662 160 34
        $copyImage.Add_Click({ [Windows.Forms.Clipboard]::SetImage($picture.Image) })
        $saveImage.Add_Click({
            $save = New-Object Windows.Forms.SaveFileDialog
            try {
                $save.Title = '保存 GMSSH 连接二维码'; $save.Filter = 'PNG 图片 (*.png)|*.png'; $save.FileName = 'GMSSH-connection-QR.png'
                if ($save.ShowDialog($form) -eq [Windows.Forms.DialogResult]::OK) { $picture.Image.Save($save.FileName,[Drawing.Imaging.ImageFormat]::Png) }
            } finally { $save.Dispose() }
        })
        $done.Add_Click({ $form.Close() }); $form.CancelButton = $done
        Add-AgentActivity '二维码已在本机生成，可用管理端扫描或识别图片。'
        [void]$form.ShowDialog($panel)
    } catch {
        [void][Windows.Forms.MessageBox]::Show('二维码暂不可用，或连接信息过长。请使用复制连接码／连接信息，必要时运行升级 / 修复。','GMSSH Windows')
    } finally {
        if ($picture -and $picture.Image) { $picture.Image.Dispose() }
        if ($form) { $form.Dispose() }; if ($image) { $image.Dispose() }; if ($stream) { $stream.Dispose() }
        if ($bytes) { [Array]::Clear($bytes,0,$bytes.Length) }; $code = $null; $encoded = $null
    }
}
$share.Add_Click({ if($preserved){if((Get-GMSSHConnectHealth $root $dataRoot).ready -or (Invoke-AgentAction EnableCode)){Show-GMSSHControllers}}else{Show-ConnectionQR} })
$copy.Add_Click({
    try {
        if($preserved){
            if(-not (Get-GMSSHConnectHealth $root $dataRoot).ready){if(-not (Invoke-AgentAction EnableCode)){return}}
            Show-GMSSHControllers
            return
        }
        if ($withConnectionCode) {
            [void](Get-GMSSHConnectHelper $root)
            try { $code = Get-GMSSHConnectCode $root $dataRoot }
            catch { if (-not (Invoke-AgentAction EnableCode)) { return }; $code = Get-GMSSHConnectCode $root $dataRoot }
            [Windows.Forms.Clipboard]::SetText($code); $code=$null
            Add-AgentActivity '长效连接码已复制，可在管理端粘贴添加。'
        } else {
            [Windows.Forms.Clipboard]::SetText(((Get-GMSSHConnectionInfo) | ConvertTo-Json -Depth 5))
            Add-AgentActivity '公开连接信息已复制，不含密码。'
        }
    } catch { Add-AgentActivity '连接信息尚未生成或无法复制。'; [void][Windows.Forms.MessageBox]::Show('连接码暂不可用，请检查当前连接密码或运行升级 / 修复。也可从托盘复制普通连接信息后手动添加。', 'GMSSH Windows') }
})
$startButton.Add_Click({ Invoke-AgentAction Start }); $stopButton.Add_Click({ Invoke-AgentAction Stop })
$checkButton.Add_Click({ Invoke-AgentAction Check })
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 5000; $timer.Add_Tick({ Refresh-Status; Start-AIWorker; if($updateRuntime){Update-GMSSHPreparationStatus $updateRuntime} }); $timer.Start()
try {
    $startup = Get-GMSSHStartupStatus
    $local = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'GMSSHWindowsBridge'
    New-Item -ItemType Directory -Path $local -Force | Out-Null
    $startup | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $local 'startup-status.json') -Encoding UTF8
    Get-GMSSHConnectionInfo | ConvertTo-Json -Depth 5 | Set-Content (Join-Path ([Environment]::GetFolderPath('Desktop')) 'GMSSH-connection.json') -Encoding UTF8
    Add-AgentActivity '登录自启检查已完成，桌面连接信息已刷新。'
} catch { Add-AgentActivity '启动检查或连接信息导出未完成，可从托盘运行接入自检。' }
try { Start-AIWorker; Refresh-Status; [Windows.Forms.Application]::Run($context) }
finally {
    if($updateRuntime){Close-GMSSHUpdateRuntime $updateRuntime}
    if($script:aiWorker){try{if(-not $script:aiWorker.HasExited){$script:aiWorker.Kill()}}catch{};$script:aiWorker.Dispose()}
    $timer.Dispose(); $tray.Visible = $false; $tray.Dispose(); $tooltip.Dispose()
    $logo.Image.Dispose(); $panel.Dispose()
    if ($brandIcon) { $brandIcon.Dispose() }
    $mutex.ReleaseMutex(); $mutex.Dispose()
}
