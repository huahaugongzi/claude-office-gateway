#Requires -Version 5.1
<#
    Claude Office Gateway - control CLI (Windows)

        claude-office-gateway status
        claude-office-gateway set-port 15443            # change the HTTPS listening port
        claude-office-gateway set-upstream 15742        # change the cc-switch upstream port
        claude-office-gateway set-cert cert.pem key.pem
        claude-office-gateway regenerate-cert
        claude-office-gateway restart | start | stop
        claude-office-gateway test                      # nginx -t + health check
        claude-office-gateway logs [tail N]
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Command = 'status',
    [Parameter(Position = 1)][string]$Value1,
    [Parameter(Position = 2)][string]$Value2
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClaudeOfficeGateway.ps1')

$installDir = Get-GatewayInstallDir
$config = Get-GatewayConfig -InstallDir $installDir

function Apply-ConfigChange {
    <# Validates, writes config.json, re-renders nginx.conf, tests it, restarts if running. #>
    param([hashtable]$Change)

    $current = Get-GatewayConfig -InstallDir $installDir
    foreach ($key in $Change.Keys) { $current[$key] = $Change[$key] }
    Assert-GatewayConfig -Config $current

    if ($Change.ContainsKey('ListenPort') -and [int]$Change.ListenPort -ne [int]$config.ListenPort) {
        Assert-PortFree -Port ([int]$Change.ListenPort) -SkipIfBusy ([int]$config.ListenPort)
        if (-not (Test-PortFree -Port ([int]$current.UpstreamPort))) {
            Write-Warning "Nothing is listening on upstream port $($current.UpstreamPort); chat requests will fail until your proxy starts. Change it with: claude-office-gateway set-upstream <port>"
        }
    }

    Save-GatewayConfig -InstallDir $installDir -Config $current | Out-Null
    Resolve-TlsMaterial -InstallDir $installDir -Config $current | Out-Null
    Write-GatewayNginxConfig -InstallDir $installDir -Config $current | Out-Null
    $check = Test-GatewayNginxConfig -InstallDir $installDir
    if ($check -like 'skipped*') { Write-Warning $check } else { Write-Verbose $check }

    $service = Get-Service -Name $current.ServiceName -ErrorAction SilentlyContinue
    $serviceRunning = ($null -ne $service) -and ($service.Status -eq 'Running')
    if ($serviceRunning) {
        try {
            Restart-GatewayService -Name $current.ServiceName
            Write-Host "Gateway restarted on https://127.0.0.1:$($current.ListenPort)" -ForegroundColor Green
        } catch [System.UnauthorizedAccessException] {
            Write-Host 'Configuration saved. Restarting the service needs administrator rights; asking for elevation…' -ForegroundColor Yellow
            Restart-GatewayServiceElevated -InstallDir $installDir -Wait
            Write-Host "Gateway restart requested for https://127.0.0.1:$($current.ListenPort)" -ForegroundColor Green
        }
    } else {
        Write-Host 'Configuration saved. The service is not running; start it with: claude-office-gateway start' -ForegroundColor Yellow
    }
    return $check
}

switch ($Command.ToLowerInvariant()) {
    { $_ -in @('status', 'show') } {
        $status = Get-GatewayStatus -Config $config
        $service = Get-Service -Name $config.ServiceName -ErrorAction SilentlyContinue
        Write-Host "Install dir : $installDir"
        Write-Host "Listen port : $($config.ListenPort)  -> https://127.0.0.1:$($config.ListenPort)"
        Write-Host "Upstream    : $($config.UpstreamScheme)://$($config.UpstreamHost):$($config.UpstreamPort)"
        Write-Host "Service     : $($config.ServiceName) [$($(if ($service) { $service.Status } else { 'not installed' }))]"
        Write-Host 'Health      : ' -NoNewline
        if ($status.Running) { Write-Host 'OK' -ForegroundColor Green } else { Write-Host $status.Detail -ForegroundColor Red }
        Write-Host "Models      : $((@($config.Models) | ForEach-Object { $_.id }) -join ', ')"
    }
    { $_ -in @('set-port', 'port') } {
        if (-not $Value1) { throw 'Usage: claude-office-gateway set-port <port>' }
        if (-not (Test-ValidPort $Value1)) { throw "'$Value1' is not a valid port (1-65535)." }
        Apply-ConfigChange @{ ListenPort = [int]$Value1 } | Out-Null
        Write-Host "Office URL is now https://127.0.0.1:$Value1" -ForegroundColor Yellow
    }
    'set-upstream' {
        if (-not (Test-ValidPort $Value1)) { throw "Usage: claude-office-gateway set-upstream <port> (got '$Value1')" }
        Apply-ConfigChange @{ UpstreamPort = [int]$Value1 } | Out-Null
    }
    'set-upstream-host' {
        if (-not $Value1) { throw 'Usage: claude-office-gateway set-upstream-host <host>' }
        Apply-ConfigChange @{ UpstreamHost = $Value1 } | Out-Null
    }
    { $_ -in @('sync-claude-code', 'sync') } {
        # Apply the configuration Claude Code itself uses, instead of keeping a
        # second copy of the upstream/token/model in this gateway.
        $magpie = Get-ClaudeCodeSettings
        if ($null -eq $magpie) {
            throw 'Claude Code settings were not found (~/.claude/settings.json). Use set-upstream / set-port to configure the gateway by hand.'
        }
        if (-not $magpie.UpstreamPort) {
            throw "No ANTHROPIC_BASE_URL in $($magpie.SettingsPath). Set it in Claude Code first."
        }
        $change = @{ UpstreamHost = $magpie.UpstreamHost; UpstreamPort = [int]$magpie.UpstreamPort }
        if ($magpie.UpstreamScheme) { $change.UpstreamScheme = $magpie.UpstreamScheme }
        if ($magpie.Token) { $change.UpstreamToken = $magpie.Token }
        if (@($magpie.Models).Count -gt 0) {
            $change.Models = @($magpie.Models)
        } elseif ($magpie.Model) {
            $change.Models = @([ordered]@{ id = $magpie.Model; display_name = $magpie.Model })
        }
        Apply-ConfigChange $change | Out-Null
        Write-Host "Upstream now follows Claude Code: $($magpie.BaseUrl)" -ForegroundColor Green
        if ($magpie.Token) { Write-Host 'Token taken from Claude Code (used only when the caller sends none).' -ForegroundColor Green }
        if (@($magpie.Models).Count -gt 0) { Write-Host "Model list follows Claude Code's picker: $(@($magpie.Models).Count) entries" -ForegroundColor Green }
        elseif ($magpie.Model) { Write-Host "Fallback model follows Claude Code: $($magpie.Model)" -ForegroundColor Green }
    }
    'set-cert' {
        if (-not $Value1 -or -not $Value2) { throw 'Usage: claude-office-gateway set-cert <cert.pem> <key.pem>' }
        Install-UserCertificate -InstallDir $installDir -CertFile $Value1 -KeyFile $Value2 | Out-Null
        Apply-ConfigChange @{} | Out-Null
        Write-Host 'Certificate installed.' -ForegroundColor Green
    }
    'regenerate-cert' {
        $certDir = Get-GatewayCertDir -InstallDir $installDir
        Remove-Item (Join-Path $certDir 'server.pem'), (Join-Path $certDir 'server-key.pem') -Force -ErrorAction SilentlyContinue
        $current = Get-GatewayConfig -InstallDir $installDir
        $current.CertFile = ''
        $current.KeyFile = ''
        Save-GatewayConfig -InstallDir $installDir -Config $current | Out-Null
        $material = Resolve-TlsMaterial -InstallDir $installDir -Config $current
        if ($null -eq $material) { throw 'Certificate generation failed.' }
        Write-GatewayNginxConfig -InstallDir $installDir -Config $current | Out-Null
        Test-GatewayNginxConfig -InstallDir $installDir | Out-Null
        Restart-GatewayService -Name $current.ServiceName
        Write-Host "New $($material.Source) certificate written to $($material.CertPath)" -ForegroundColor Green
    }
    'start' { Start-GatewayService -Name $config.ServiceName; Write-Host 'Started.' -ForegroundColor Green }
    'stop' { Stop-GatewayService -Name $config.ServiceName; Write-Host 'Stopped.' -ForegroundColor Green }
    'restart' {
        Write-GatewayNginxConfig -InstallDir $installDir -Config $config | Out-Null
        Test-GatewayNginxConfig -InstallDir $installDir | Out-Null
        Restart-GatewayService -Name $config.ServiceName
        Write-Host 'Restarted.' -ForegroundColor Green
    }
    'test' {
        Write-Host (Test-GatewayNginxConfig -InstallDir $installDir)
        $status = Get-GatewayStatus -Config $config
        if (-not $status.Running) { throw "Health check failed: $($status.Detail)" }
        try {
            [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
            $models = Invoke-RestMethod -Uri "https://127.0.0.1:$($config.ListenPort)/v1/models" -TimeoutSec 5
            Write-Host "/v1/models returned $(@($models.data).Count) model(s): $(($models.data | ForEach-Object { $_.id }) -join ', ')"
        } catch {
            Write-Host "/v1/models check failed: $($_.Exception.Message)" -ForegroundColor Yellow
        }
        Write-Host 'Health check OK' -ForegroundColor Green
    }
    'logs' {
        $log = Get-GatewayAuditLog -InstallDir $installDir
        $count = if ($Value1) { [int]$Value1 } else { 40 }
        if (Test-Path $log) { Get-Content $log -Tail $count } else { Write-Host "No request log yet ($log)" }
    }
    'uninstall' {
        Remove-GatewayService -Name $config.ServiceName
        Remove-Item (Join-Path ([Environment]::GetFolderPath('Startup')) 'Claude Office Gateway Tray.lnk') -Force -ErrorAction SilentlyContinue
        Write-Host "Service removed. Delete $installDir when you are done." -ForegroundColor Yellow
    }
    default {
        Write-Host @'
Usage: claude-office-gateway <command>

  status                      show ports, service state and health
  set-port <port>             change the HTTPS listening port (Office URL)
  set-upstream <port>         change the cc-switch upstream port
  set-upstream-host <host>    change the upstream host
  sync-claude-code            apply ~/.claude/settings.json (URL, token, model)
  set-cert <cert> <key>       use your own PEM certificate (e.g. from mkcert)
  regenerate-cert             recreate the self-signed certificate
  start | stop | restart      control the Windows service
  test                        run nginx -t and a health + /v1/models check
  logs [n]                    show the last n request log lines
  uninstall                   remove the service and tray autostart
'@
        exit 1
    }
}
