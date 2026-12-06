#Requires -Version 5.1
<#
    Builds a Windows release.
      -dist\claude-office-gateway-<version>-windows-x64.zip   portable bundle (nginx included)
      -installer                                                Inno Setup installer, when ISCC.exe is found

        powershell -ExecutionPolicy Bypass -File build\windows\make-release.ps1 [-Installer] [-NginxZip path]
#>
[CmdletBinding()]
param(
    [switch]$Installer,
    [string]$NginxZip = ''
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$version = (Get-Content (Join-Path $repo 'VERSION') -Raw).Trim()
$stage = Join-Path $repo 'dist\stage'
$dist = Join-Path $repo 'dist'
$nginxVersion = '1.26.3'

Write-Host "Building claude-office-gateway $version" -ForegroundColor Cyan
Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Path $stage, $dist -Force | Out-Null

foreach ($item in @('scripts', 'macos', 'README.md', 'LICENSE', 'config.sample.json', 'VERSION')) {
    Copy-Item (Join-Path $repo $item) $stage -Recurse -Force
}

Write-Host 'Fetching nginx...'
if (-not $NginxZip) {
    $NginxZip = Join-Path $env:TEMP "nginx-$nginxVersion.zip"
    if (-not (Test-Path $NginxZip)) {
        Invoke-WebRequest -Uri "https://nginx.org/download/nginx-$nginxVersion.zip" -OutFile $NginxZip -UseBasicParsing
    }
}
$unpack = Join-Path $env:TEMP ("nginx-unpack-" + [guid]::NewGuid().ToString('N'))
Expand-Archive -Path $NginxZip -DestinationPath $unpack -Force
$nginxRoot = Get-ChildItem $unpack -Directory | Select-Object -First 1
foreach ($entry in @('nginx.exe', 'conf', 'html', 'docs\LICENSE')) {
    $source = Join-Path $nginxRoot.FullName $entry
    if (Test-Path $source) { Copy-Item $source $stage -Recurse -Force }
}
Remove-Item $unpack -Recurse -Force
Copy-Item (Join-Path $stage 'docs\LICENSE') (Join-Path $stage 'nginx-LICENSE') -Force
Remove-Item (Join-Path $stage 'docs') -Recurse -Force -ErrorAction SilentlyContinue

# Ship, but do not commit, the user-facing launcher names.
Copy-Item (Join-Path $stage 'scripts\claude-office-gateway.cmd') (Join-Path $stage 'claude-office-gateway.cmd') -Force
Copy-Item (Join-Path $stage 'scripts\RunElevated.ps1') (Join-Path $stage 'install.ps1') -Force

$zip = Join-Path $dist "claude-office-gateway-$version-windows-x64.zip"
Remove-Item $zip -Force -ErrorAction SilentlyContinue
Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip
Write-Host "Portable bundle: $zip" -ForegroundColor Green

if ($Installer -or (Get-Command ISCC.exe -ErrorAction SilentlyContinue)) {
    $iscc = (Get-Command ISCC.exe -ErrorAction SilentlyContinue).Source
    if (-not $iscc) {
        $iscc = @(
            'C:\Program Files (x86)\Inno Setup 6\ISCC.exe',
            'C:\Program Files\Inno Setup 6\ISCC.exe'
        ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    }
    if ($iscc) {
        & $iscc "/DMyAppVersion=$version" (Join-Path $PSScriptRoot 'installer.iss')
        if ($LASTEXITCODE -ne 0) { throw 'Inno Setup failed.' }
        Write-Host "Installer: $dist\claude-office-gateway-$version-setup.exe" -ForegroundColor Green
    } else {
        Write-Warning 'Inno Setup (ISCC.exe) not found; skipping the installer build.'
    }
}
