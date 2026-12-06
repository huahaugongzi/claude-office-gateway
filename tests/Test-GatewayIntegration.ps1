#Requires -Version 5.1
<#
    Integration test: real nginx, a fake upstream, real HTTPS requests.

    Verifies the user-facing promise of this repo:
      * the gateway serves HTTPS on the configured port
      * changing the port really moves the listener and leaves the old port dead
      * CORS preflight echoes the x-stainless-* headers the Office SDK sends
      * /v1/models is answered locally, other requests reach the upstream
      * requests from a disallowed Origin get no CORS permission

    Needs nginx.exe: either $env:COG_NGINX (path) or the production install
    (D:\Program Files (x86)\claude-office\nginx.exe) or nginx on PATH.

    Run: powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-GatewayIntegration.ps1
#>
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\powershell\ClaudeOfficeGateway.ps1')

$script:failures = 0
$script:passed = 0
function Assert-True([bool]$condition, $message) {
    if ($condition) { $script:passed++; Write-Host "  ok: $message" }
    else { $script:failures++; Write-Host "  FAIL: $message" -ForegroundColor Red }
}
function Assert-Throws([scriptblock]$block, $message) {
    try { & $block | Out-Null; $script:failures++; Write-Host "  FAIL: $message (no error)" -ForegroundColor Red }
    catch { $script:passed++; Write-Host "  ok: $message" }
}
function Assert-Equal($expected, $actual, $message) {
    if ("$expected" -eq "$actual") { $script:passed++; Write-Host "  ok: $message" }
    else { $script:failures++; Write-Host "  FAIL: $message (expected [$expected], got [$actual])" -ForegroundColor Red }
}

function Find-Nginx {
    $candidates = @($env:COG_NGINX, 'D:\Program Files (x86)\claude-office\nginx.exe')
    foreach ($candidate in $candidates) { if ($candidate -and (Test-Path $candidate)) { return $candidate } }
    $command = Get-Command nginx -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    return $null
}

$nginx = Find-Nginx
if (-not $nginx) { Write-Host 'SKIP: nginx.exe not found (set COG_NGINX)' -ForegroundColor Yellow; exit 0 }

function Get-FreePort {
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    $listener.Stop()
    return $port
}

function Wait-Listening([int]$port, [int]$timeoutMs = 8000) {
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-PortFree -Port $port)) { return $true }
        Start-Sleep -Milliseconds 150
    }
    return $false
}

function Request([string]$path, [string]$origin = 'https://pivot.claude.ai', [string]$method = 'GET', [hashtable]$headers = @{}) {
    # ($args is an automatic variable; never assign to it.)
    # -i keeps the response headers in the output (204 preflights have no body).
    $curlArgs = @('-s', '-k', '-i', '--noproxy', '*', '-w', "`n%{http_code}", '--max-time', '5',
                  "https://127.0.0.1:$script:port$path")
    if ($method -ne 'GET') { $curlArgs += @('-X', $method, '--data', '{}') }
    if ($origin) { $curlArgs += @('-H', "Origin: $origin") }
    foreach ($key in $headers.Keys) { $curlArgs += @('-H', "$key`: $($headers[$key])") }
    $output = & 'curl.exe' @curlArgs
    $lines = $output -split "`n"
    $status = [int]($lines[-1])
    $body = ($lines[0..($lines.Count - 2)] -join "`n")
    return @{ Status = $status; Body = $body; Raw = ($output -join "`n") }
}

# Prepare a throw-away install: nginx.exe plus its stock conf/ (mime.types etc.).
$install = Join-Path ([System.IO.Path]::GetTempPath()) ("cog-it-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $install -Force | Out-Null
Copy-Item $nginx (Join-Path $install 'nginx.exe')
$nginxHome = Split-Path $nginx
if (-not (Test-Path (Join-Path $nginxHome 'conf\mime.types'))) { throw "Cannot find conf\mime.types next to $nginx" }
Copy-Item (Join-Path $nginxHome 'conf') (Join-Path $install 'conf') -Recurse
foreach ($dir in @('temp', 'logs')) { New-Item -ItemType Directory -Path (Join-Path $install $dir) -Force | Out-Null }
Get-ChildItem (Join-Path $install 'conf') -Filter '*.pem' | Remove-Item -Force
. (Join-Path $PSScriptRoot 'New-TestCertificate.ps1')
$testCerts = New-TestCertificates
Copy-Item $testCerts.CertPath (Join-Path $install 'conf\server.pem') -Force
Copy-Item $testCerts.KeyPath (Join-Path $install 'conf\server-key.pem') -Force

# Fake upstream that answers like cc-switch: records what it received.
$upstreamPort = Get-FreePort
$bodyFile = Join-Path $install 'upstream-hit.json'
$modeFile = Join-Path $install 'upstream-mode.txt'
$fakeUpstream = Join-Path $install 'upstream.ps1'
@"
`$listener = New-Object System.Net.HttpListener
`$listener.Prefixes.Add('http://127.0.0.1:$upstreamPort/')
`$listener.Start()
while (`$true) {
    `$context = `$listener.GetContext()
    `$request = `$context.Request
    `$record = @{ path = `$request.Url.AbsolutePath; method = `$request.HttpMethod; host = `$request.Headers['Host']; authorization = `$request.Headers['Authorization']; xff = `$request.Headers['X-Forwarded-For']; xfp = `$request.Headers['X-Forwarded-Proto']; origin = `$request.Headers['Origin']; referer = `$request.Headers['Referer'] }
    [System.IO.File]::WriteAllText('$bodyFile', (`$record | ConvertTo-Json -Compress))
    if (`$request.HttpMethod -eq 'OPTIONS') { `$context.Response.StatusCode = 204; `$context.Response.Close(); continue }
    `$mode = ''
    if (Test-Path '$modeFile') { `$mode = (Get-Content '$modeFile' -Raw).Trim() }
    if (`$request.Url.AbsolutePath -eq '/v1/models') {
        if (`$mode -eq 'list') {
            `$body = '{"data":[{"type":"model","id":"auto/claude-opus-4-8","display_name":"Claude Opus 4.8"}],"has_more":false}'
            `$bytes = [System.Text.Encoding]::UTF8.GetBytes(`$body)
            `$context.Response.StatusCode = 200
            `$context.Response.ContentType = 'application/json'
            `$context.Response.OutputStream.Write(`$bytes, 0, `$bytes.Length)
            `$context.Response.Close(); continue
        }
        # cc-switch behaviour: models endpoint not implemented
        `$context.Response.StatusCode = 404
        `$context.Response.Close(); continue
    }
    `$bytes = [System.Text.Encoding]::UTF8.GetBytes('{"type":"message","content":[{"type":"text","text":"pong"}]}')
    `$context.Response.StatusCode = 200
    `$context.Response.ContentType = 'application/json'
    `$context.Response.OutputStream.Write(`$bytes, 0, `$bytes.Length)
    `$context.Response.Close()
}
"@ | Set-Content $fakeUpstream -Encoding ASCII
$upstreamProcess = Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$fakeUpstream`"" -PassThru -WindowStyle Hidden
if (-not (Wait-Listening $upstreamPort)) { throw 'fake upstream did not start' }

$nginxProcess = $null
try {
    $script:port = Get-FreePort
    $config = @{
        ServiceName = 'claude-office-gateway-test'
        ListenPort = $script:port
        UpstreamScheme = 'http'
        UpstreamHost = '127.0.0.1'
        UpstreamPort = $upstreamPort
        Models = @(@{ id = 'claude-opus-4-7'; display_name = 'Claude Opus 4.7' }, @{ id = 'claude-sonnet-4-6'; display_name = 'Claude Sonnet 4.6' })
        CORSAllowOrigin = 'https://pivot.claude.ai'
        CertFile = 'conf/server.pem'
        KeyFile = 'conf/server-key.pem'
        AutoGenerateCert = $false
    }
    Save-GatewayConfig -InstallDir $install -Config $config | Out-Null
    Write-GatewayNginxConfig -InstallDir $install -Config $config | Out-Null
    Test-GatewayNginxConfig -InstallDir $install | Out-Null
    Write-Host "nginx on $($script:port), upstream on $upstreamPort"

    $prefix = $install.TrimEnd('\') + '\'
    $nginxProcess = Start-Process (Join-Path $install 'nginx.exe') -ArgumentList @('-p', $prefix, '-c', 'logs/nginx.conf') -PassThru -WorkingDirectory $install -WindowStyle Hidden
    Assert-True (Wait-Listening $script:port) 'gateway listens on the configured port'

    Write-Host 'Health + models'
    $health = Request '/healthz'
    Assert-Equal 200 $health.Status 'GET /healthz returns 200'
    # cc-switch style: upstream 404s /v1/models -> static list from config
    $models = Request '/v1/models'
    Assert-Equal 200 $models.Status 'GET /v1/models returns 200 when the upstream 404s'
    Assert-True ($models.Body -match 'claude-opus-4-7') 'static fallback lists the configured models'
    Assert-True ($models.Body -match 'claude-sonnet-4-6') 'static fallback lists every model'

    # magpie style: upstream serves its own list -> ids must be passed through
    Set-Content -Path $modeFile -Value 'list' -Encoding ASCII
    $upstreamModels = Request '/v1/models'
    Assert-Equal 200 $upstreamModels.Status 'GET /v1/models returns 200 from the upstream'
    Assert-True ($upstreamModels.Body -match 'auto/claude-opus-4-8') 'upstream model ids are passed through'
    Assert-Equal $false ($upstreamModels.Body -match 'claude-sonnet-4-6') 'static list is not merged in'
    Remove-Item $modeFile -Force

    Write-Host 'CORS for the Anthropic SDK'
    $preflight = Request '/v1/messages' -method 'OPTIONS' -headers @{ 'Access-Control-Request-Method' = 'POST'; 'Access-Control-Request-Headers' = 'content-type,x-api-key,anthropic-version,x-stainless-lang,x-stainless-runtime' }
    Assert-Equal 204 $preflight.Status 'preflight returns 204'
    Assert-True ($preflight.Raw -match 'x-stainless-lang') 'preflight echoes x-stainless headers'
    Assert-True ($preflight.Raw -match 'Access-Control-Allow-Origin: https://pivot\.claude\.ai') 'preflight allows the configured origin'
    Assert-True ($preflight.Raw -match 'Access-Control-Allow-Private-Network: true') 'private network access allowed'

    $evil = Request '/v1/messages' -method 'OPTIONS' -origin 'https://evil.example'
    Assert-Equal $false ($evil.Raw -match 'Allow-Origin: https://evil\.example') 'other origins are not granted CORS'

    Write-Host 'Proxying to the upstream'
    Remove-Item $bodyFile -Force -ErrorAction SilentlyContinue
    $message = Request '/v1/messages' -method 'POST' -headers @{ 'x-api-key' = 'ccs-test-token' }
    Assert-Equal 200 $message.Status 'POST /v1/messages proxied'
    Assert-True ($message.Body -match 'pong') 'upstream body returned'
    $hit = Get-Content $bodyFile -Raw | ConvertFrom-Json
    Assert-Equal '/v1/messages' $hit.path 'upstream received /v1/messages'
    Assert-Equal 'Bearer ccs-test-token' $hit.authorization 'x-api-key became Authorization: Bearer'
    Assert-Equal "127.0.0.1:$upstreamPort" $hit.host 'Host header rewritten to upstream'
    Assert-True ([string]::IsNullOrEmpty($hit.xff)) 'no X-Forwarded-For sent upstream (magpie answers 403 otherwise)'
    Assert-True ([string]::IsNullOrEmpty($hit.xfp)) 'no X-Forwarded-Proto sent upstream'
    Assert-True ([string]::IsNullOrEmpty($hit.origin)) 'no Origin sent upstream (magpie 403s any Origin)'
    Assert-True ([string]::IsNullOrEmpty($hit.referer)) 'no Referer sent upstream'

    Write-Host 'Changing the port through the config (the set-port path)'
    $oldPort = $script:port
    $newPort = Get-FreePort
    $config.ListenPort = $newPort
    Save-GatewayConfig -InstallDir $install -Config $config | Out-Null
    Write-GatewayNginxConfig -InstallDir $install -Config $config | Out-Null
    Test-GatewayNginxConfig -InstallDir $install | Out-Null
    & (Join-Path $install 'nginx.exe') -p "$install\" -c 'logs/nginx.conf' -s reload | Out-Null
    Start-Sleep -Milliseconds 1200
    $script:port = $newPort
    Assert-True (Wait-Listening $newPort) 'gateway listens on the new port after change'
    Assert-Equal 200 (Request '/v1/models').Status 'new port answers /v1/models'
    Assert-True (Test-PortFree -Port $oldPort) 'old port is no longer listening'

    Write-Host 'Port validation refuses to steal a busy port'
    $blocker = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $blocker.Start()
    $busy = ([System.Net.IPEndPoint]$blocker.LocalEndpoint).Port
    Assert-Throws { Assert-PortFree -Port $busy -SkipIfBusy $newPort } 'busy port rejected'
    Assert-True (-not (Test-PortFree -Port $newPort)) 'gateway port stays in use'
    $owner = Get-PortOwner -Port $busy
    Assert-Equal $PID $owner.Pid 'Get-PortOwner reports the blocking process'
    Write-Host "  (port $busy held by $($owner.Name) pid $($owner.Pid))"
    $blocker.Stop()
} finally {
    if ($nginxProcess) { & (Join-Path $install 'nginx.exe') -p "$install\" -c 'logs/nginx.conf' -s quit 2>$null | Out-Null }
    Stop-Process -Id $upstreamProcess.Id -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 500
    Remove-Item $install -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($script:failures -eq 0) { Write-Host "PASS: $script:passed assertions" -ForegroundColor Green; exit 0 }
Write-Host "FAIL: $script:failures failed, $script:passed passed" -ForegroundColor Red
exit 1
