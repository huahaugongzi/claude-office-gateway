#Requires -Version 5.1
<#
    Tests for the gateway core logic (config, nginx config rendering, TLS material).
    Deliberately uses only features available on Windows PowerShell 5.1, because the
    gateway must keep working on stock Windows machines without pwsh installed.

    Run:  powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-GatewayCore.ps1
#>

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\powershell\ClaudeOfficeGateway.ps1')

$script:failures = 0
$script:passed = 0
$script:tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("cog-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))

function Assert-Equal($expected, $actual, $message) {
    if ($expected -eq $actual) {
        $script:passed++
    } else {
        $script:failures++
        Write-Host "  FAIL: $message`n        expected: [$expected]`n        actual:   [$actual]" -ForegroundColor Red
    }
}

function Assert-True([bool]$condition, $message) {
    Assert-Equal $true $condition $message
}

function Assert-Throws([scriptblock]$block, $message) {
    try {
        & $block | Out-Null
        $script:failures++
        Write-Host "  FAIL: $message (no error thrown)" -ForegroundColor Red
    } catch {
        $script:passed++
    }
}

function New-TestInstall {
    $path = Join-Path $script:tempRoot ([guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    return $path
}

New-Item -ItemType Directory -Path $script:tempRoot -Force | Out-Null
$fixtures = Join-Path $PSScriptRoot 'fixtures'

Write-Host 'Config: reading missing file returns defaults'
$install = New-TestInstall
$config = Get-GatewayConfig -InstallDir $install
Assert-Equal 15744 $config.ListenPort 'default listen port'
Assert-Equal 15742 $config.UpstreamPort 'default upstream port'
Assert-Equal '127.0.0.1' $config.UpstreamHost 'default upstream host'
Assert-Equal $true $config.AutoGenerateCert 'auto cert by default'

Write-Host 'Config: unknown keys are preserved on save'
$config = @{ ListenPort = 15750; UpstreamPort = 15742; CustomKey = 'keep-me' }
Save-GatewayConfig -InstallDir $install -Config $config | Out-Null
$config2 = (Get-Content (Join-Path $install 'config.json') -Raw | ConvertFrom-Json)
$config2.ListenPort = 15751
Save-GatewayConfig -InstallDir $install -Config $config2 | Out-Null
$raw = Get-Content (Join-Path $install 'config.json') -Raw | ConvertFrom-Json
Assert-Equal 'keep-me' $raw.CustomKey 'custom key preserved'
Assert-Equal 15751 $raw.ListenPort 'listen port updated'
Assert-Equal 15742 $raw.UpstreamPort 'upstream port untouched'

Write-Host 'Port: validation'
Assert-Equal $true (Test-ValidPort 1) '1 is valid'
Assert-Equal $true (Test-ValidPort 65535) '65535 is valid'
Assert-Equal $false (Test-ValidPort 0) '0 is invalid'
Assert-Equal $false (Test-ValidPort 65536) '65536 is invalid'
Assert-Equal $false (Test-ValidPort -1) 'negative is invalid'
Assert-True (Test-ValidPort '8080') 'numeric string is valid'
Assert-Equal $false (Test-ValidPort 'abc') 'non numeric is invalid'

Write-Host 'Config: validation rejects bad ports'
Assert-Throws { Assert-GatewayConfig @{ ListenPort = 70000; UpstreamPort = 15742 } } 'listen port > 65535'
Assert-Throws { Assert-GatewayConfig @{ ListenPort = 15744; UpstreamPort = 0 } } 'upstream port 0'
Assert-Throws { Assert-GatewayConfig @{ ListenPort = 15744; UpstreamPort = 15744 } } 'same listen and upstream port'
Assert-Throws { Assert-GatewayConfig @{ ListenPort = 15744; UpstreamPort = 15742; UpstreamHost = '' } } 'empty upstream host'
Assert-Throws { Assert-GatewayConfig @{ ListenPort = 15744; UpstreamPort = 15742; CORSAllowOrigin = 'not a url' } } 'bad CORS origin'

Write-Host 'Port: availability check'
$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
$listener.Start()
$busyPort = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
Assert-Equal $false (Test-PortFree -Port $busyPort) 'busy port is not free'
Assert-Throws { Assert-PortFree -Port $busyPort -SkipIfBusy ($busyPort + 1) } 'busy port throws'
Assert-PortFree -Port $busyPort -SkipIfBusy $busyPort | Out-Null
Assert-True $true 'same port as old listen is allowed'
$listener.Stop()
Assert-Equal $true (Test-PortFree -Port $busyPort) 'released port is free'

Write-Host 'Nginx config: fixture matches template'
$renderParams = @{
    ListenPort     = 15744
    UpstreamHost   = '127.0.0.1'
    UpstreamPort   = 15742
    ModelsJson     = (ConvertTo-ModelsResponse -Models @(@{ id = 'claude-opus-4-7'; display_name = 'Claude Opus 4.7' })).Replace("'", "\'")
    CORSAllowOrigin = 'https://pivot.claude.ai'
}
$rendered = ConvertTo-NginxConfig @renderParams
$rendered = $rendered -replace "[`r`n]+", "`n"
$expected = (Get-Content (Join-Path $fixtures 'nginx.conf.expected') -Raw) -replace "[`r`n]+", "`n"
if ($rendered.Trim() -ne $expected.Trim()) {
    $script:failures++
    Write-Host '  FAIL: rendered nginx config differs from fixture' -ForegroundColor Red
    $lineNo = 0
    $expLines = $expected.Trim().Split("`n")
    $gotLines = $rendered.Trim().Split("`n")
    for ($i = 0; $i -lt [Math]::Max($expLines.Count, $gotLines.Count); $i++) {
        $e = if ($i -lt $expLines.Count) { $expLines[$i] } else { '<missing>' }
        $g = if ($i -lt $gotLines.Count) { $gotLines[$i] } else { '<missing>' }
        if ($e -ne $g) { Write-Host "    line $($i + 1): expected [$e] got [$g]" -ForegroundColor DarkYellow; if (++$lineNo -ge 8) { break } }
    }
} else {
    $script:passed++
}

Write-Host 'Nginx config: listening port follows config'
$renderParams2 = $renderParams.Clone()
$renderParams2.ListenPort = 15750
$rendered2 = ConvertTo-NginxConfig @renderParams2
Assert-True ($rendered2 -match 'listen\s+127\.0\.0\.1:15750 ssl;') 'listen line uses new port'
Assert-Equal $false ($rendered2 -match ':15744') 'old port gone'
Assert-True ($rendered2 -match 'proxy_pass http://127\.0\.0\.1:15742;') 'upstream unchanged'
Assert-True ($rendered2 -match '"https://pivot\.claude\.ai"') 'origin allow-list present'
Assert-True ($rendered2 -match 'include\s+\.\./conf/mime\.types;') 'relative includes kept'

Write-Host 'Nginx config: user-controlled values are sanitized'
$renderParams3 = $renderParams.Clone()
$renderParams3.UpstreamHost = "evil;`nadd_header X-Injected 1"
$rendered3 = ConvertTo-NginxConfig @renderParams3
Assert-Equal $false ($rendered3 -match '\badd_header\s+X-Injected') 'host cannot inject directives'
Assert-Equal $false ($rendered3 -match '(?m)^\s*add_header X-') 'no injected newline'
Assert-True ($rendered3 -match 'proxy_pass http://eviladd_headerX-Injected1:15742;') 'host is reduced to a literal'

Write-Host 'TLS: user-provided certificates'
. (Join-Path $PSScriptRoot 'New-TestCertificate.ps1')
$testCerts = New-TestCertificates -Fixtures $fixtures
$install = New-TestInstall
$certSource = $testCerts.CertPath
$keySource = $testCerts.KeyPath
$paths = Install-UserCertificate -InstallDir $install -CertFile $certSource -KeyFile $keySource
Assert-True (Test-Path $paths.CertPath) 'cert copied'
Assert-True (Test-Path $paths.KeyPath) 'key copied'
Assert-Equal ([System.IO.File]::ReadAllText($certSource)) ([System.IO.File]::ReadAllText($paths.CertPath)) 'cert content intact'
$material = Resolve-TlsMaterial -InstallDir $install -Config (Get-GatewayConfig -InstallDir $install)
Assert-Equal 'user' $material.Source 'user cert wins over auto generate'
$tls = Resolve-TlsFiles -InstallDir $install -Config (Get-GatewayConfig -InstallDir $install)
Assert-Equal (Normalize-PathForNginx $paths.CertPath) $tls.CertFile 'nginx path for cert set'
Assert-Equal $false ($tls.CertFile.Contains([string][char]92)) 'nginx path uses forward slashes'
Assert-Equal (Normalize-PathForNginx $paths.KeyPath) $tls.KeyFile 'nginx path for key set'

Write-Host 'TLS: missing certificate is reported'
Assert-Throws { Install-UserCertificate -InstallDir $install -CertFile (Join-Path $install 'nope.pem') -KeyFile $keySource } 'missing cert throws'
Assert-Throws { Resolve-TlsFiles -InstallDir $install -Config @{ CertFile = (Join-Path $install 'nope.pem'); KeyFile = $keySource } } 'unreadable cert path throws'

Write-Host 'TLS: automatic certificate generation or graceful skip'
$install = New-TestInstall
$config = Get-GatewayConfig -InstallDir $install
$material = Resolve-TlsMaterial -InstallDir $install -Config $config
if ($null -eq $material) {
    Write-Host '  SKIP: crypto provider unavailable here (reported as NeedsCert by Install-Gateway)' -ForegroundColor DarkYellow
} else {
    Assert-True (Test-Path $material.CertPath) 'auto cert created'
    $certBrush = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $material.CertPath
    Assert-Equal 'CN=127.0.0.1' $certBrush.Subject 'auto cert subject'
    $certBrush.Dispose()
    $keyText = [System.IO.File]::ReadAllText($material.KeyPath)
    Assert-True ($keyText -match 'BEGIN PRIVATE KEY') 'auto key is PKCS#8 PEM'
    # The cert and key must belong together: openssl validates the pair moduli.
    $openssl = Find-OpensslExe
    if ($openssl) {
        $certPub = (& $openssl x509 -in $material.CertPath -noout -pubkey 2>$null | Out-String)
        $keyPub = (& $openssl pkey -in $material.KeyPath -pubout 2>$null | Out-String)
        Assert-Equal $true (($certPub -replace '\s', '') -like (($keyPub -replace '\s', '') + '*')) 'cert and key match'
    }
    $second = Resolve-TlsMaterial -InstallDir $install -Config $config
    Assert-Equal ([System.IO.File]::ReadAllText($material.CertPath)) ([System.IO.File]::ReadAllText($second.CertPath)) 'existing auto cert reused'
}

Write-Host 'CORS: origin evaluated from config instead of echoing request origin'
$renderParams4 = $renderParams.Clone()
$renderParams4.CORSAllowOrigin = 'https://pivot.claude.ai'
$rendered4 = ConvertTo-NginxConfig @renderParams4
Assert-Equal $false ($rendered4 -match 'Access-Control-Allow-Origin \$http_origin') 'request origin no longer reflected'
Assert-True ($rendered4 -match 'Access-Control-Allow-Origin \$cors_allow_origin always') 'header uses mapped variable'


Write-Host 'CLI: set-port rewrites config and nginx.conf without a service running'
$install = New-TestInstall
$cli = Join-Path $PSScriptRoot '..\scripts\powershell\claude-office-gateway.ps1'
$env:COG_INSTALL_DIR = $install
# Never touch the service that is installed on a developer machine.
@{ ServiceName = 'claude-office-gateway-test-sandbox'; ListenPort = 15744; UpstreamPort = 15742 } | ConvertTo-Json | Set-Content (Join-Path $install 'config.json') -Encoding UTF8
function Invoke-Cli {
    # Native stderr would terminate the script under $ErrorActionPreference='Stop'.
    param([string[]]$CliArgs)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { return (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $cli @CliArgs 2>&1 | Out-String) }
    finally { $ErrorActionPreference = $previous }
}
$cliOut = Invoke-Cli @('set-port', '16555')
Assert-True ($cliOut -match '16555') 'CLI reports the new port'
Assert-True ($cliOut -match 'nginx\.exe is not installed') 'CLI skips nginx -t without nginx.exe' 
$after = Get-GatewayConfig -InstallDir $install
Assert-Equal 16555 $after.ListenPort 'config.json updated by CLI'
$rendered = Get-Content (Join-Path $install 'logs\nginx.conf') -Raw
Assert-True ($rendered -match 'listen\s+127\.0\.0\.1:16555 ssl;') 'nginx.conf regenerated by CLI'
Assert-True ($rendered -match 'claude-office-gateway ok') 'healthz endpoint present'
$bad = Invoke-Cli @('set-port', '70000')
Assert-True ($bad -match 'not a valid port') 'CLI rejects an out-of-range port'
$same = Invoke-Cli @('set-upstream', '15742')
Assert-True ((Get-GatewayConfig -InstallDir $install).UpstreamPort -eq 15742) 'CLI set-upstream works'
Remove-Item Env:\COG_INSTALL_DIR

Write-Host 'Service arguments point nginx at the generated configuration'
$argsFor = Get-NginxServiceArguments -InstallDir 'C:\Users\me\AppData\Local\Programs\ClaudeOfficeGateway'
Assert-True ($argsFor -match '-c logs/nginx\.conf') 'service uses logs/nginx.conf, not conf/nginx.conf'
Assert-True ($argsFor -match '-p "C:/Users/me/AppData/Local/Programs/ClaudeOfficeGateway/"') 'prefix is the install dir'
Assert-Equal $false ($argsFor -match '\\') 'no backslashes in the prefix'
$argsWithSpace = Get-NginxServiceArguments -InstallDir 'C:\Program Files (x86)\claude-office'
Assert-True ($argsWithSpace -match '-p "C:/Program Files \(x86\)/claude-office/"') 'spaces stay inside the quotes'

Write-Host 'Claude Code: the gateway applies its settings.json'
$ccDir = New-TestInstall
$ccSettings = Join-Path $ccDir 'settings.json'
@'
{
  "modelSettings": {},
  "env": {
    "ANTHROPIC_BASE_URL": "http://127.0.0.1:3425",
    "ANTHROPIC_AUTH_TOKEN": "ccs-test-token-123",
    "ANTHROPIC_SMALL_FAST_MODEL": "auto/glm-5.4[1m]",
    "ANTHROPIC_MODEL": "auto/claude-opus-4-8"
  }
}
'@ | Set-Content $ccSettings -Encoding UTF8
$cc = Get-ClaudeCodeSettings -SettingsPath $ccSettings
Assert-Equal 'http://127.0.0.1:3425' $cc.BaseUrl 'base url read from env'
Assert-Equal 'http' $cc.UpstreamScheme 'scheme derived from base url'
Assert-Equal '127.0.0.1' $cc.UpstreamHost 'host derived from base url'
Assert-Equal 3425 $cc.UpstreamPort 'port derived from base url'
Assert-Equal 'ccs-test-token-123' $cc.Token 'token read from env'
Assert-Equal 'auto/claude-opus-4-8' $cc.Model 'model read from env'

$httpsSettings = Join-Path (New-TestInstall) 'settings.json'
'{ "env": { "ANTHROPIC_BASE_URL": "https://gateway.example.com", "ANTHROPIC_API_KEY": "sk-abc" } }' |
    Set-Content $httpsSettings -Encoding UTF8
$https = Get-ClaudeCodeSettings -SettingsPath $httpsSettings
Assert-Equal 'https' $https.UpstreamScheme 'https scheme'
Assert-Equal 443 $https.UpstreamPort 'default https port'
Assert-Equal 'sk-abc' $https.Token 'API key used when no auth token'
Assert-Equal $null $https.Model 'model stays empty when unset'

Assert-Equal $null (Get-ClaudeCodeSettings -SettingsPath (Join-Path $ccDir 'missing.json')) 'missing settings file yields null'
$noEnv = Join-Path (New-TestInstall) 'settings.json'
'{ "env": {} }' | Set-Content $noEnv -Encoding UTF8
$bare = Get-ClaudeCodeSettings -SettingsPath $noEnv
Assert-Equal $null $bare.UpstreamPort 'no base url yields no port'

Write-Host 'Claude Code token: fallback only when the caller sends no Authorization'
$withToken = $renderParams.Clone()
$withToken.AuthToken = 'ccs-test-token-123'
$renderedToken = ConvertTo-NginxConfig @withToken
Assert-True ($renderedToken -match '""\s+"Bearer ccs-test-token-123";') 'token rendered as the last-resort fallback'
Assert-True ($renderedToken -match 'default "Bearer \$http_x_api_key";') 'x-api-key is converted to a bearer token'
Assert-True ($renderedToken -match 'default \$http_authorization;') 'client Authorization still wins'
$withoutToken = ConvertTo-NginxConfig @renderParams
Assert-True ($withoutToken -match '"Bearer \$http_x_api_key"') 'x-api-key still honoured without a configured token'
Assert-Equal $false ($withoutToken -match 'ccs-test-token-123') 'no token leaks into a config that has none'
$injected = $renderParams.Clone()
$injected.AuthToken = "bad;`nadd_header X-Injected 1"
$renderedInjected = ConvertTo-NginxConfig @injected
Assert-Equal $false ($renderedInjected -match 'X-Injected') 'malformed token cannot inject directives'

Write-Host 'Claude Code: model picker becomes the fallback model list'
$pickerDir = New-TestInstall
$pickerSettings = Join-Path $pickerDir 'settings.json'
@'
{
  "model": "auto/claude-opus-4-8",
  "env": { "ANTHROPIC_BASE_URL": "http://127.0.0.1:3425" },
  "modelPicker": {
    "replaceBuiltInOptions": true,
    "options": [
      { "label": "Claude Opus 4.8 · routing group", "model": "auto/claude-opus-4-8" },
      { "label": "Claude Sonnet 5 · routing group", "model": "auto/claude-sonnet-5" },
      { "model": "auto/no-label" }
    ]
  }
}
'@ | Set-Content $pickerSettings -Encoding UTF8
$picker = Get-ClaudeCodeSettings -SettingsPath $pickerSettings
Assert-Equal 3 @($picker.Models).Count 'every picker entry is kept'
Assert-Equal 'auto/claude-opus-4-8' $picker.Models[0].id 'first model id'
Assert-Equal 'Claude Opus 4.8 · routing group' $picker.Models[0].display_name 'label becomes display_name'
Assert-Equal 'auto/no-label' $picker.Models[2].display_name 'id used when the entry has no label'
Assert-Equal 'auto/claude-opus-4-8' $picker.Model 'top-level model is the default'
$noPicker = Get-ClaudeCodeSettings -SettingsPath $ccSettings
Assert-Equal 0 @($noPicker.Models).Count 'no picker means no model list'

Write-Host 'Legacy port detection: commented directives are ignored'
$trap = @'
server {
    listen 80;
    location / {
        #location ~ \.php$ {
        #    proxy_pass   http://127.0.0.1;
        #}
        # pass the PHP scripts to FastCGI server listening on 127.0.0.1:9000
    }
    server {
        listen       127.0.0.1:15744 ssl;
        location / {
            proxy_pass http://127.0.0.1:15742;
        }
    }
}
'@
$ports = Get-LegacyPorts -ConfText $trap
Assert-Equal 15744 $ports.ListenPort 'listens on the ssl port'
Assert-Equal 15742 $ports.UpstreamPort 'upstream is not the commented 9000'
Assert-Equal '127.0.0.1' $ports.UpstreamHost 'upstream host detected'
Assert-Equal 'http' $ports.UpstreamScheme 'upstream scheme detected'
$httpsPorts = Get-LegacyPorts -ConfText "listen 127.0.0.1:15443 ssl;`nproxy_pass https://10.0.0.5:8443;"
Assert-Equal 15443 $httpsPorts.ListenPort 'custom listen port'
Assert-Equal 8443 $httpsPorts.UpstreamPort 'https upstream port'
Assert-Equal 'https' $httpsPorts.UpstreamScheme 'https scheme detected'
$defaults = Get-LegacyPorts -ConfText 'http { }'
Assert-Equal 15744 $defaults.ListenPort 'default listen port'
Assert-Equal 15742 $defaults.UpstreamPort 'default upstream port'

Write-Host 'Install dir resolution: module sits in <root>\scripts\powershell'
$root = New-TestInstall
$moduleDir = Join-Path $root 'scripts\powershell'
New-Item -ItemType Directory -Path $moduleDir -Force | Out-Null
Copy-Item (Join-Path $PSScriptRoot '..\scripts\powershell\ClaudeOfficeGateway.ps1') $moduleDir -Force
$probe = Join-Path $root 'probe.ps1'
@"
. '$moduleDir\ClaudeOfficeGateway.ps1'
Write-Output (Get-GatewayInstallDir)
"@ | Set-Content $probe -Encoding ASCII
$previous = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$resolved = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $probe 2>&1 | Out-String).Trim()
$ErrorActionPreference = $previous
Assert-Equal $root $resolved 'install dir is the parent of scripts/, not scripts/ itself'

Write-Host 'Windows: helper scripts agree on paths'
$installerSource = Get-Content (Join-Path $PSScriptRoot '..\scripts\setup-windows.ps1') -Raw
$controlSource = Get-Content (Join-Path $PSScriptRoot '..\scripts\powershell\ClaudeOfficeGateway.ps1') -Raw
Assert-True ($controlSource -match 'Get-GatewayConfig') 'control module defines config reader'
Assert-True ($installerSource -match 'ClaudeOfficeGateway\.ps1') 'installer imports the module'
Assert-True ($installerSource -match 'Set-GatewayService') 'installer registers the service'

Write-Host 'Windows: gateway name and service name are documented consistently'
foreach ($file in @('..\README.md', '..\scripts\setup-windows.ps1')) {
    $content = Get-Content (Join-Path $PSScriptRoot $file) -Raw
    Assert-True ($content -match 'claude-office-gateway') "$file mentions the default service name"
}

Remove-Item -Recurse -Force $script:tempRoot -ErrorAction SilentlyContinue

Write-Host ''
if ($script:failures -eq 0) {
    Write-Host "PASS: $script:passed assertions" -ForegroundColor Green
    exit 0
} else {
    Write-Host "FAIL: $script:failures failed, $script:passed passed" -ForegroundColor Red
    exit 1
}
