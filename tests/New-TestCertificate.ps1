#Requires -Version 5.1
<#
    Creates the throw-away certificate used by the tests (fixtures\user-cert.pem +
    fixtures\user-key.pem). Generated at test time on purpose: a private key must
    never be committed, and GitHub's push protection would block it.
#>
. (Join-Path $PSScriptRoot '..\scripts\powershell\ClaudeOfficeGateway.ps1')

function New-TestCertificates {
    param([string]$Fixtures = (Join-Path $PSScriptRoot 'fixtures'))

    $certPath = Join-Path $Fixtures 'user-cert.pem'
    $keyPath = Join-Path $Fixtures 'user-key.pem'
    if ((Test-Path $certPath) -and (Test-Path $keyPath)) { return @{ CertPath = $certPath; KeyPath = $keyPath } }

    New-Item -ItemType Directory -Path $Fixtures -Force | Out-Null
    $openssl = Find-OpensslExe
    if (-not $openssl) { throw 'openssl is required to generate the test certificate (install Git for Windows).' }

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'   # openssl reports progress on stderr
    try {
        & $openssl req -x509 -newkey rsa:2048 -nodes -days 3650 `
            -keyout $keyPath -out $certPath `
            -subj '/CN=127.0.0.1' `
            -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' 2>$null | Out-Null
    } finally {
        $ErrorActionPreference = $previous
    }
    if (-not (Test-Path $certPath)) { throw 'openssl failed to create the test certificate.' }
    return @{ CertPath = $certPath; KeyPath = $keyPath }
}
