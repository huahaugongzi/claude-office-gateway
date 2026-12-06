#Requires -Version 5.1
<#
    Elevated helper: re-render nginx.conf, validate it, and restart the service.
    Launched via UAC from the tray icon or the CLI when the normal user process
    is not allowed to stop/start a service registered by an administrator.
#>
[CmdletBinding()]
param(
    [string]$InstallDir = '',
    [switch]$NoRender
)

$ErrorActionPreference = 'Stop'
if (-not $InstallDir) { $InstallDir = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent }
. (Join-Path $PSScriptRoot 'ClaudeOfficeGateway.ps1')

$config = Get-GatewayConfig -InstallDir $InstallDir
if (-not $NoRender) {
    Write-GatewayNginxConfig -InstallDir $InstallDir -Config $config | Out-Null
    Test-GatewayNginxConfig -InstallDir $InstallDir | Out-Null
}
Restart-GatewayService -Name $config.ServiceName
Start-Sleep -Milliseconds 500
$status = Get-GatewayStatus -Config $config
if ($status.Running) {
    Write-Host "Gateway restarted on https://127.0.0.1:$($config.ListenPort)" -ForegroundColor Green
} else {
    Write-Host "Gateway restarted but $($status.Detail)" -ForegroundColor Yellow
}
Start-Sleep -Seconds 2
