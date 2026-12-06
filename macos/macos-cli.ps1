#Requires -Version 7.0
<#
    Claude Office Gateway - CLI for macOS (pwsh 7+).
    Windows uses scripts/powershell/claude-office-gateway.ps1 instead.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Command = 'status',
    [Parameter(Position = 1)][string]$Value1
)

$ErrorActionPreference = 'Stop'
$gatewayDir = if ($env:COG_INSTALL_DIR) { $env:COG_INSTALL_DIR } else { Join-Path $HOME 'Library/Application Support/ClaudeOfficeGateway' }
$defaults = [ordered]@{
    ListenPort = 15744; UpstreamScheme = 'http'; UpstreamHost = '127.0.0.1'; UpstreamPort = 15742
    Models = @([ordered]@{ id = 'claude-opus-4-7'; display_name = 'Claude Opus 4.7' })
    CORSAllowOrigin = 'https://pivot.claude.ai'; CertFile = ''; KeyFile = ''
}

function Read-Config {
    $config = [ordered]@{}
    foreach ($key in $defaults.Keys) { $config[$key] = $defaults[$key] }
    $path = Join-Path $gatewayDir 'config.json'
    if (Test-Path $path) {
        foreach ($property in (Get-Content $path -Raw | ConvertFrom-Json).PSObject.Properties) { $config[$property.Name] = $property.Value }
    }
    return $config
}

function Write-Config($config) {
    $path = Join-Path $gatewayDir 'config.json'
    if (Test-Path $path) { Copy-Item $path "$path.bak" -Force }
    [System.IO.File]::WriteAllText($path, ($config | ConvertTo-Json -Depth 8), [System.Text.UTF8Encoding]::new($false))
}

function Get-Stainless {
    'Authorization, Content-Type, Accept, anthropic-version, anthropic-beta, anthropic-dangerous-direct-browser-access, x-api-key, x-requested-with, x-stainless-arch, x-stainless-helper-method, x-stainless-lang, x-stainless-os, x-stainless-package-version, x-stainless-retry-count, x-stainless-runtime, x-stainless-runtime-version, x-stainless-timeout'
}

function Get-ModelsJson($config) {
    $items = foreach ($model in @($config.Models)) {
        '{{"type":"model","id":"{0}","name":"{0}","display_name":"{1}","created_at":"2026-01-01T00:00:00Z"}}' -f $model.id, ($model.display_name -replace "'", '')
    }
    $first = @($config.Models)[0].id
    $last = @($config.Models)[-1].id
    ('{{"data":[{0}],"has_more":false,"first_id":"{1}","last_id":"{2}"}}' -f ($items -join ','), $first, $last).Replace("'", "\'")
}

function Render-Config($config = (Read-Config)) {
    $cert = (Join-Path $gatewayDir 'certs/server.pem').Replace(' ', '\ ')
    $key = (Join-Path $gatewayDir 'certs/server-key.pem').Replace(' ', '\ ')
    if (-not (Test-Path ($cert -replace '\\ ', ' '))) {
        throw "No certificate found. Run macos/gen-certs.sh first."
    }
    $legacyConfig = Join-Path $gatewayDir 'config.json'
    # The rendering lives in the Windows core module so both platforms stay in sync.
    $corePath = Join-Path $gatewayDir 'scripts/powershell/ClaudeOfficeGateway.ps1'
    . $corePath
    $conf = ConvertTo-NginxConfig -ListenPort ([int]$config.ListenPort) -UpstreamHost $config.UpstreamHost `
        -UpstreamPort ([int]$config.UpstreamPort) -ModelsJson (Get-ModelsJson $config) `
        -CORSAllowOrigin $config.CORSAllowOrigin -CertFile ($cert -replace '\\ ', ' ') -KeyFile ($key -replace '\\ ', ' ')
    $logs = Join-Path $gatewayDir 'logs'
    New-Item -ItemType Directory -Path $logs -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $logs 'nginx.conf'), $conf, [System.Text.UTF8Encoding]::new($false))
}

function Test-Config($config = (Read-Config)) {
    $nginx = (Get-Command nginx -ErrorAction SilentlyContinue).Source
    if (-not $nginx) { throw 'nginx not found. Install it with: brew install nginx' }
    $output = & $nginx -p "$gatewayDir/" -c 'logs/nginx.conf' -t 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "nginx rejected the configuration:`n$output" }
    return $output
}

function Restart-Agent {
    $label = 'io.github.claude-office-gateway'
    & launchctl kickstart -k "gui/$(id -u)/$label"
}

switch ($Command.ToLowerInvariant()) {
    'render' {
        Render-Config
        Write-Host "rendered $(Join-Path $gatewayDir 'logs/nginx.conf')"
    }
    'status' {
        $config = Read-Config
        $result = curl.exe -s -k -o /dev/null -w '%{http_code}' --max-time 3 "https://127.0.0.1:$($config.ListenPort)/healthz"
        Write-Host "Install dir : $gatewayDir"
        Write-Host "Listen port : $($config.ListenPort)"
        Write-Host "Upstream    : $($config.UpstreamScheme)://$($config.UpstreamHost):$($config.UpstreamPort)"
        Write-Host "Health      : $result"
    }
    'set-port' {
        if ($Value1 -notmatch '^\d+$' -or [int]$Value1 -lt 1 -or [int]$Value1 -gt 65535) { throw "invalid port: $Value1" }
        $config = Read-Config
        if ([int]$Value1 -eq [int]$config.UpstreamPort) { throw 'listening port must differ from the upstream port' }
        $config.ListenPort = [int]$Value1
        Write-Config $config
        Render-Config $config
        Test-Config $config | Out-Null
        Restart-Agent
        Write-Host "Gateway restarted on https://127.0.0.1:$Value1" -ForegroundColor Green
    }
    'set-upstream' {
        if ($Value1 -notmatch '^\d+$' -or [int]$Value1 -lt 1 -or [int]$Value1 -gt 65535) { throw "invalid port: $Value1" }
        $config = Read-Config
        $config.UpstreamPort = [int]$Value1
        Write-Config $config
        Render-Config $config
        Test-Config $config | Out-Null
        Restart-Agent
        Write-Host "Upstream is now 127.0.0.1:$Value1" -ForegroundColor Green
    }
    'test' {
        Write-Host (Test-Config)
        Write-Host (curl.exe -s -k "https://127.0.0.1:$((Read-Config).ListenPort)/v1/models")
    }
    default {
        Write-Host 'Usage: gw.sh status | set-port <port> | set-upstream <port> | test | render'
        exit 1
    }
}
