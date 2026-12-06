#Requires -Version 5.1
<#
    Claude Office Gateway - core module (Windows)

    Shared by the installer, the tray icon and the CLI tool. Dot-source it:

        . "$PSScriptRoot\ClaudeOfficeGateway.ps1"

    Nothing here talks to the network or starts a process; it only reads/writes
    config, renders the nginx configuration, manages TLS material and (when
    called explicitly) drives the Windows service through NSSM.
#>

Set-StrictMode -Version 2.0

$script:DefaultConfig = [ordered]@{
    ServiceName     = 'claude-office-gateway'
    ListenPort      = 15744
    UpstreamScheme  = 'http'
    UpstreamHost    = '127.0.0.1'
    UpstreamPort    = 15742
    Models          = @(
        [ordered]@{ id = 'claude-opus-4-7';   display_name = 'Claude Opus 4.7' }
        [ordered]@{ id = 'claude-sonnet-4-6'; display_name = 'Claude Sonnet 4.6' }
    )
    CORSAllowOrigin = 'https://pivot.claude.ai'
    UpstreamToken   = ''
    CertFile        = ''
    KeyFile         = ''
    AutoGenerateCert = $true
}

$script:DefaultStainlessHeaders = 'Authorization, Content-Type, Accept, anthropic-version, anthropic-beta, anthropic-dangerous-direct-browser-access, x-api-key, x-requested-with, x-stainless-arch, x-stainless-helper-method, x-stainless-lang, x-stainless-os, x-stainless-package-version, x-stainless-retry-count, x-stainless-runtime, x-stainless-runtime-version, x-stainless-timeout'

function Get-GatewayInstallDir {
    <#
        The install root. The module lives in <root>\scripts\powershell\, so the root
        is two levels up. COG_INSTALL_DIR overrides (used by tests and the macOS CLI).
    #>
    if ($env:COG_INSTALL_DIR) { return $env:COG_INSTALL_DIR }
    return Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
}

function Get-GatewayConfigPath { param([string]$InstallDir = (Get-GatewayInstallDir)); Join-Path $InstallDir 'config.json' }
function Get-GatewayCertDir    { param([string]$InstallDir = (Get-GatewayInstallDir)); Join-Path $InstallDir 'certs' }
function Get-GatewayNginxConf  { param([string]$InstallDir = (Get-GatewayInstallDir)); Join-Path $InstallDir 'logs\nginx.conf' }
function Get-GatewayAuditLog   { param([string]$InstallDir = (Get-GatewayInstallDir)); Join-Path $InstallDir 'logs\requests.log' }

function Merge-GatewayConfig {
    <# Overlays user values onto the defaults; unknown keys are kept as-is. #>
    param($Config)
    $merged = [ordered]@{}
    $incoming = @{}
    if ($null -ne $Config) {
        if ($Config -is [System.Collections.IDictionary]) {
            foreach ($key in $Config.Keys) { $incoming[[string]$key] = $Config[$key] }
        } else {
            foreach ($property in $Config.PSObject.Properties) { $incoming[$property.Name] = $property.Value }
        }
    }
    foreach ($key in $script:DefaultConfig.Keys) {
        if ($incoming.ContainsKey($key) -and $null -ne $incoming[$key]) { $merged[$key] = $incoming[$key] }
        else { $merged[$key] = $script:DefaultConfig[$key] }
    }
    foreach ($key in $incoming.Keys) {
        if (-not $merged.Contains($key)) { $merged[$key] = $incoming[$key] }
    }
    foreach ($portKey in @('ListenPort', 'UpstreamPort')) {
        if (Test-ValidPort $merged[$portKey]) { $merged[$portKey] = [int]$merged[$portKey] }
    }
    return $merged
}

function Get-GatewayConfig {
    <# Reads config.json, falling back to defaults for anything missing. #>
    param([string]$InstallDir = (Get-GatewayInstallDir))

    $path = Get-GatewayConfigPath -InstallDir $InstallDir
    $parsed = $null
    if (Test-Path $path) {
        $parsed = ConvertFrom-Json (Get-Content $path -Raw -Encoding UTF8)
    }
    return Merge-GatewayConfig -Config $parsed
}

function Save-GatewayConfig {
    <# Writes config.json, creating a timestamped .bak first when one exists. #>
    param(
        [Parameter(Mandatory = $true)][string]$InstallDir,
        [Parameter(Mandatory = $true)]$Config
    )
    Assert-GatewayConfig -Config $Config

    $path = Get-GatewayConfigPath -InstallDir $InstallDir
    if (Test-Path $path) {
        Copy-Item $path "$path.bak" -Force
    }
    $json = $Config | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($path, $json + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

function Test-ValidPort {
    param($Port)
    $value = 0
    if (-not [int]::TryParse([string]$Port, [ref]$value)) { return $false }
    return ($value -ge 1 -and $value -le 65535)
}

function Assert-GatewayConfig {
    param([Parameter(Mandatory = $true)]$Config)

    $Config = Merge-GatewayConfig -Config $Config
    foreach ($key in @('ListenPort', 'UpstreamPort')) {
        if (-not (Test-ValidPort $Config[$key])) {
            throw "Config error: $key must be a number between 1 and 65535 (got '$($Config[$key])')."
        }
    }
    if ([int]$Config.ListenPort -eq [int]$Config.UpstreamPort) {
        throw 'Config error: ListenPort and UpstreamPort must differ.'
    }
    if ([string]::IsNullOrWhiteSpace($Config.UpstreamHost)) {
        throw 'Config error: UpstreamHost must not be empty.'
    }
    if ([string]$Config.UpstreamScheme -notin @('http', 'https')) {
        throw "Config error: UpstreamScheme must be http or https (got '$($Config.UpstreamScheme)')."
    }
    if ([string]$Config.CORSAllowOrigin -and [string]$Config.CORSAllowOrigin -notmatch '^(https?://[A-Za-z0-9_.:\-]+|null)$') {
        throw "Config error: CORSAllowOrigin must be an origin like https://pivot.claude.ai (got '$($Config.CORSAllowOrigin)')."
    }
}

function Test-PortFree {
    <# True when nothing is listening on the loopback port (works even with SO_REUSEADDR listeners). #>
    param([int]$Port)
    return -not [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1)
}

function Assert-PortFree {
    <# Throws when a port is taken by something else; the current gateway port is allowed. #>
    param([int]$Port, [int]$SkipIfBusy = -1)
    if ($Port -eq $SkipIfBusy) { return }
    if (-not (Test-PortFree $Port)) {
        throw "Port $Port is already in use by another program."
    }
}

function Normalize-PathForNginx {
    <# nginx on Windows wants forward slashes and escaped spaces/quotes. #>
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path).Replace('\', '/')
    return $full.Replace('"', '\"').Replace(' ', '\ ')
}

function ConvertTo-SafeNginxValue {
    <# Drops characters that could break out of an nginx directive. #>
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    return ($Value -replace '[^\w.@:/%+\-]', '')
}

function ConvertTo-SafeDisplayName {
    <# display_name is a JSON string value, so spaces and dots are fine; no quotes or backslashes. #>
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    return ($Value -replace '[^\w.@:/%+\- ]', '')
}

function ConvertTo-NginxConfig {
    <# Renders the full nginx.conf for the given settings. Pure function. #>
    # [CmdletBinding()] lets the parameter names be splatted from a hashtable.
    [CmdletBinding()]
    param(
        [int]$ListenPort,
        [string]$UpstreamHost,
        [int]$UpstreamPort,
        [string]$ModelsJson,
        [string]$CORSAllowOrigin = 'https://pivot.claude.ai',
        [string]$UpstreamScheme = 'http',
        [string]$CertFile,
        [string]$KeyFile,
        [string]$AuthToken = '',
        [string]$StainlessHeaders = $script:DefaultStainlessHeaders
    )

    if ($null -eq $ModelsJson) {
        $ModelsJson = (ConvertTo-ModelsResponse @(@{ id = 'claude-opus-4-7'; display_name = 'Claude Opus 4.7' })).Replace("'", "\'")
    }
    $ModelsJson = $ModelsJson.Replace("'", "\'").Replace("`r", '').Replace("`n", '')

    $upstreamHost = ConvertTo-SafeNginxValue $UpstreamHost
    if (-not $upstreamHost) { throw 'UpstreamHost resolved to an empty value.' }
    $origin = ConvertTo-SafeNginxValue $CORSAllowOrigin
    $scheme = if ($UpstreamScheme -eq 'https') { 'https' } else { 'http' }
    $upstreamHostHeader = if ($UpstreamPort -in @(80, 443)) { $upstreamHost } else { "${upstreamHost}:$UpstreamPort" }

    # Token from Claude Code's settings, used only when the caller sends none.
    $authFallback = ''
    if ($AuthToken -and $AuthToken -match '^[A-Za-z0-9._~+/=-]+$') {
        $authFallback = "Bearer $AuthToken"
    }

    $certInclude = ''
    if ($CertFile) {
        $certInclude = @"
        ssl_certificate      "$(Normalize-PathForNginx $CertFile)";
        ssl_certificate_key  "$(Normalize-PathForNginx $KeyFile)";
        ssl_protocols        TLSv1.2 TLSv1.3;

"@
    }

    $template = @'
# Generated by Claude Office Gateway. Do not edit by hand: change config.json
# (or use `claude-office-gateway set-port 15443`) and the gateway regenerates it.

worker_processes  1;
error_log  logs/error.log  warn;
pid        logs/nginx.pid;

events {
    worker_connections  1024;
}

http {
    include       ../conf/mime.types;
    default_type  application/octet-stream;
    sendfile      on;
    keepalive_timeout  65;

    # The echoed x-stainless-* header list is long; the default hash is too small.
    map_hash_bucket_size 128;
    map_hash_max_size    4096;

    log_format office_gateway '$remote_addr - $time_local "$request" $status $body_bytes_sent '
                              'origin="$http_origin" upstream="$upstream_status" '
                              'request_time="$request_time" upstream_time="$upstream_response_time"';

    # Echo whatever headers the Office WebView asks for. The Anthropic SDK sends
    # x-stainless-* headers and fails with a generic network error when the CORS
    # preflight comes back without them.
    map $http_access_control_request_headers $cors_allow_headers {
        default $http_access_control_request_headers;
        "" "__STAINLESS_HEADERS__";
    }

    # Private Network Access: only answer for the allowed origin; localhost
    # pages (file://, app://) legitimately send no Origin at all.
    # The Office add-in sends x-api-key; most proxies expect a bearer token.
    # Caller credentials win, in this order: Authorization, x-api-key, then the
    # token Claude Code uses. The last step is why the Office add-in works even
    # when its token field is empty.
    map $http_x_api_key $cog_xapi_auth {
        default "Bearer $http_x_api_key";
        ""      "";
    }

    map $http_authorization $cog_caller_auth {
        default $http_authorization;
        ""      $cog_xapi_auth;
    }

    map $cog_caller_auth $forward_authorization_map {
        default $cog_caller_auth;
        ""      "__AUTH_FALLBACK__";
    }

    map $http_origin $cors_allow_origin {
        default                 "";
        "__CORS_ORIGIN__"       "__CORS_ORIGIN__";
        "null"                  "null";
        ""                      "*";
    }

    server {
        listen       127.0.0.1:__LISTEN_PORT__ ssl;
        server_name  127.0.0.1 localhost;
__CERT_INCLUDE__
        access_log  logs/requests.log  office_gateway;

        add_header Access-Control-Allow-Origin $cors_allow_origin always;
        add_header Access-Control-Allow-Methods "GET, POST, PUT, PATCH, DELETE, OPTIONS" always;
        add_header Access-Control-Allow-Headers $cors_allow_headers always;
        add_header Access-Control-Allow-Private-Network "true" always;
        add_header Access-Control-Max-Age 86400 always;
        add_header Vary Origin always;

        location = /healthz {
            default_type text/plain;
            return 200 "claude-office-gateway ok\n";
        }

        # Prefer the upstream's model list: the ids the Office picker offers must
        # be ids the upstream accepts. cc-switch 404s this endpoint, so fall back
        # to the static list when the upstream does not implement it.
        location = /v1/models {
            if ($request_method = OPTIONS) {
                return 204;
            }

            proxy_http_version 1.1;
            proxy_hide_header Access-Control-Allow-Origin;
            proxy_hide_header Access-Control-Allow-Methods;
            proxy_hide_header Access-Control-Allow-Headers;
            proxy_hide_header Access-Control-Allow-Private-Network;
            proxy_hide_header Access-Control-Max-Age;
            proxy_hide_header Vary;
            proxy_set_header Host __UPSTREAM_HOST_HEADER__;
            proxy_set_header Authorization $forward_authorization_map;
            proxy_set_header X-API-Key $http_x_api_key;
            proxy_set_header Accept-Encoding "";
            proxy_set_header Origin "";
            proxy_set_header Referer "";
            proxy_pass __UPSTREAM_URL__;
            proxy_intercept_errors on;
            error_page 404 405 = @static_models;
        }

        location @static_models {
            default_type application/json;
            return 200 '__MODELS_JSON__';
        }

        location / {
            if ($request_method = OPTIONS) {
                return 204;
            }

            proxy_http_version 1.1;
            proxy_buffering off;
            proxy_read_timeout 3600s;
            proxy_send_timeout 3600s;

            proxy_hide_header Access-Control-Allow-Origin;
            proxy_hide_header Access-Control-Allow-Methods;
            proxy_hide_header Access-Control-Allow-Headers;
            proxy_hide_header Access-Control-Allow-Private-Network;
            proxy_hide_header Access-Control-Max-Age;
            proxy_hide_header Vary;

            # Do not add X-Forwarded-For / X-Forwarded-Proto: local proxies such
            # as magpie treat requests carrying forwarding headers as coming from
            # another machine and answer 403. The upstream is on loopback anyway.
            proxy_set_header Host __UPSTREAM_HOST_HEADER__;
            proxy_set_header Authorization $forward_authorization_map;
            proxy_set_header X-API-Key $http_x_api_key;
            proxy_set_header Accept-Encoding "";
            # magpie answers 403 to any request that carries an Origin (it assumes
            # a web page is calling it directly). The Office WebView talks to this
            # gateway, not to the upstream, so strip the browser markers here; the
            # gateway's own Origin allow-list is what gates browser access.
            proxy_set_header Origin "";
            proxy_set_header Referer "";
            proxy_pass __UPSTREAM_URL__;
        }
    }
}
'@

    $rendered = $template.
        Replace('__STAINLESS_HEADERS__', $StainlessHeaders).
        Replace('__AUTH_FALLBACK__', $authFallback).
        Replace('__CORS_ORIGIN__', $origin).
        Replace('__LISTEN_PORT__', [string]$ListenPort).
        Replace('__CERT_INCLUDE__', $certInclude.TrimEnd()).
        Replace('__MODELS_JSON__', $ModelsJson).
        Replace('__UPSTREAM_HOST_HEADER__', $upstreamHostHeader).
        Replace('__UPSTREAM_URL__', "${scheme}://${upstreamHost}:$UpstreamPort")

    return ($rendered -replace "`r`n", "`n")
}

function ConvertTo-ModelsResponse {
    <# Builds the /v1/models JSON payload for the configured model list. #>
    param([Parameter(Mandatory = $true)]$Models)

    $items = @()
    foreach ($model in $Models) {
        $id = [string]$model.id
        $name = if ($model.display_name) { [string]$model.display_name } else { $id }
        $items += ('{{"type":"model","id":"{0}","name":"{0}","display_name":"{1}","created_at":"2026-01-01T00:00:00Z"}}' -f (ConvertTo-SafeNginxValue $id), (ConvertTo-SafeDisplayName $name))
    }
    $first = if ($items.Count -gt 0) { ConvertTo-SafeNginxValue $Models[0].id } else { '' }
    $last = if ($items.Count -gt 0) { ConvertTo-SafeNginxValue $Models[$items.Count - 1].id } else { '' }
    return ('{{"data":[{0}],"has_more":false,"first_id":"{1}","last_id":"{2}"}}' -f ($items -join ','), $first, $last)
}

function Write-GatewayNginxConfig {
    <# Renders and writes logs/nginx.conf; returns the path. #>
    param([string]$InstallDir = (Get-GatewayInstallDir), $Config = (Get-GatewayConfig -InstallDir $InstallDir))

    $modelsJson = (ConvertTo-ModelsResponse -Models $Config.Models).Replace("'", "\'")
    $tls = Resolve-TlsFiles -InstallDir $InstallDir -Config $Config
    $conf = ConvertTo-NginxConfig `
        -ListenPort ([int]$Config.ListenPort) `
        -UpstreamHost $Config.UpstreamHost `
        -UpstreamPort ([int]$Config.UpstreamPort) `
        -UpstreamScheme $Config.UpstreamScheme `
        -ModelsJson $modelsJson `
        -CORSAllowOrigin $Config.CORSAllowOrigin `
        -CertFile $tls.CertFile `
        -KeyFile $tls.KeyFile `
        -AuthToken ([string]$(if ($Config.PSObject.Properties['UpstreamToken']) { $Config.UpstreamToken } else { '' }))

    $logsDir = Join-Path $InstallDir 'logs'
    if (-not (Test-Path $logsDir)) { New-Item -ItemType Directory -Path $logsDir -Force | Out-Null }
    $path = Get-GatewayNginxConf -InstallDir $InstallDir
    [System.IO.File]::WriteAllText($path, $conf, (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

# ---------------------------------------------------------------------------
# TLS material
# ---------------------------------------------------------------------------

function Resolve-TlsFiles {
    <# Returns the certificate paths nginx should use; throws if none exist. #>
    param([string]$InstallDir = (Get-GatewayInstallDir), $Config = (Get-GatewayConfig -InstallDir $InstallDir))

    $material = Resolve-TlsMaterial -InstallDir $InstallDir -Config $Config
    if ($null -eq $material) {
        throw 'No TLS certificate available. Provide one with `claude-office-gateway set-cert <cert.pem> <key.pem>`, or enable AutoGenerateCert.'
    }
    return @{ CertFile = Normalize-PathForNginx $material.CertPath; KeyFile = Normalize-PathForNginx $material.KeyPath }
}

function Resolve-TlsMaterial {
    <#
        Resolves the certificate the gateway should serve.
        Priority: explicit CertFile in config > certs/server.pem > generated cert.
        Returns @{CertPath; KeyPath; Source} or $null when nothing can be produced
        (e.g. the crypto provider is unavailable in this PowerShell host).
    #>
    param([string]$InstallDir = (Get-GatewayInstallDir), $Config = (Get-GatewayConfig -InstallDir $InstallDir))

    if ($Config.CertFile -and $Config.KeyFile) {
        $cert = if ([System.IO.Path]::IsPathRooted($Config.CertFile)) { $Config.CertFile } else { Join-Path $InstallDir $Config.CertFile }
        $key = if ([System.IO.Path]::IsPathRooted($Config.KeyFile)) { $Config.KeyFile } else { Join-Path $InstallDir $Config.KeyFile }
        if (-not (Test-Path $cert) -or -not (Test-Path $key)) {
            throw "Configured certificate is missing: $cert / $key"
        }
        return @{ CertPath = $cert; KeyPath = $key; Source = 'user' }
    }

    $certDir = Get-GatewayCertDir -InstallDir $InstallDir
    $cert = Join-Path $certDir 'server.pem'
    $key = Join-Path $certDir 'server-key.pem'
    if ((Test-Path $cert) -and (Test-Path $key)) {
        return @{ CertPath = $cert; KeyPath = $key; Source = 'user' }
    }

    if (-not $Config.AutoGenerateCert) { return $null }
    return New-AutoCertificate -InstallDir $InstallDir
}

function Install-UserCertificate {
    <# Copies a user-supplied PEM certificate/key pair into certs/ and records it in config.json. #>
    param(
        [Parameter(Mandatory = $true)][string]$InstallDir,
        [Parameter(Mandatory = $true)][string]$CertFile,
        [Parameter(Mandatory = $true)][string]$KeyFile
    )

    foreach ($file in @($CertFile, $KeyFile)) {
        if (-not (Test-Path $file)) { throw "Certificate file not found: $file" }
    }
    $certText = [System.IO.File]::ReadAllText($CertFile)
    $keyText = [System.IO.File]::ReadAllText($KeyFile)
    if ($certText -notmatch 'BEGIN CERTIFICATE') { throw "Not a PEM certificate: $CertFile" }
    if ($keyText -notmatch 'BEGIN (RSA |EC )?PRIVATE KEY') { throw "Not a PEM private key: $KeyFile" }

    $certDir = Get-GatewayCertDir -InstallDir $InstallDir
    if (-not (Test-Path $certDir)) { New-Item -ItemType Directory -Path $certDir -Force | Out-Null }
    $destCert = Join-Path $certDir 'server.pem'
    $destKey = Join-Path $certDir 'server-key.pem'
    [System.IO.File]::WriteAllText($destCert, $certText, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText($destKey, $keyText, (New-Object System.Text.UTF8Encoding($false)))

    $config = Get-GatewayConfig -InstallDir $InstallDir
    $config.CertFile = 'certs/server.pem'
    $config.KeyFile = 'certs/server-key.pem'
    Save-GatewayConfig -InstallDir $InstallDir -Config $config | Out-Null
    return @{ CertPath = $destCert; KeyPath = $destKey; Source = 'user' }
}

function New-AutoCertificate {
    <#
        Creates certs/server.pem + server-key.pem for 127.0.0.1 and localhost,
        reusing the machine's mkcert CA when installed so Office trusts it.
        Returns $null (and writes a warning) when no crypto provider is usable.
    #>
    param([Parameter(Mandatory = $true)][string]$InstallDir)

    $certDir = Get-GatewayCertDir -InstallDir $InstallDir
    if (-not (Test-Path $certDir)) { New-Item -ItemType Directory -Path $certDir -Force | Out-Null }
    $destCert = Join-Path $certDir 'server.pem'
    $destKey = Join-Path $certDir 'server-key.pem'

    if ($null -ne ([System.Security.Cryptography.X509Certificates.X509Certificate2].GetMethod('CreateFromPemFile'))) {
        $caRoot = Join-Path $env:LOCALAPPDATA 'mkcert'
        if (Test-Path $caRoot) {
            $caPem = Get-ChildItem $caRoot -Filter 'rootCA.pem' -ErrorAction SilentlyContinue | Select-Object -First 1
            $caKey = Get-ChildItem $caRoot -Filter 'rootCA-key.pem' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($caPem -and $caKey) {
                if (New-CertificateWithMkcertCa -CaCert $caPem.FullName -CaKey $caKey.FullName -DestCert $destCert -DestKey $destKey) {
                    return @{ CertPath = $destCert; KeyPath = $destKey; Source = 'mkcert' }
                }
            }
        }
    }

    if (New-SelfSignedCertificatePem -DestCert $destCert -DestKey $destKey) {
        Write-Warning 'Generated a self-signed certificate. Office may warn until it trusts it; run `mkcert -install` and delete certs\ then rerun the tray "Regenerate certificate" to use the mkcert CA.'
        return @{ CertPath = $destCert; KeyPath = $destKey; Source = 'self' }
    }

    Write-Warning 'No crypto provider available: supply a certificate with `claude-office-gateway set-cert`.'
    return $null
}

function New-SelfSignedCertificatePem {
    <#
        Builds a self-signed cert for 127.0.0.1/localhost and writes PEM files.
        Windows PowerShell 5.1 cannot export a CNG private key as PKCS#8, so the
        pair goes through a temporary PFX and is split with openssl (Git for
        Windows ships one; OpenSSL 3 is also present on many Windows 11 builds).
    #>
    param([string]$DestCert, [string]$DestKey)

    $openssl = Find-OpensslExe
    if (-not $openssl) {
        Write-Verbose 'openssl not found; cannot split the generated key into PEM.'
        return $false
    }

    $rsa = $null
    $cert = $null
    $workDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cog-cert-" + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $workDir -Force | Out-Null
        $pfx = Join-Path $workDir 'server.pfx'

        $san = New-Object System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder
        $san.AddIpAddress([System.Net.IPAddress]::Parse('127.0.0.1'))
        $san.AddDnsName('localhost')
        $san.AddIpAddress([System.Net.IPAddress]::Parse('::1'))

        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
            'CN=127.0.0.1', $rsa,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $request.CertificateExtensions.Add($san.Build())
        $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new(
            [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]'DigitalSignature, KeyEncipherment', $false))

        $notBefore = [DateTimeOffset]::UtcNow.AddDays(-1)
        $notAfter = [DateTimeOffset]::UtcNow.AddYears(10)
        $cert = $request.CreateSelfSigned($notBefore, $notAfter)
        [System.IO.File]::WriteAllBytes($pfx, $cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx))

        $keyText = (& $openssl pkcs12 -in $pfx -nodes -nocerts -passin pass: 2>$null | Out-String)
        $certText = (& $openssl pkcs12 -in $pfx -nodes -nokeys -passin pass: 2>$null | Out-String)

        # openssl prefixes keys with Bag Attributes; keep only the PEM blocks.
        $keyMatch = [regex]::Match($keyText, '-----BEGIN (?:RSA )?PRIVATE KEY-----.*?-----END (?:RSA )?PRIVATE KEY-----', 'Singleline')
        $certMatch = [regex]::Match($certText, '-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----', 'Singleline')
        if (-not $keyMatch.Success -or -not $certMatch.Success) {
            Write-Verbose 'openssl did not produce a PEM key pair.'
            return $false
        }
        $keyPem = $keyMatch.Value + "`n"
        $certPem = $certMatch.Value + "`n"
    } catch {
        Write-Verbose "Self-signed certificate creation failed: $($_.Exception.Message)"
        return $false
    } finally {
        if ($rsa) { $rsa.Dispose() }
        if ($cert) { $cert.Dispose() }
        Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue
    }

    [System.IO.File]::WriteAllText($DestCert, $certPem, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText($DestKey, $keyPem, (New-Object System.Text.UTF8Encoding($false)))
    return $true
}

function Find-OpensslExe {
    $installDir = Get-GatewayInstallDir
    $candidates = @(
        (Join-Path $installDir 'openssl.exe'),
        (Join-Path $installDir 'openssl\bin\openssl.exe'),
        'C:\Program Files\Git\usr\bin\openssl.exe',
        'C:\Program Files\Git\mingw64\bin\openssl.exe'
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path $candidate)) { return $candidate }
    }
    $command = Get-Command openssl -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    return $null
}

function New-CertificateWithMkcertCa {
    <# Signs a 127.0.0.1 certificate with mkcert's CA so browsers already trust it. #>
    param([string]$CaCert, [string]$CaKey, [string]$DestCert, [string]$DestKey)

    $rsa = $null
    $cert = $null
    $leaf = $null
    $pfx = Join-Path ([System.IO.Path]::GetTempPath()) ("cog-{0}.pfx" -f [guid]::NewGuid().ToString('N'))
    try {
        $ca = [System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPemFile($CaCert, $CaKey)
        if (-not $ca.HasPrivateKey) { return $false }

        $san = New-Object System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder
        $san.AddIpAddress([System.Net.IPAddress]::Parse('127.0.0.1'))
        $san.AddDnsName('localhost')

        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
            'CN=127.0.0.1', $rsa,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $request.CertificateExtensions.Add($san.Build())
        $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($false, $false, 0))
        $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new([System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature -bor [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyEncipherment, $false))
        $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new([System.Security.Cryptography.OidCollection]@([System.Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.1')), $false))

        $serial = New-Object byte[] 16
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        $rng.GetBytes($serial)
        $serial[0] = $serial[0] -band 0x7F
        if ($serial[0] -eq 0) { $serial[0] = 1 }

        $notBefore = [DateTimeOffset]::UtcNow.AddDays(-1)
        $notAfter = [DateTimeOffset]::UtcNow.AddDays(825)
        $issued = $request.Create($ca, $notBefore, $notAfter, $serial)
        $leaf = $issued.CopyWithPrivateKey($rsa)

        # One PFX round trip gives us the certificate with its private key, which
        # exports as a matching PKCS#8 key file for nginx.
        [System.IO.File]::WriteAllBytes($pfx, $leaf.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx))
        $cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($pfx, '', [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
        $keyPem = ConvertTo-Pem 'PRIVATE KEY' $cert.GetRSAPrivateKey().ExportPkcs8PrivateKey()
        $certPem = Export-Pem $cert
    } catch {
        return $false
    } finally {
        foreach ($item in @($leaf, $cert, $ca, $rsa)) { if ($item) { $item.Dispose() } }
        Remove-Item $pfx -Force -ErrorAction SilentlyContinue
    }

    [System.IO.File]::WriteAllText($DestCert, $certPem, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText($DestKey, $keyPem, (New-Object System.Text.UTF8Encoding($false)))
    return $true
}

function ConvertTo-Pem {
    <# Wraps DER bytes in PEM armor (Windows PowerShell 5.1 lacks the *Pem helpers). #>
    param([Parameter(Mandatory = $true)][string]$Label, [Parameter(Mandatory = $true)][byte[]]$Bytes)
    $b64 = [Convert]::ToBase64String($Bytes, [Base64FormattingOptions]::InsertLineBreaks)
    return "-----BEGIN $Label-----`n$b64`n-----END $Label-----`n"
}

function Export-Pem {
    param([Parameter(Mandatory = $true)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate)
    $bytes = $Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert)
    return ConvertTo-Pem 'CERTIFICATE' $bytes
}

function Get-GatewayStatus {
    <# Probes the HTTPS endpoint; returns @{Running; Detail; ListenPort; UpstreamPort}. #>
    param($Config = (Get-GatewayConfig))
    $port = [int]$Config.ListenPort
    $url = "https://127.0.0.1:$port/healthz"
    try {
        [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
        $request = [System.Net.HttpWebRequest]::Create($url)
        $request.Method = 'GET'
        $request.Timeout = 2000
        $request.UserAgent = 'claude-office-gateway'
        $response = $request.GetResponse()
        $response.Close()
        return @{ Running = $true; Detail = "running on https://127.0.0.1:$port"; ListenPort = $port; UpstreamPort = $Config.UpstreamPort }
    } catch {
        return @{ Running = $false; Detail = "not answering on https://127.0.0.1:$port"; ListenPort = $port; UpstreamPort = $Config.UpstreamPort }
    }
}

# ---------------------------------------------------------------------------
# Service management (NSSM)
# ---------------------------------------------------------------------------

function Find-NssmExe {
    $candidates = @(
        (Join-Path (Get-GatewayInstallDir) 'nssm\nssm.exe'),
        (Join-Path (Get-GatewayInstallDir) 'nssm.exe'),
        (Join-Path $env:ProgramData 'chocolatey\lib\NSSM\tools\nssm.exe'),
        (Join-Path $env:ProgramData 'chocolatey\bin\nssm.exe')
    )
    if ($env:COG_NSSM) { $candidates = @($env:COG_NSSM) + $candidates }
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path $candidate)) { return $candidate }
    }
    $command = Get-Command nssm -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    throw 'NSSM not found. Install it (winget install NSSM.NSSM or choco install nssm) or put nssm.exe in the gateway folder.'
}

function Invoke-Nssm {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
    $exe = Find-NssmExe
    $output = & $exe @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "nssm $($Arguments -join ' ') failed: $output"
    }
    return $output
}

function Test-GatewayService {
    param([string]$Name = 'claude-office-gateway')
    [bool](Get-Service -Name $Name -ErrorAction SilentlyContinue)
}

function Get-NginxServiceArguments {
    <#
        Command line for the nginx service. Without this nginx falls back to
        conf/nginx.conf and silently serves the stock/legacy configuration instead
        of the generated logs/nginx.conf.
    #>
    param([string]$InstallDir = (Get-GatewayInstallDir))
    $prefix = [System.IO.Path]::GetFullPath($InstallDir).Replace('\', '/').TrimEnd('/') + '/'
    return "-p `"$prefix`" -c logs/nginx.conf"
}

function Set-GatewayService {
    <# Creates or updates the Windows service that runs nginx in the install directory. #>
    param(
        [string]$InstallDir = (Get-GatewayInstallDir),
        [string]$Name = 'claude-office-gateway'
    )

    $nginx = Join-Path $InstallDir 'nginx.exe'
    if (-not (Test-Path $nginx)) { throw "nginx.exe not found in $InstallDir (run scripts\setup-windows.ps1 first)." }
    $logDir = Join-Path $InstallDir 'logs'
    if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

    if (-not (Test-GatewayService -Name $Name)) {
        Invoke-Nssm install $Name (Resolve-Path $nginx).Path | Out-Null
    }
    Invoke-Nssm set $Name Application (Resolve-Path $nginx).Path | Out-Null
    Invoke-Nssm set $Name AppDirectory $InstallDir | Out-Null
    Invoke-Nssm set $Name AppParameters (Get-NginxServiceArguments -InstallDir $InstallDir) | Out-Null
    Invoke-Nssm set $Name AppNoConsole 1 | Out-Null
    Invoke-Nssm set $Name AppStopMethodSkip 7 | Out-Null
    Invoke-Nssm set $Name Start SERVICE_AUTO_START | Out-Null
    Invoke-Nssm set $Name DisplayName 'Claude Office Gateway' | Out-Null
    Invoke-Nssm set $Name Description 'HTTPS + CORS gateway used by Claude for Word/PowerPoint (nginx)' | Out-Null
    Invoke-Nssm set $Name AppStdout (Join-Path $logDir 'service.out.log') | Out-Null
    Invoke-Nssm set $Name AppStderr (Join-Path $logDir 'service.err.log') | Out-Null
    Invoke-Nssm set $Name AppRotateFiles 1 | Out-Null
    Invoke-Nssm set $Name AppRotateBytes 1048576 | Out-Null
    Invoke-Nssm set $Name ObjectName LocalSystem | Out-Null
    return $Name
}

function Test-IsElevated {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Start-GatewayService {
    param([string]$Name = 'claude-office-gateway')
    $service = Get-Service -Name $Name -ErrorAction Stop
    if ($service.Status -ne 'Running') {
        try {
            Start-Service -Name $Name
        } catch [System.Security.SecurityException] {
            throw "Starting the service needs administrator rights. Run the gateway shortcut as administrator."
        } catch {
            throw
        }
        $service.WaitForStatus('Running', [TimeSpan]::FromSeconds(15))
    }
}

function Stop-GatewayService {
    param([string]$Name = 'claude-office-gateway')
    $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if ($service -and $service.Status -ne 'Stopped') {
        try {
            Stop-Service -Name $Name -Force
        } catch {
            # A service registered by an administrator cannot be stopped by a
            # normal user process; callers offer an elevated retry instead.
            throw (New-Object System.UnauthorizedAccessException ("Stopping service '$Name' needs administrator rights: " + $_.Exception.Message))
        }
        $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(15))
    }
}

function Restart-GatewayServiceElevated {
    <# Asks for elevation once, then restarts (used by the tray and CLI). #>
    param([string]$InstallDir = (Get-GatewayInstallDir), [switch]$Wait)
    $helper = Join-Path (Join-Path $InstallDir 'scripts\powershell') 'restart-service.ps1'
    if (-not (Test-Path $helper)) { throw "Missing $helper" }
    $process = Start-Process powershell.exe -Verb RunAs -PassThru -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $helper, '-InstallDir', $InstallDir
    )
    if ($Wait) { $process.WaitForExit() }
}

function Restart-GatewayService {
    param([string]$Name = 'claude-office-gateway')
    $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if ($service) { Stop-GatewayService -Name $Name }
    if ($service) { Start-GatewayService -Name $Name }
}

function Remove-GatewayService {
    param([string]$Name = 'claude-office-gateway')
    $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if ($service) {
        if ($service.Status -ne 'Stopped') { Stop-GatewayService -Name $Name }
        & sc.exe delete $Name | Out-Null
        Start-Sleep -Milliseconds 500
    }
}

function Test-GatewayNginxConfig {
    <# Runs `nginx -t` against the generated config; throws with nginx output on failure. #>
    param([string]$InstallDir = (Get-GatewayInstallDir))
    $nginx = Join-Path $InstallDir 'nginx.exe'
    if (-not (Test-Path $nginx)) { return 'skipped: nginx.exe is not installed in this folder yet' }
    $previousExitCode = 0
    if (Test-Path variable:global:LASTEXITCODE) { $previousExitCode = $global:LASTEXITCODE }
    $global:LASTEXITCODE = 0
    # PowerShell 5.1 turns native stderr into terminating errors under
    # $ErrorActionPreference = 'Stop', so capture both streams through cmd.
    $output = cmd /c "`"$nginx`" -p `"$InstallDir/`" -c logs/nginx.conf -t 2>&1"
    $exitCode = $LASTEXITCODE
    $global:LASTEXITCODE = $previousExitCode
    if ($exitCode -ne 0) {
        throw ("nginx rejected the generated configuration:`n" + ($output -join "`n"))
    }
    return ($output -join "`n")
}

function Get-PortOwner {
    <# Process id + name listening on a TCP port, or $null. #>
    param([int]$Port)
    $connection = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $connection) { return $null }
    $process = Get-Process -Id $connection.OwningProcess -ErrorAction SilentlyContinue
    return @{ Pid = $connection.OwningProcess; Name = if ($process) { $process.ProcessName } else { 'unknown' } }
}

function Get-GatewayServices {
    <# Finds Windows services whose AppDirectory is an install directory managed by this gateway. #>
    param([string]$InstallDir = (Get-GatewayInstallDir))
    $results = @()
    Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services' -ErrorAction SilentlyContinue | ForEach-Object {
        $parameters = Join-Path $_.PSPath 'Parameters'
        if (Test-Path $parameters) {
            # Strict mode throws on a missing property, so test for existence first.
            $props = Get-ItemProperty $parameters -ErrorAction SilentlyContinue
            $directory = if ($null -ne $props -and $props.PSObject.Properties['AppDirectory']) { $props.AppDirectory } else { $null }
            $application = if ($null -ne $props -and $props.PSObject.Properties['Application']) { $props.Application } else { $null }
            if ($directory -and $application -and $directory.TrimEnd('\') -eq $InstallDir.TrimEnd('\')) {
                $name = $_.PSChildName
                $service = Get-Service -Name $name -ErrorAction SilentlyContinue
                $results += @{ Name = $name; Status = if ($service) { [string]$service.Status } else { 'unknown' } }
            }
        }
    }
    return $results
}

function Backup-GatewayInstall {
    <#
        Moves a legacy install's runtime files into <InstallDir>\legacy-backup-<timestamp>.
        Copying instead of moving lets the caller verify before the user deletes anything.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$LegacyDir,
        [Parameter(Mandatory = $true)][string]$InstallDir,
        [string[]]$Items = @('conf', 'logs', 'html', 'temp', 'start-tray.cmd', 'CLAUDE_OFFICE_GATEWAY_README.md')
    )

    if (-not (Test-Path $LegacyDir)) { return $null }
    if ([System.IO.Path]::GetFullPath($LegacyDir).TrimEnd('\') -eq [System.IO.Path]::GetFullPath($InstallDir).TrimEnd('\')) { return $null }

    $backup = Join-Path $InstallDir ('legacy-backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    New-Item -ItemType Directory -Path $backup -Force | Out-Null
    $copied = @()
    foreach ($item in $Items) {
        $source = Join-Path $LegacyDir $item
        if (Test-Path $source) {
            Copy-Item $source $backup -Recurse -Force
            $copied += $item
        }
    }
    # Keep the legacy TLS certificate usable: offer it as certs/server.pem.
    $legacyCert = Join-Path $LegacyDir 'conf\claude-office.pem'
    $legacyKey = Join-Path $LegacyDir 'conf\claude-office-key.pem'
    if ((Test-Path $legacyCert) -and (Test-Path $legacyKey)) {
        $certDir = Get-GatewayCertDir -InstallDir $InstallDir
        New-Item -ItemType Directory -Path $certDir -Force | Out-Null
        Copy-Item $legacyCert (Join-Path $certDir 'server.pem') -Force
        Copy-Item $legacyKey (Join-Path $certDir 'server-key.pem') -Force
        $copied += 'conf\claude-office.pem -> certs\server.pem'
    }
    return @{ BackupDir = $backup; Copied = $copied }
}

function Get-LegacyPorts {
    <#
        Reads listen/upstream ports out of a legacy nginx.conf. Commented-out
        directives are ignored: the stock nginx.conf ships a commented
        `fastcgi_pass 127.0.0.1:9000` block that must not be mistaken for the
        upstream, and `[^:/]` style character classes match newlines, so the
        active text is stripped of comments first and patterns stay single-line.
    #>
    param([Parameter(Mandatory = $true)][string]$ConfText)

    $active = ($ConfText -split "\r?\n" |
        Where-Object { $_ -notmatch '^\s*#' }) -join "`n"

    $listen = 15744
    $listenMatch = [regex]::Match($active, 'listen\s+[^\s:]+:(\d+)\s+ssl')
    if ($listenMatch.Success) { $listen = [int]$listenMatch.Groups[1].Value }

    $upstream = 15742
    $upstreamMatch = [regex]::Match($active, 'proxy_pass\s+https?://([^\s:/]+):(\d+)')
    if ($upstreamMatch.Success) { $upstream = [int]$upstreamMatch.Groups[2].Value }

    $scheme = 'http'
    if ($upstreamMatch.Success -and $upstreamMatch.Value -match 'https://') { $scheme = 'https' }

    $hostName = '127.0.0.1'
    if ($upstreamMatch.Success) { $hostName = $upstreamMatch.Groups[1].Value }

    return [ordered]@{ ListenPort = $listen; UpstreamPort = $upstream; UpstreamHost = $hostName; UpstreamScheme = $scheme }
}

function Get-ClaudeCodeSettings {
    <#
        Reads the endpoint Claude Code itself uses, so the gateway applies the same
        configuration instead of keeping a second copy of it:

            %USERPROFILE%\.claude\settings.json
              env.ANTHROPIC_BASE_URL   -> upstream scheme/host/port
              env.ANTHROPIC_AUTH_TOKEN -> used when the client sends no Authorization
              env.ANTHROPIC_MODEL      -> fallback model for /v1/models

        Returns $null when the file does not exist. Individual values may be $null.
    #>
    param([string]$SettingsPath = (Join-Path $HOME '.claude\settings.json'))

    if (-not (Test-Path $SettingsPath)) { return $null }
    try {
        $document = Get-Content $SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Verbose "Could not read $SettingsPath : $($_.Exception.Message)"
        return $null
    }

    $bag = @{}
    if ($null -ne $document -and $document.PSObject.Properties['env']) {
        foreach ($property in $document.env.PSObject.Properties) { $bag[$property.Name] = [string]$property.Value }
    }

    $result = [ordered]@{
        SettingsPath   = $SettingsPath
        BaseUrl        = $null
        UpstreamScheme = $null
        UpstreamHost   = $null
        UpstreamPort   = $null
        Token          = $null
        Model          = $null
        Models         = @()
    }

    $baseUrl = $bag['ANTHROPIC_BASE_URL']
    $uri = $null
    if ($baseUrl -and [System.Uri]::TryCreate($baseUrl, [System.UriKind]::Absolute, [ref]$uri)) {
        $result.BaseUrl = $baseUrl
        $result.UpstreamScheme = $uri.Scheme
        $result.UpstreamHost = $uri.Host
        $result.UpstreamPort = if ($uri.IsDefaultPort) { if ($uri.Scheme -eq 'https') { 443 } else { 80 } } else { $uri.Port }
    }

    foreach ($key in @('ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_API_KEY')) {
        if ($bag[$key]) { $result.Token = $bag[$key]; break }
    }
    # The model Claude Code actually runs, then the per-tier overrides.
    $topLevelModel = $null
    if ($null -ne $document -and $document.PSObject.Properties['model']) { $topLevelModel = [string]$document.model }
    foreach ($candidate in @($topLevelModel, $bag['ANTHROPIC_MODEL'], $bag['ANTHROPIC_DEFAULT_OPUS_MODEL'], $bag['ANTHROPIC_DEFAULT_SONNET_MODEL'], $bag['ANTHROPIC_DEFAULT_HAIKU_MODEL'], $bag['ANTHROPIC_SMALL_FAST_MODEL'])) {
        if ($candidate) { $result.Model = $candidate; break }
    }

    # modelPicker.options is the list Claude Code offers; reuse it verbatim so the
    # Office picker shows the same ids and labels.
    if ($null -ne $document -and $document.PSObject.Properties['modelPicker']) {
        $picker = $document.modelPicker
        if ($null -ne $picker -and $picker.PSObject.Properties['options']) {
            foreach ($option in @($picker.options)) {
                if ($null -eq $option -or -not $option.PSObject.Properties['model']) { continue }
                $id = [string]$option.model
                if (-not $id) { continue }
                $label = if ($option.PSObject.Properties['label'] -and $option.label) { [string]$option.label } else { $id }
                $result.Models += @([ordered]@{ id = $id; display_name = $label })
            }
        }
    }

    return $result
}
