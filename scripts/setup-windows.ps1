#Requires -Version 5.1
<#
    Claude Office Gateway - Windows setup
    RunElevated.ps1 starts this script elevated, or run directly in an admin shell:

        powershell -ExecutionPolicy Bypass -File scripts\setup-windows.ps1 [-InstallDir "C:\Path"] [-Port 15443]

    What it does:
      1. copies the gateway files to the install directory (default %LOCALAPPDATA%\Programs\ClaudeOfficeGateway)
      2. downloads and unpacks nginx for Windows
      3. writes config.json (listening port, upstream port, model list)
      4. registers the nginx process as a Windows service through NSSM
      5. adds a tray icon to the user's Startup folder
#>
[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'Programs\ClaudeOfficeGateway'),
    [int]$Port = 0,
    [int]$UpstreamPort = 0,
    [string]$UpstreamHost = '',
    [string]$NginxZip = '',
    [switch]$NoService
)

$ErrorActionPreference = 'Stop'
$scriptsDir = $PSScriptRoot
$releaseDir = Split-Path -Parent $scriptsDir
$version = '0.1.0'

function Write-Step($text) { Write-Host "`n== $text" -ForegroundColor Cyan }
function Write-Ok($text) { Write-Host "   $text" -ForegroundColor Green }

. (Join-Path $scriptsDir 'ClaudeOfficeGateway.ps1')

Write-Step "Installing Claude Office Gateway $version to $InstallDir"
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null

foreach ($item in @('scripts', 'macos', 'README.md', 'LICENSE', 'config.sample.json', 'VERSION')) {
    $source = Join-Path $releaseDir $item
    if (Test-Path $source) {
        Copy-Item $source (Join-Path $InstallDir $item) -Recurse -Force
    }
}

Write-Step 'Preparing nginx'
$nginxExe = Join-Path $InstallDir 'nginx.exe'
$unpacked = $false
if (-not $NginxZip) {
    $bundled = Join-Path $releaseDir 'vendor\nginx.zip'
    if (Test-Path $bundled) { $NginxZip = $bundled }
}
if (-not $NginxZip -and -not (Test-Path $nginxExe)) {
    $NginxZip = Join-Path $env:TEMP 'nginx-claude-office-gateway.zip'
    Write-Host '   downloading nginx for Windows...'
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri 'https://nginx.org/download/nginx-1.26.3.zip' -OutFile $NginxZip -UseBasicParsing
}
if (Test-Path $NginxZip) {
    $extract = Join-Path $InstallDir '\.nginx-unpack'
    Remove-Item $extract -Recurse -Force -ErrorAction SilentlyContinue
    Expand-Archive -Path $NginxZip -DestinationPath $extract -Force
    $root = Get-ChildItem $extract -Directory | Select-Object -First 1
    foreach ($entry in @('nginx.exe', 'conf', 'html')) {
        Copy-Item (Join-Path $root.FullName $entry) $InstallDir -Recurse -Force
    }
    Remove-Item $extract -Recurse -Force
    $unpacked = $true
}
if (-not (Test-Path $nginxExe)) {
    throw 'nginx.exe is still missing after setup.'
}
$nginxVersion = (& $nginxExe -v 2>&1) | Out-String
Write-Ok "nginx: $($nginxVersion.Trim())"

Write-Step 'Writing configuration'
$config = Get-GatewayConfig -InstallDir $InstallDir
if ($Port -gt 0) { $config.ListenPort = $Port }
if ($UpstreamPort -gt 0) { $config.UpstreamPort = $UpstreamPort }
if ($UpstreamHost) { $config.UpstreamHost = $UpstreamHost }
Save-GatewayConfig -InstallDir $InstallDir -Config $config | Out-Null
Write-Ok "config: $(Get-GatewayConfigPath -InstallDir $InstallDir)"

Write-Step 'Preparing TLS certificate'
$material = Resolve-TlsMaterial -InstallDir $InstallDir -Config $config
if ($null -eq $material) {
    throw 'No TLS certificate could be created. Install Git for Windows (for openssl) or run: claude-office-gateway set-cert <cert.pem> <key.pem>'
}
Write-Ok "$($material.Source) certificate: $($material.CertPath)"

Write-Step 'Rendering nginx configuration'
$confPath = Write-GatewayNginxConfig -InstallDir $InstallDir -Config $config
$check = Test-GatewayNginxConfig -InstallDir $InstallDir
Write-Ok "nginx -t passed ($confPath)"

if (-not $NoService) {
    Write-Step 'Registering Windows service'
    $serviceName = Set-GatewayService -InstallDir $InstallDir -Name $config.ServiceName
    Start-GatewayService -Name $serviceName
    Write-Ok "service '$serviceName' is running"
}

Write-Step 'Adding tray icon to Startup'
$startup = [Environment]::GetFolderPath('Startup')
$shortcutPath = Join-Path $startup 'Claude Office Gateway Tray.lnk'
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = (Join-Path $InstallDir 'scripts\start-tray.cmd')
$shortcut.WorkingDirectory = $InstallDir
$shortcut.WindowStyle = 7
$shortcut.Description = 'Claude Office Gateway status icon'
$shortcut.Save()
Write-Ok $shortcutPath

Start-Process -FilePath (Join-Path $InstallDir 'scripts\start-tray.cmd') -WindowStyle Hidden

$status = Get-GatewayStatus -Config $config
Write-Step 'Done'
Write-Host "   Office URL: https://127.0.0.1:$($config.ListenPort)" -ForegroundColor Yellow
Write-Host "   upstream:   $($config.UpstreamScheme)://$($config.UpstreamHost):$($config.UpstreamPort)" -ForegroundColor Yellow
Write-Host "   change it:  `"$InstallDir\scripts\claude-office-gateway.cmd`" set-port <new-port>" -ForegroundColor Yellow
if (-not $status.Running) {
    Write-Host '   note: the health check did not answer yet; the service may still be starting.' -ForegroundColor Yellow
}
