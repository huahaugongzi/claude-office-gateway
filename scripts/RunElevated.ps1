#Requires -Version 5.1
<#
    Re-runs setup with administrator rights (service registration needs them).
        powershell -ExecutionPolicy Bypass -File scripts\RunElevated.ps1
#>
param([string]$Arguments = '')

$setup = Join-Path $PSScriptRoot 'setup-windows.ps1'
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    & $setup @Arguments
    exit $LASTEXITCODE
}

$argList = "-NoProfile -ExecutionPolicy Bypass -File `"$setup`""
if ($Arguments) { $argList += " $Arguments" }
Start-Process -FilePath powershell.exe -ArgumentList $argList -Verb RunAs
