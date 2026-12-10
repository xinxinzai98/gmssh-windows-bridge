#requires -Version 5.1
[CmdletBinding()]
param([switch]$CheckOnly,[string]$OutputDirectory)
# Runs the real control constructors with synthetic data only. Never launches the tray,
# reads installed state, invokes the connect executable, or performs a system action.
$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('gmssh-ui-'+[guid]::NewGuid().ToString('N'))
$panel=$null;$brandIcon=$null;$logo=$null;$tooltip=$null
function Assert($value,[string]$message){if(-not $value){throw $message}}
try {
    [void][IO.Directory]::CreateDirectory($fixture)
    $root=$fixture;$dataRoot=Join-Path $fixture 'synthetic-only'
    '{"controllerProtocol":2,"fileReadOnlyProtocol":1}' | Set-Content (Join-Path $fixture 'connect-payload.json') -Encoding UTF8
    $state=[pscustomobject]@{computer='DESKTOP-DEMO';version='a40 · UI preview';username='DemoUser';accountRole='Administrator';unifiedPassword=$false}
    $preserved=$true;$withConnectionCode=$true
    $tray=[pscustomobject]@{Icon=[Drawing.SystemIcons]::Application}
    $script:writes=0;$script:offline=$false
    $script:fixtureControllers=@(
        [pscustomobject]@{id='demo-mac';name='Mac 工作台';permissions=[pscustomobject]@{view=$true;input=$true;clipboard=$true;files=$true;terminal=$false;power=$false}},
        [pscustomobject]@{id='demo-files';name='资料读取电脑';permissions=[pscustomobject]@{files_read=$true}})
    function Set-GMSSHDarkTitleBar($Form){}
    function Get-GMSSHConnectHelper($ProgramRoot){'synthetic-only'}
    function Get-GMSSHConnectionInfo{param($DataRoot);[pscustomobject]@{sshPort=22;addresses=@('192.0.2.22')}}
    function Invoke-GMSSHConnectHelper {
        param($ProgramRoot,$DataRoot,$Operation,$InputJson)
        $request=$InputJson | ConvertFrom-Json
        Assert ($Operation -eq 'manage') 'Unexpected helper operation'
        if($request.action -ne 'list'){$script:writes++;throw 'No write is allowed in this preview'}
        if($script:offline){throw 'Synthetic offline'}
        @{ok=$true;result=@{controllers=$script:fixtureControllers;sessions=@(@{id='demo-channel';controllerId='demo-mac';name='Mac 工作台';kind='desktop';state='connected';address='192.0.2.10';started='2026-10-25T06:00:00Z'})}} | ConvertTo-Json -Depth 8 -Compress
    }
    $source=Join-Path $PSScriptRoot '../gmssh_windows_bridge/gmssh-agent.ps1'
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile($source,[ref]$tokens,[ref]$errors)
    Assert (-not $errors.Count) 'Agent did not parse'
    # Execute only constructors / theme assignments from the production script.
    $variables=@('background','surface','muted','accent','border','online','warning','panel','initialWidth','initialHeight','buildAgentDashboard')
    foreach($statement in $ast.EndBlock.Statements){
        if($statement -is [Management.Automation.Language.FunctionDefinitionAst] -and $statement.Name -in @('New-AgentLabel','New-AgentButton','New-AgentCard')){
            . ([scriptblock]::Create($statement.Extent.Text))
        } elseif($statement -is [Management.Automation.Language.AssignmentStatementAst]){
            $left=$statement.Left.Extent.Text
            if($left -match '^\$panel\.' -or ($left -match '^\$[a-zA-Z]+$' -and $left.Substring(1) -in $variables)){
                . ([scriptblock]::Create($statement.Extent.Text))
            }
        }
    }
    Assert ($panel.MinimumSize.Width -gt 300 -and $panel.MinimumSize.Height -gt 300) 'Production window size properties were not applied'
    Assert ($panel.BackColor.ToArgb() -eq $background.ToArgb()) 'Production window theme was not applied'
    . $buildAgentDashboard
    . (Join-Path $PSScriptRoot '../gmssh_windows_bridge/controller-panel.ps1')
    $view=New-GMSSHControllersView $controllersTab
    $sshStatus.Text=$desktopStatus.Text=$connectStatus.Text='运行中'
    $sshStatus.ForeColor=$desktopStatus.ForeColor=$connectStatus.ForeColor=$online
    $overall.Text='服务运行中 · 权限单独管理';$overall.ForeColor=$online
    $addressesLabel.Text='192.0.2.22 · 2001:db8::22';$pingStatus.Text='GMSSH ping：保持现有设置'
    $activity.Text='14:30:00  合成界面预览，所有系统操作均未接线。'
    $mainTabs.SelectedTab=$controllersTab
    & $view.refreshAction
    [void](Select-GMSSHController $view.editor 'demo-mac');& $view.populate
    $panel.Show();[Windows.Forms.Application]::DoEvents()
    Assert ($sshStatus.Width -gt 20 -and $desktopStatus.Width -gt 20 -and $connectStatus.Width -gt 20) ('Service labels collapsed: '+$sshStatus.Width+','+$desktopStatus.Width+','+$connectStatus.Width)
    Assert ($view.list.Items.Count -eq 2 -and $view.sessions.Items.Count -eq 1) 'Real controls did not populate'
    Assert (-not $view.checks.terminal.Checked -and $view.reasons.terminal.Text.Contains('未授权')) 'Terminal presentation wrong'
    Assert (-not $view.save.Enabled) 'Unchanged native save button enabled'
    $view.checks.terminal.Checked=$true
    Assert ($view.save.Enabled -and $view.saved.Text.Contains('未保存')) 'Checkbox event not wired to draft'
    $view.confirm={param($description)$false}
    $view.save.PerformClick()
    Assert ($script:writes -eq 0 -and $view.editor.policy.terminal -and -not $view.editor.baseline.terminal) 'Native cancel mutated permissions'
    $view.cancel.PerformClick()
    Assert (-not $view.checks.terminal.Checked -and -not $view.save.Enabled) 'Native revert did not restore saved policy'
    if($OutputDirectory){
        [void][IO.Directory]::CreateDirectory($OutputDirectory)
        $bitmap=New-Object Drawing.Bitmap($panel.Width,$panel.Height)
        try{$panel.DrawToBitmap($bitmap,(New-Object Drawing.Rectangle(0,0,$panel.Width,$panel.Height)));$bitmap.Save((Join-Path $OutputDirectory 'windows-controller-ui.png'),[Drawing.Imaging.ImageFormat]::Png)}finally{$bitmap.Dispose()}
    }
    $script:offline=$true;& $view.refreshAction
    Assert (-not $view.checks.terminal.Enabled -and -not $view.save.Enabled -and $view.observed.Text.Contains('状态未知')) 'Offline native controls remained active'
    Assert ($view.list.Items.Count -eq 2) 'Offline lost stale list'
    $script:offline=$false;& $view.refreshAction
    Assert ($view.checks.terminal.Enabled -and -not $view.checks.terminal.Checked) 'Recovery enabled terminal without approval'
    foreach($size in @(@(1060,820),@(820,640),@(700,480))){
        $panel.MinimumSize=New-Object Drawing.Size(0,0)
        $panel.ClientSize=New-Object Drawing.Size($size[0],$size[1])
        $panel.PerformLayout();[Windows.Forms.Application]::DoEvents()
        Assert ($mainTabs.Right -le $panel.ClientSize.Width -and $mainTabs.Bottom -le $panel.ClientSize.Height) 'Resized tabs overflowed the window'
        Assert ($sshStatus.Width -gt 20 -and $desktopStatus.Width -gt 20 -and $connectStatus.Width -gt 20) 'Resized service labels collapsed'
        Assert ($view.host.AutoScroll -and $overviewTab.AutoScroll) 'Narrow windows cannot reach overflowing details'
    }
    # Execute the production close handler, not a copied cleanup implementation.
    $controllerView=$view
    $close=@($ast.EndBlock.Statements | Where-Object {$_.Extent.Text -match '^\$panel\.Add_FormClosing\('})
    Assert ($close.Count -eq 1) 'Production close handler missing'
    . ([scriptblock]::Create($close[0].Extent.Text))
    $view.editor.shareId='demo-mac';$view.editor.shareCode='synthetic-not-a-credential';& $view.render
    Assert $view.copy.Enabled 'Synthetic share was not available before closing'
    $panel.Close();[Windows.Forms.Application]::DoEvents()
    Assert (-not $panel.IsDisposed -and -not $panel.Visible) 'Closing the manager exited instead of hiding'
    Assert (-not $view.editor.shareCode -and -not $view.copy.Enabled -and $view.editor.selectedId -ceq 'demo-mac') 'Closing retained temporary sharing or changed authorization selection'
    Assert ($script:writes -eq 0) 'Preview sent a write request'
    'PASS: real Windows controls populated, draft/revert/cancel/offline/recovery/resize/close; no system writes.'
    if(-not $CheckOnly){[Windows.Forms.Application]::Run($panel)}
} finally {
    if($panel){$panel.Dispose()};if($tooltip){$tooltip.Dispose()};if($logo -and $logo.Image){$logo.Image.Dispose()}
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
}
