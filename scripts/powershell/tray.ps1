#Requires -Version 5.1
<#
    Claude Office Gateway - tray icon

    Shows gateway health and lets you edit the listening port from the context menu:
      - Change listening port...
      - Change upstream port...
      - Copy Office URL
      - Open config folder / logs
      - Restart / Stop / Start
#>
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClaudeOfficeGateway.ps1')

$installDir = Get-GatewayInstallDir
$config = Get-GatewayConfig -InstallDir $installDir

$script:tray = New-Object System.Windows.Forms.NotifyIcon
$script:menu = New-Object System.Windows.Forms.ContextMenuStrip
$script:statusItem = New-Object System.Windows.Forms.ToolStripMenuItem
$script:portItem = New-Object System.Windows.Forms.ToolStripMenuItem
$script:upstreamItem = New-Object System.Windows.Forms.ToolStripMenuItem
$script:urlItem = New-Object System.Windows.Forms.ToolStripMenuItem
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

    $text = if ($status.Running) { "Claude Office Gateway: https://127.0.0.1:$($script:config.ListenPort)" }
            else { "Claude Office Gateway: stopped/failed ($($script:config.ListenPort))" }
    $script:tray.Text = $text.Substring(0, [Math]::Min(63, $text.Length))
    $script:statusItem.Text = $text
    $script:portItem.Text = "Change listening port... (now $($script:config.ListenPort))"
    $script:upstreamItem.Text = "Change upstream port... (now $($script:config.UpstreamPort))"
    $script:urlItem.Text = "Copy Office URL"
}

function Show-InputDialog {
    param([string]$Title, [string]$Prompt, [string]$Default = '')

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MinimizeBox = $false
    $form.MaximizeBox = $false
    $form.ClientSize = New-Object System.Drawing.Size 360, 130

    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Prompt
    $label.Location = New-Object System.Drawing.Point 15, 15
    $label.AutoSize = $true
    $form.Controls.Add($label)

    $box = New-Object System.Windows.Forms.TextBox
    $box.Text = $Default
    $box.Location = New-Object System.Drawing.Point 15, 45
    $box.Width = 330
    $form.Controls.Add($box)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'OK'
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $ok.Location = New-Object System.Drawing.Point 170, 85
    $form.Controls.Add($ok)

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $cancel.Location = New-Object System.Drawing.Point 260, 85
    $form.Controls.Add($cancel)
    $form.AcceptButton = $ok
    $form.CancelButton = $cancel
    $form.TopMost = $true

    $box.SelectAll()
    if ($form.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $box.Text }
    return $null
}

function Invoke-ChangePort {
    param([string]$Kind)

    $current = Get-GatewayConfig -InstallDir $installDir
    $prompt = if ($Kind -eq 'listen') { 'HTTPS listening port used by Claude for Word/PPT:' } else { 'cc-switch (upstream) port:' }
    $default = if ($Kind -eq 'listen') { [string]$current.ListenPort } else { [string]$current.UpstreamPort }
    $value = Show-InputDialog -Title 'Claude Office Gateway' -Prompt $prompt -Default $default
    if ([string]::IsNullOrWhiteSpace($value)) { return }

    if (-not (Test-ValidPort $value)) {
        [System.Windows.Forms.MessageBox]::Show("'$value' is not a valid port (1-65535).", 'Claude Office Gateway')
        return
    }
    $port = [int]$value
    if ($Kind -eq 'listen' -and $port -eq [int]$current.ListenPort) { return }
    if ($Kind -eq 'listen') { Assert-PortFree -Port $port -SkipIfBusy ([int]$current.ListenPort) }
    if ($port -eq 0) { return }

    Set-TrayIcon (New-StatusIcon $false $true)
    $needsElevation = $false
    try {
        if ($Kind -eq 'listen') { $current.ListenPort = $port } else { $current.UpstreamPort = $port }
        Save-GatewayConfig -InstallDir $installDir -Config $current | Out-Null
        Write-GatewayNginxConfig -InstallDir $installDir -Config $current | Out-Null
        Test-GatewayNginxConfig -InstallDir $installDir | Out-Null
        Restart-GatewayService -Name $current.ServiceName
        $script:tray.BalloonTipTitle = 'Claude Office Gateway'
        $script:tray.BalloonTipText = if ($Kind -eq 'listen') { "Listening on https://127.0.0.1:$port. Update the Office plugin URL to match." } else { "Forwarding to 127.0.0.1:$port." }
        $script:tray.ShowBalloonTip(4000)
    } catch [System.UnauthorizedAccessException] {
        # The service was registered by an administrator; ask for elevation once.
        $needsElevation = $true
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Could not change the port:`n$($_.Exception.Message)", 'Claude Office Gateway')
    }

    if ($needsElevation) {
        try {
            Restart-GatewayServiceElevated -InstallDir $installDir -Wait
            $script:tray.BalloonTipTitle = 'Claude Office Gateway'
            $script:tray.BalloonTipText = "Configuration saved. If Windows asked for permission, the gateway is now on the new port."
            $script:tray.ShowBalloonTip(4000)
        } catch {
            [System.Windows.Forms.MessageBox]::Show("The configuration was saved, but restarting the service needs administrator rights:`n$($_.Exception.Message)`n`nRight-click the tray icon and choose Restart as administrator, or run the CLI from an elevated prompt.", 'Claude Office Gateway')
        }
    }
    Update-TrayStatus
}

$script:statusItem.Enabled = $false
$script:portItem.Add_Click({ Invoke-ChangePort -Kind 'listen' })
$script:upstreamItem.Add_Click({ Invoke-ChangePort -Kind 'upstream' })
$script:urlItem.Add_Click({ Set-Clipboard -Value "https://127.0.0.1:$($script:config.ListenPort)" })
$script:restartItem.Add_Click({
    try {
        Test-GatewayNginxConfig -InstallDir $installDir | Out-Null
        Restart-GatewayService -Name $script:config.ServiceName
    } catch {
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Claude Office Gateway')
    }
    Update-TrayStatus
})
$script:exitItem.Add_Click({
    $script:timer.Stop()
    $script:tray.Visible = $false
    $script:tray.Dispose()
    [System.Windows.Forms.Application]::Exit()
})

[void]$script:menu.Items.Add($script:statusItem)
[void]$script:menu.Items.Add('-')
[void]$script:menu.Items.Add($script:portItem)
[void]$script:menu.Items.Add($script:upstreamItem)
[void]$script:menu.Items.Add($script:urlItem)
[void]$script:menu.Items.Add('-')
[void]$script:menu.Items.Add($script:restartItem)
[void]$script:menu.Items.Add($script:exitItem)

$script:tray.ContextMenuStrip = $script:menu
$script:tray.Visible = $true

$script:timer = New-Object System.Windows.Forms.Timer
$script:timer.Interval = 30000
$script:timer.Add_Tick({ Update-TrayStatus })
$script:timer.Start()

Update-TrayStatus
[System.Windows.Forms.Application]::Run()
