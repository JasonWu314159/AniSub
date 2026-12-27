# One-click Windows Local Whisper Installer for AniSub-Windows
# Installs official whisper.cpp Windows x64 binary + ggml-large-v3-turbo-q5_0.bin into %LOCALAPPDATA%\AniSub\whisper
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$destDir = Join-Path $env:LOCALAPPDATA 'AniSub\whisper'
New-Item -ItemType Directory -Force -Path $destDir | Out-Null

Write-Host "==> 安裝目錄：$destDir" -ForegroundColor Cyan

# 1. Fetch latest whisper.cpp Windows x64 release from GitHub
$cliPath = Join-Path $destDir 'whisper-cli.exe'
if (-not (Test-Path $cliPath)) {
    Write-Host "==> 正在查詢最新 whisper.cpp Windows x64 執行檔..." -ForegroundColor Cyan
    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/ggml-org/whisper.cpp/releases/latest' -Headers @{ 'User-Agent' = 'AniSub-Windows' }
    $asset = $release.assets | Where-Object { $_.name -match 'whisper-bin-x64\.zip$' } | Select-Object -First 1
    if ($null -eq $asset) {
        $asset = $release.assets | Where-Object { $_.name -match 'win.*x64.*\.zip$' } | Select-Object -First 1
    }
    if ($null -eq $asset) {
        throw "找不到 whisper.cpp Windows x64 發行檔，請至 https://github.com/ggml-org/whisper.cpp/releases 手動下載。"
    }

    $zipPath = Join-Path $env:TEMP 'anisub-whisper-bin.zip'
    Write-Host "==> 下載 $($asset.name)..." -ForegroundColor Cyan
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zipPath

    $extractDir = Join-Path $env:TEMP 'anisub-whisper-extract'
    if (Test-Path $extractDir) { Remove-Item -Recurse -Force $extractDir }
    Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force

    # Copy whisper-cli.exe and required DLLs cleanly into $destDir
    Get-ChildItem -Path $extractDir -Recurse -Include '*.exe','*.dll' | ForEach-Object {
        Copy-Item $_.FullName -Destination (Join-Path $destDir $_.Name) -Force
    }
    Remove-Item -Force $zipPath -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $extractDir -ErrorAction SilentlyContinue
}

# 2. Download high-accuracy Japanese ggml-large-v3-turbo-q5_0.bin (~574 MB)
$modelPath = Join-Path $destDir 'ggml-large-v3-turbo-q5_0.bin'
if (-not (Test-Path $modelPath)) {
    Write-Host "==> 正在下載日文高精度模型 ggml-large-v3-turbo-q5_0.bin（約 574 MB）..." -ForegroundColor Cyan
    $modelUrl = 'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin'
    Invoke-WebRequest -Uri $modelUrl -OutFile $modelPath
}

Write-Host "==> 完成！已安裝至：$destDir" -ForegroundColor Green
Write-Host "    執行檔：$cliPath"
Write-Host "    模型檔：$modelPath"
