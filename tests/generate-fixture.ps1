. (Join-Path $PSScriptRoot '..\scripts\powershell\ClaudeOfficeGateway.ps1')
$models = ConvertTo-ModelsResponse -Models @(@{ id = 'claude-opus-4-7'; display_name = 'Claude Opus 4.7' })
$modelsJson = $models.Replace("'", "\'")
$conf = ConvertTo-NginxConfig -ListenPort 15744 -UpstreamHost '127.0.0.1' -UpstreamPort 15742 -ModelsJson $modelsJson -CORSAllowOrigin 'https://pivot.claude.ai'
[System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'fixtures\nginx.conf.expected'), $conf, (New-Object System.Text.UTF8Encoding($false)))
Write-Host 'written'
