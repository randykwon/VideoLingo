# STTLMMServer를 이 폴더에 설치합니다. 같은 폴더에 server.tar.gz가 있으면 그것을 쓰고, 없으면 GitHub에서 받습니다.
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
function Test-Step($what) { if ($LASTEXITCODE -ne 0) { throw "$what 실패 (코드 $LASTEXITCODE)" } }

if (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) {
    throw 'ffmpeg가 필요합니다. "winget install Gyan.FFmpeg"로 설치하고 PowerShell을 새로 연 뒤 다시 실행하세요.'
}
$python = $null
if (Get-Command py -ErrorAction SilentlyContinue) {
    foreach ($v in '3.12', '3.13', '3.11', '3.10') {
        $found = $null
        try { $found = & py "-$v" -c 'import sys; print(sys.executable)' 2>$null } catch { }
        if ($LASTEXITCODE -eq 0 -and $found) { $python = $found; break }
    }
}
if (-not $python -and (Get-Command python -ErrorAction SilentlyContinue)) {
    try { & python -c 'import sys; sys.exit(not (3,10) <= sys.version_info[:2] <= (3,13))' 2>$null } catch { }
    if ($LASTEXITCODE -eq 0) { $python = 'python' }
}
if (-not $python) {
    throw 'Python 3.10~3.13이 필요합니다. "winget install Python.Python.3.12"로 설치하고 PowerShell을 새로 연 뒤 다시 실행하세요.'
}

if (Test-Path -LiteralPath '.\server.tar.gz') {
    if (Test-Path -LiteralPath '.\STTLMMServer\.git') {
        Rename-Item -LiteralPath '.\STTLMMServer' ('STTLMMServer.git-' + (Get-Date -Format yyyyMMddHHmmss))
    } elseif (Test-Path -LiteralPath '.\STTLMMServer') {
        Remove-Item -LiteralPath '.\STTLMMServer' -Recurse -Force
    }
    New-Item -ItemType Directory -Path '.\STTLMMServer' | Out-Null
    & tar.exe -xzf server.tar.gz -C STTLMMServer
    Test-Step '압축 풀기'
} elseif (Test-Path -LiteralPath '.\STTLMMServer\.git') {
    git -C STTLMMServer pull --ff-only
    Test-Step '서버 받기'
} else {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'Git이 필요합니다.' }
    git clone https://github.com/randykwon/STTLMMServer.git STTLMMServer
    Test-Step '서버 받기'
}

Write-Host '==> 필요한 구성 요소 설치 (처음에는 몇 분 걸립니다)'
if (-not (Test-Path -LiteralPath '.\.venv\Scripts\python.exe')) {
    & $python -m venv .venv
    Test-Step 'Python 환경 만들기'
}
& .\.venv\Scripts\python.exe -m pip install --quiet --upgrade pip
Test-Step 'pip 업데이트'
& .\.venv\Scripts\python.exe -m pip install --quiet -e '.\STTLMMServer[cpu,llamacpp,audio]'
if ($LASTEXITCODE -ne 0) {
    throw '구성 요소 설치에 실패했습니다. C++ 빌드 도구가 없으면 "winget install Microsoft.VisualStudio.2022.BuildTools"로 설치하고, "C++를 사용한 데스크톱 개발"을 고른 뒤 다시 실행하세요.'
}
Write-Host '==> 모델 준비 (몇 GB를 내려받습니다)'
& .\.venv\Scripts\python.exe prepare_models.py
Test-Step '모델 준비'
Write-Host '설치 완료. .\start.ps1 로 실행하세요.'
