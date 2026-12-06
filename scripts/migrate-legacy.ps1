#Requires -Version 5.1
<#
    Migrates a hand-assembled legacy install (nginx.exe + conf\nginx.conf, service
    named "nginx", start-tray.cmd) to this project, keeping the old directory intact.

        powershell -ExecutionPolicy Bypass -File scripts\migrate-legacy.ps1 `
            -LegacyDir "D:\Program Files (x86)\claude-office"

    What changes:
      * the old nginx service is stopped and unregistered (files are NOT deleted)
      * the legacy mkcert certificate becomes certs\server.pem
      * a new service (claude-office-gateway) runs this project's nginx
      * the Startup shortcut points at this project's tray icon
    The old listening port and upstream port are detected from the legacy nginx.conf.
#>
[CmdletBinding()]
param(
    [string]$LegacyDir = 'D:\Program Files (x86)\claude-office',
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'Programs\ClaudeOfficeGateway'),
    [string]$LogPath = '',
    [switch]$KeepLegacyService
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'powershell\ClaudeOfficeGateway.ps1')

if (-not $LogPath) { $LogPath = Join-Path $repo 'dist\migrate.log' }
New-Item -ItemType Directory -Path (Split-Path $LogPath -Parent) -Force | Out-Null
$transcript = $false
try { Start-Transcript -Path $LogPath -Force | Out-Null; $transcript = $true } catch { Write-Host "   (could not write $LogPath)" -ForegroundColor Yellow }

try {
if (-not (Test-Path (Join-Path $LegacyDir 'conf\nginx.conf'))) {
    throw "No legacy nginx.conf found under $LegacyDir"
}

function Write-Step($text) { Write-Host "`n== $text" -ForegroundColor Cyan }
function Write-OkPort($text) { Write-Host "   $text" -ForegroundColor Green }

Write-Step 'Detecting legacy ports'
$legacyConf = Get-Content (Join-Path $LegacyDir 'conf\nginx.conf') -Raw
$legacyPorts = Get-LegacyPorts -ConfText $legacyConf
$legacyListen = $legacyPorts.ListenPort
$legacyUpstream = $legacyPorts.UpstreamPort
Write-OkPort "listen=$legacyListen upstream=$legacyUpstream ($($legacyPorts.UpstreamHost))"

function Copy-WithRetry {
    <# A service may hold nginx.exe for a moment after Stop-Service returns. #>
    param([string]$Path, [string]$Destination, [switch]$Recurse, [int]$Attempts = 20)
    for ($i = 1; $i -le $Attempts; $i++) {
        try { Copy-Item $Path $Destination -Force -Recurse:$Recurse -ErrorAction Stop; return }
        catch {
            if ($i -eq $Attempts) { throw }
            Start-Sleep -Milliseconds 500
        }
    }
}

Write-Step 'Stopping services that hold nginx.exe'
$currentServiceName = (Get-GatewayConfig -InstallDir $InstallDir).ServiceName
$currentService = Get-Service -Name $currentServiceName -ErrorAction SilentlyContinue
if ($currentService -and $currentService.Status -ne 'Stopped') {
    Stop-Service -Name $currentServiceName -Force
    $currentService.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(15))
    Write-Host "   stopped '$currentServiceName' so its files can be replaced" -ForegroundColor Green
}
$legacyServices = @(Get-GatewayServices -InstallDir $LegacyDir)
foreach ($service in $legacyServices) {
    if ($KeepLegacyService) { Write-Host "   left $($service.Name) running" -ForegroundColor Yellow; continue }
    if ($service.Status -ne 'Stopped') {
        Stop-Service -Name $service.Name -Force -ErrorAction SilentlyContinue
        try { (Get-Service -Name $service.Name).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(15)) } catch { }
    }
    & sc.exe delete $service.Name | Out-Null
    Write-Host "   unregistered service '$($service.Name)' (files kept)" -ForegroundColor Green
}
# Stop only the old tray icon process (matched on its script name), never other PowerShell hosts.
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
    Where-Object { $_.CommandLine -like '*claude-office-tray.ps1*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

Write-Step "Installing this project into $InstallDir"
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
foreach ($item in @('scripts', 'README.md', 'LICENSE', 'config.sample.json', 'VERSION')) {
    $source = Join-Path $repo $item
    if (Test-Path $source) { Copy-WithRetry -Path $source -Destination (Join-Path $InstallDir $item) -Recurse }
}

# Reuse the legacy nginx.exe and its stock conf/ instead of downloading a new one.
$legacyNginx = Join-Path $LegacyDir 'nginx.exe'
if (Test-Path $legacyNginx) {
    Copy-WithRetry -Path $legacyNginx -Destination (Join-Path $InstallDir 'nginx.exe')
    Copy-WithRetry -Path (Join-Path $LegacyDir 'conf') -Destination (Join-Path $InstallDir 'conf') -Recurse
    Get-ChildItem (Join-Path $InstallDir 'conf') -Filter '*.pem' | Remove-Item -Force
    Write-Host "   reused $legacyNginx" -ForegroundColor Green
} elseif (-not (Test-Path (Join-Path $InstallDir 'nginx.exe'))) {
    throw 'No nginx.exe available; run scripts\setup-windows.ps1 with -NginxZip instead.'
}
foreach ($dir in @('temp', 'logs', 'certs')) { New-Item -ItemType Directory -Path (Join-Path $InstallDir $dir) -Force | Out-Null }

Write-Step 'Importing configuration and certificate'
$config = Get-GatewayConfig -InstallDir $InstallDir
if (Test-Path (Get-GatewayConfigPath -InstallDir $InstallDir)) {
    # Re-running the migration must not undo ports the user set afterwards.
    Write-Host "   kept existing config (listen $($config.ListenPort), upstream $($config.UpstreamPort))" -ForegroundColor Green
} else {
    $config.ListenPort = $legacyListen
    $config.UpstreamPort = $legacyUpstream
    Save-GatewayConfig -InstallDir $InstallDir -Config $config | Out-Null
    Write-Host "   seeded from the legacy config (listen $legacyListen, upstream $legacyUpstream)" -ForegroundColor Green
}

$legacyCert = Join-Path $LegacyDir 'conf\claude-office.pem'
$legacyKey = Join-Path $LegacyDir 'conf\claude-office-key.pem'
if ((Test-Path $legacyCert) -and (Test-Path $legacyKey)) {
    Copy-Item $legacyCert (Join-Path $InstallDir 'certs\server.pem') -Force
    Copy-Item $legacyKey (Join-Path $InstallDir 'certs\server-key.pem') -Force
    Write-Host '   reused the legacy mkcert certificate' -ForegroundColor Green
} else {
    $material = Resolve-TlsMaterial -InstallDir $InstallDir -Config $config
    Write-Host "   created a $($material.Source) certificate" -ForegroundColor Green
}

Write-Step 'Rendering configuration'
$config = Get-GatewayConfig -InstallDir $InstallDir
$confPath = Write-GatewayNginxConfig -InstallDir $InstallDir -Config $config
Test-GatewayNginxConfig -InstallDir $InstallDir | Out-Null
Write-Host "   nginx -t passed ($confPath)" -ForegroundColor Green

Write-Step 'Registering the new service'
$serviceName = Set-GatewayService -InstallDir $InstallDir -Name $config.ServiceName
Start-GatewayService -Name $serviceName
Write-Host "   service '$serviceName' running on https://127.0.0.1:$($config.ListenPort)" -ForegroundColor Green

Write-Step 'Pointing the Startup shortcut at the new tray'
$startup = [Environment]::GetFolderPath('Startup')
$shortcutPath = Join-Path $startup 'Claude Office Gateway Tray.lnk'
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = Join-Path $InstallDir 'scripts\start-tray.cmd'
$shortcut.WorkingDirectory = $InstallDir
$shortcut.WindowStyle = 7
$shortcut.Description = 'Claude Office Gateway status icon'
$shortcut.Save()
Start-Process (Join-Path $InstallDir 'scripts\start-tray.cmd') -WindowStyle Hidden
Write-Host "   $shortcutPath" -ForegroundColor Green

Write-Step 'Backing up legacy runtime files'
$backup = Backup-GatewayInstall -LegacyDir $LegacyDir -InstallDir $InstallDir
if ($backup) {
    Write-Host "   copied to $($backup.BackupDir)" -ForegroundColor Green
    Write-Host "   ($($backup.Copied -join ', '))"
}

Write-Step 'Verifying'
Start-Sleep -Milliseconds 700
$status = Get-GatewayStatus -Config $config
if (-not $status.Running) { throw "Gateway did not answer on https://127.0.0.1:$($config.ListenPort)" }
try {
    [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
    $models = Invoke-RestMethod "https://127.0.0.1:$($config.ListenPort)/v1/models" -TimeoutSec 5
    Write-Host "   /v1/models: $((@($models.data) | ForEach-Object { $_.id }) -join ', ')" -ForegroundColor Green
} catch {
    Write-Host "   /v1/models check failed: $($_.Exception.Message)" -ForegroundColor Yellow
}

Write-Host ''
Write-Host 'Migrated. Change the port any time with:' -ForegroundColor Yellow
Write-Host "  `"$InstallDir\scripts\claude-office-gateway.cmd`" set-port <port>" -ForegroundColor Yellow
Write-Host "  or right-click the tray icon -> Change listening port..." -ForegroundColor Yellow

Write-Host ''
Write-Host "Log: $LogPath" -ForegroundColor DarkGray
} finally {
    if ($transcript) { try { Stop-Transcript | Out-Null } catch { } }
}
