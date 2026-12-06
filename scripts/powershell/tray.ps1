#Requires -Version 5.1
<#
    Claude Office Gateway - tray icon + settings window (Windows)

    Everything the CLI can do is reachable here: change the listening/upstream
    port, apply Claude Code's settings, restart/stop the gateway, copy the URL.
#>
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClaudeOfficeGateway.ps1')

$installDir = Get-GatewayInstallDir
$script:tray = New-Object System.Windows.Forms.NotifyIcon
$script:menu = New-Object System.Windows.Forms.ContextMenuStrip
$script:statusItem = New-Object System.Windows.Forms.ToolStripMenuItem
$script:settingsItem = New-Object System.Windows.Forms.ToolStripMenuItem
$script:portItem = New-Object System.Windows.Forms.ToolStripMenuItem
$script:upstreamItem = New-Object System.Windows.Forms.ToolStripMenuItem
$script:syncItem = New-Object System.Windows.Forms.ToolStripMenuItem
$script:urlItem = New-Object System.Windows.Forms.ToolStripMenuItem
$script:logsItem = New-Object System.Windows.Forms.ToolStripMenuItem
$script:restartItem = New-Object System.Windows.Forms.ToolStripMenuItem
$script:exitItem = New-Object System.Windows.Forms.ToolStripMenuItem

function New-StatusIcon([bool]$running, [bool]$busy = $false) {
    $bitmap = New-Object System.Drawing.Bitmap 16, 16
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $graphics.Clear([System.Drawing.Color]::Transparent)

    $color = if ($busy) { [System.Drawing.Color]::FromArgb(240, 173, 78) }
             elseif ($running) { [System.Drawing.Color]::FromArgb(37, 161, 84) }
             else { [System.Drawing.Color]::FromArgb(220, 53, 69) }
    $brush = New-Object System.Drawing.SolidBrush $color
    $graphics.FillEllipse($brush, 2, 2, 12, 12)
    $brush.Dispose()
    $graphics.Dispose()

    $handle = $bitmap.GetHicon()
    $icon = [System.Drawing.Icon]::FromHandle($handle)
    $bitmap.Dispose()
    return $icon
}

function Set-TrayIcon($icon) {
    $old = $script:tray.Icon
    $script:tray.Icon = $icon
    if ($null -ne $old) { $old.Dispose() }
}

function Update-TrayStatus {
    $script:config = Get-GatewayConfig -InstallDir $installDir
    $status = Get-GatewayStatus -Config $script:config
    Set-TrayIcon (New-StatusIcon $status.Running)

    $text = if ($status.Running) { "Claude Office 网关：https://127.0.0.1:$($script:config.ListenPort)" }
            else { "Claude Office 网关：未运行（端口 $($script:config.ListenPort)）" }
    $script:tray.Text = $text.Substring(0, [Math]::Min(63, $text.Length))
    $script:statusItem.Text = $text
    $script:portItem.Text = "修改监听端口…（当前 $($script:config.ListenPort)）"
    $script:upstreamItem.Text = "修改上游端口…（当前 $($script:config.UpstreamPort)）"
}

function Show-Balloon([string]$title, [string]$message) {
    $script:tray.BalloonTipTitle = $title
    $script:tray.BalloonTipText = $message
    $script:tray.ShowBalloonTip(4000)
}

function Apply-GatewayPorts {
    param([int]$Listen, [int]$Upstream)

    $current = Get-GatewayConfig -InstallDir $installDir
    if ($Listen -eq $Upstream) { throw '监听端口不能和上游端口相同。' }
    if ($Listen -ne [int]$current.ListenPort) { Assert-PortFree -Port $Listen -SkipIfBusy ([int]$current.ListenPort) }

    Set-TrayIcon (New-StatusIcon $false $true)
    $current.ListenPort = $Listen
    $current.UpstreamPort = $Upstream
    Save-GatewayConfig -InstallDir $installDir -Config $current | Out-Null
    Write-GatewayNginxConfig -InstallDir $installDir -Config $current | Out-Null
    Test-GatewayNginxConfig -InstallDir $installDir | Out-Null
    try {
        Restart-GatewayService -Name $current.ServiceName
    } catch [System.UnauthorizedAccessException] {
        Restart-GatewayServiceElevated -InstallDir $installDir -Wait
    }
    return $current
}

function Invoke-ChangePort {
    param([ValidateSet('listen', 'upstream')][string]$Kind)

    $current = Get-GatewayConfig -InstallDir $installDir
    $form = New-Object System.Windows.Forms.Form
    $form.Text = '修改端口'
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MinimizeBox = $false
    $form.MaximizeBox = $false
    $form.ClientSize = New-Object System.Drawing.Size 380, 150

    $label = New-Object System.Windows.Forms.Label
    $label.Text = if ($Kind -eq 'listen') { "Claude for Word/PPT 访问的 HTTPS 端口（当前 $($current.ListenPort)）" } else { "上游网关端口（当前 $($current.UpstreamPort)）" }
    $label.Location = New-Object System.Drawing.Point 15, 15
    $label.AutoSize = $true
    $form.Controls.Add($label)

    $box = New-Object System.Windows.Forms.TextBox
    $box.Text = if ($Kind -eq 'listen') { [string]$current.ListenPort } else { [string]$current.UpstreamPort }
    $box.Location = New-Object System.Drawing.Point 15, 45
    $box.Width = 350
    $form.Controls.Add($box)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = '确定'
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $ok.Location = New-Object System.Drawing.Point 190, 95
    $form.Controls.Add($ok)
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = '取消'
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $cancel.Location = New-Object System.Drawing.Point 285, 95
    $form.Controls.Add($cancel)
    $form.AcceptButton = $ok
    $form.CancelButton = $cancel
    $form.TopMost = $true
    $box.SelectAll()

    if ($form.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
    $value = $box.Text.Trim()
    if (-not (Test-ValidPort $value)) {
        [System.Windows.Forms.MessageBox]::Show("「$value」 不是有效端口（1-65535）。", 'Claude Office 网关')
        return
    }

    $listen = if ($Kind -eq 'listen') { [int]$value } else { [int]$current.ListenPort }
    $upstream = if ($Kind -eq 'listen') { [int]$current.UpstreamPort } else { [int]$value }
    try {
        $saved = Apply-GatewayPorts -Listen $listen -Upstream $upstream
        Show-Balloon 'Claude Office 网关' "已生效：https://127.0.0.1:$($saved.ListenPort) → $($saved.UpstreamHost):$($saved.UpstreamPort)"
    } catch {
        [System.Windows.Forms.MessageBox]::Show("修改失败：`n$($_.Exception.Message)", 'Claude Office 网关')
    } finally {
        Update-TrayStatus
    }
}

function Show-SettingsWindow {
    $current = Get-GatewayConfig -InstallDir $installDir
    $claudeCode = Get-ClaudeCodeSettings

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'Claude Office 网关设置'
    $form.StartPosition = 'CenterScreen'
    $form.ClientSize = New-Object System.Drawing.Size 470, 330
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false

    $font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $form.Font = $font

    $y = 15
    $target = New-Object System.Windows.Forms.Label
    $target.Text = 'Claude for Word/PPT 使用的地址'
    $target.Location = New-Object System.Drawing.Point 15, $y
    $target.AutoSize = $true
    $form.Controls.Add($target)

    $y += 25
    $urlBox = New-Object System.Windows.Forms.TextBox
    $urlBox.Text = "https://127.0.0.1:$($current.ListenPort)"
    $urlBox.Location = New-Object System.Drawing.Point 15, $y
    $urlBox.Width = 330
    $urlBox.ReadOnly = $true
    $form.Controls.Add($urlBox)
    $copyButton = New-Object System.Windows.Forms.Button
    $copyButton.Text = '复制'
    $copyButton.Location = New-Object System.Drawing.Point 355, ($y - 1)
    $copyButton.Width = 90
    $copyButton.Add_Click({ Set-Clipboard -Value $urlBox.Text; $script:tray.BalloonTipText = '地址已复制' })
    $form.Controls.Add($copyButton)

    $y += 40
    $listenLabel = New-Object System.Windows.Forms.Label
    $listenLabel.Text = '监听端口（改完需要重启）'
    $listenLabel.Location = New-Object System.Drawing.Point 15, $y
    $listenLabel.AutoSize = $true
    $form.Controls.Add($listenLabel)
    $y += 22
    $listenBox = New-Object System.Windows.Forms.TextBox
    $listenBox.Text = [string]$current.ListenPort
    $listenBox.Location = New-Object System.Drawing.Point 15, $y
    $listenBox.Width = 120
    $form.Controls.Add($listenBox)

    $upstreamLabel = New-Object System.Windows.Forms.Label
    $upstreamLabel.Text = '上游端口'
    $upstreamLabel.Location = New-Object System.Drawing.Point 160, ($y - 22)
    $upstreamLabel.AutoSize = $true
    $form.Controls.Add($upstreamLabel)
    $upstreamBox = New-Object System.Windows.Forms.TextBox
    $upstreamBox.Text = [string]$current.UpstreamPort
    $upstreamBox.Location = New-Object System.Drawing.Point 160, $y
    $upstreamBox.Width = 120
    $form.Controls.Add($upstreamBox)

    $y += 40
    $ccText = if ($claudeCode -and $claudeCode.BaseUrl) {
        "Claude Code 当前指向：$($claudeCode.BaseUrl)（模型 $($claudeCode.Model)）"
    } else { '未找到 ~/.claude/settings.json' }
    $ccLabel = New-Object System.Windows.Forms.Label
    $ccLabel.Text = $ccText
    $ccLabel.Location = New-Object System.Drawing.Point 15, $y
    $ccLabel.AutoSize = $true
    $ccLabel.ForeColor = [System.Drawing.Color]::DimGray
    $form.Controls.Add($ccLabel)

    $y += 30
    $syncButton = New-Object System.Windows.Forms.Button
    $syncButton.Text = '从 Claude Code 同步'
    $syncButton.Location = New-Object System.Drawing.Point 15, $y
    $syncButton.Width = 150
    $form.Controls.Add($syncButton)

    $logsButton = New-Object System.Windows.Forms.Button
    $logsButton.Text = '打开日志'
    $logsButton.Location = New-Object System.Drawing.Point 175, $y
    $logsButton.Width = 90
    $logsButton.Add_Click({ Start-Process (Join-Path $installDir 'logs') })
    $form.Controls.Add($logsButton)

    $y += 45
    $applyButton = New-Object System.Windows.Forms.Button
    $applyButton.Text = '保存并重启'
    $applyButton.Location = New-Object System.Drawing.Point 15, $y
    $applyButton.Width = 150
    $form.Controls.Add($applyButton)

    $restartButton = New-Object System.Windows.Forms.Button
    $restartButton.Text = '仅重启网关'
    $restartButton.Location = New-Object System.Drawing.Point 175, $y
    $restartButton.Width = 110
    $form.Controls.Add($restartButton)

    $closeButton = New-Object System.Windows.Forms.Button
    $closeButton.Text = '关闭'
    $closeButton.Location = New-Object System.Drawing.Point 355, $y
    $closeButton.Width = 90
    $closeButton.Add_Click({ $form.Close() })
    $form.Controls.Add($closeButton)

    $statusLabel = New-Object System.Windows.Forms.Label
    $statusLabel.Text = ''
    $statusLabel.Location = New-Object System.Drawing.Point 15, ($y + 40)
    $statusLabel.AutoSize = $true
    $form.Controls.Add($statusLabel)

    $syncButton.Add_Click({
        try {
            if ($null -eq $claudeCode -or -not $claudeCode.UpstreamPort) { throw '没有读到 Claude Code 的 ANTHROPIC_BASE_URL。' }
            $listenBox.Text = [string]$current.ListenPort
            $upstreamBox.Text = [string]$claudeCode.UpstreamPort
            $statusLabel.Text = "已填入 $($claudeCode.BaseUrl)，点「保存并重启」生效。"
            $statusLabel.ForeColor = [System.Drawing.Color]::DimGray
        } catch {
            $statusLabel.Text = $_.Exception.Message
            $statusLabel.ForeColor = [System.Drawing.Color]::Firebrick
        }
    })

    $applyButton.Add_Click({
        try {
            if (-not (Test-ValidPort $listenBox.Text)) { throw "监听端口「$($listenBox.Text)」无效。" }
            if (-not (Test-ValidPort $upstreamBox.Text)) { throw "上游端口「$($upstreamBox.Text)」无效。" }
            $saved = Apply-GatewayPorts -Listen ([int]$listenBox.Text) -Upstream ([int]$upstreamBox.Text)
            $urlBox.Text = "https://127.0.0.1:$($saved.ListenPort)"
            $statusLabel.Text = "已生效：$($urlBox.Text) → $($saved.UpstreamHost):$($saved.UpstreamPort)"
            $statusLabel.ForeColor = [System.Drawing.Color]::ForestGreen
            Update-TrayStatus
        } catch {
            $statusLabel.Text = "失败：$($_.Exception.Message)"
            $statusLabel.ForeColor = [System.Drawing.Color]::Firebrick
            Update-TrayStatus
        }
    })

    $restartButton.Add_Click({
        try {
            Write-GatewayNginxConfig -InstallDir $installDir -Config $current | Out-Null
            Test-GatewayNginxConfig -InstallDir $installDir | Out-Null
            Restart-GatewayService -Name $current.ServiceName
            $statusLabel.Text = '已重启。'
            $statusLabel.ForeColor = [System.Drawing.Color]::ForestGreen
        } catch {
            try {
                Restart-GatewayServiceElevated -InstallDir $installDir -Wait
                $statusLabel.Text = '已通过提权重启。'
            } catch {
                $statusLabel.Text = "失败：$($_.Exception.Message)"
                $statusLabel.ForeColor = [System.Drawing.Color]::Firebrick
            }
        }
        Update-TrayStatus
    })

    [void]$form.ShowDialog()
}

# Labels are set here as well as in Update-TrayStatus: an item added to the menu
# without a Text renders as an invisible blank row.
$script:statusItem.Enabled = $false
$script:settingsItem.Text = '设置…'
$script:syncItem.Text = '按 Claude Code 配置同步'
$script:urlItem.Text = '复制 Office 地址'
$script:logsItem.Text = '打开日志目录'
$script:restartItem.Text = '重启网关'
$script:exitItem.Text = '退出托盘'

$script:settingsItem.Add_Click({ Show-SettingsWindow })
$script:portItem.Add_Click({ Invoke-ChangePort -Kind 'listen' })
$script:upstreamItem.Add_Click({ Invoke-ChangePort -Kind 'upstream' })
$script:syncItem.Add_Click({
    try {
        $cc = Get-ClaudeCodeSettings
        if ($null -eq $cc -or -not $cc.UpstreamPort) { throw '没有读到 Claude Code 的 ANTHROPIC_BASE_URL。' }
        $saved = Apply-GatewayPorts -Listen ([int](Get-GatewayConfig -InstallDir $installDir).ListenPort) -Upstream ([int]$cc.UpstreamPort)
        Show-Balloon 'Claude Office 网关' "已按 Claude Code 同步：$($saved.UpstreamHost):$($saved.UpstreamPort)"
    } catch {
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Claude Office 网关')
    } finally {
        Update-TrayStatus
    }
})
$script:urlItem.Add_Click({ Set-Clipboard -Value "https://127.0.0.1:$((Get-GatewayConfig -InstallDir $installDir).ListenPort)" })
$script:logsItem.Add_Click({ Start-Process (Join-Path $installDir 'logs') })
$script:restartItem.Add_Click({
    try {
        Test-GatewayNginxConfig -InstallDir $installDir | Out-Null
        Restart-GatewayService -Name (Get-GatewayConfig -InstallDir $installDir).ServiceName
    } catch {
        try { Restart-GatewayServiceElevated -InstallDir $installDir -Wait } catch {
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Claude Office 网关')
        }
    }
    Update-TrayStatus
})
$script:exitItem.Add_Click({
    $script:timer.Stop()
    $script:tray.Visible = $false
    $script:tray.Dispose()
    [System.Windows.Forms.Application]::Exit()
})

foreach ($item in @($script:statusItem, '-', $script:settingsItem, '-', $script:portItem, $script:upstreamItem,
                     $script:syncItem, $script:urlItem, '-', $script:logsItem, $script:restartItem, $script:exitItem)) {
    if ($item -is [string]) { [void]$script:menu.Items.Add($item) } else { [void]$script:menu.Items.Add($item) }
}

# Left-click opens the settings window, right-click shows the menu.
$script:tray.ContextMenuStrip = $script:menu
$script:tray.Add_MouseClick({
    param($sender, $eventArgs)
    if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Show-SettingsWindow }
})
$script:tray.Visible = $true

$script:timer = New-Object System.Windows.Forms.Timer
$script:timer.Interval = 30000
$script:timer.Add_Tick({ Update-TrayStatus })
$script:timer.Start()

Update-TrayStatus
[System.Windows.Forms.Application]::Run()
