# 서버를 이 창에서 실행합니다. 끄려면 Ctrl+C를 누르세요.
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
if (-not (Test-Path -LiteralPath .env)) {
    $key = [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N')
    (Get-Content -LiteralPath .env.example) -replace 'replace-with-a-long-random-token', $key | Set-Content -LiteralPath .env -Encoding ASCII
}
Get-Content -LiteralPath .env | ForEach-Object {
    $line = $_.Trim()
    if ($line -and -not $line.StartsWith('#')) {
        $name, $value = $line -split '=', 2
        [Environment]::SetEnvironmentVariable($name, $value, 'Process')
    }
}
if (-not $env:STTLMM_API_KEY) { throw 'STTLMM_API_KEY가 필요합니다.' }
$env:STTLMM_SERVER__API_KEYS = '["' + $env:STTLMM_API_KEY + '"]'
$env:STTLMM_SERVER__REQUIRE_AUTH = 'true'
$env:PYTHONUTF8 = '1'
$port = if ($env:STTLMM_PORT) { $env:STTLMM_PORT } else { '8848' }
$level = if ($env:STTLMM_PROFILE) { $env:STTLMM_PROFILE } else { 'balanced' }
Write-Host "VAutoLang에 등록할 주소: http://이-컴퓨터의-IP:$port"
Write-Host "API 키: $env:STTLMM_API_KEY"
& .\.venv\Scripts\python.exe -m sttlmm serve --host 0.0.0.0 --port $port --profile $level
