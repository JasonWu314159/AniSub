﻿#!/usr/bin/env pwsh
# One-click Windows Local Whisper Installer for AniSub for Windows
# Downloads official whisper.cpp Windows x64 binaries (GitHub) and ggml-large-v3-turbo-q5_0.bin (Hugging Face)
# into %LOCALAPPDATA%\AniSub\whisper with HTTPS, SHA-256 verification, PE/GGML header checks, and atomic cleanup.

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$destDir = Join-Path $env:LOCALAPPDATA 'AniSub\whisper'
$tempRoot = Join-Path $env:TEMP ("anisub-whisper-install-" + [Guid]::NewGuid().ToString('N'))

$whisperReleasesApi = 'https://api.github.com/repos/ggml-org/whisper.cpp/releases/latest'
$hfTreeApi = 'https://huggingface.co/api/models/ggerganov/whisper.cpp/tree/main'
$modelFileName = 'ggml-large-v3-turbo-q5_0.bin'
$modelUrl = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$modelFileName"

function Assert-Sha256Match {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string]$ExpectedHex,
        [Parameter(Mandatory = $true)][string]$Label
    )
    $actual = (Get-FileHash -Path $FilePath -Algorithm SHA256).Hash.ToLowerInvariant()
    $expected = $ExpectedHex.Trim().ToLowerInvariant()
    if ($actual -ne $expected) {
        throw "$Label 的 SHA-256 校驗失敗（預期 $expected，實際 $actual），已中止安裝並清除暫存檔。"
    }
    Write-Host "    [OK] $Label SHA-256 驗證通過 ($actual)" -ForegroundColor Green
}

try {
    New-Item -ItemType Directory -Force -Path $destDir | Out-Null
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null

    Write-Host "==> 安裝目錄：$destDir" -ForegroundColor Cyan

    # 1. Fetch & verify official whisper.cpp Windows x64 binary release
    $cliPath = Join-Path $destDir 'whisper-cli.exe'
    if (-not (Test-Path $cliPath)) {
        Write-Host "==> [1/2] 查詢官方 whisper.cpp Windows x64 發行檔（$whisperReleasesApi）..." -ForegroundColor Cyan
        $release = Invoke-RestMethod -Uri $whisperReleasesApi -Headers @{
            'User-Agent' = 'AniSub-Windows'
            'Accept'     = 'application/vnd.github+json'
        }

        $asset = $release.assets | Where-Object { $_.name -match 'whisper-bin-x64\.zip$' } | Select-Object -First 1
        if ($null -eq $asset) {
            $asset = $release.assets | Where-Object { $_.name -match 'win.*x64.*\.zip$' } | Select-Object -First 1
        }
        if ($null -eq $asset) {
            throw "找不到 whisper.cpp Windows x64 發行檔，請至 https://github.com/ggml-org/whisper.cpp/releases 手動下載。"
        }

        if (-not ($asset.browser_download_url -like 'https://github.com/ggml-org/whisper.cpp/releases/download/*')) {
            throw "發行檔下載網址不在核准的官方來源內：$($asset.browser_download_url)"
        }

        $zipPath = Join-Path $tempRoot 'whisper-bin-x64.zip.download'
        Write-Host "==> 正在下載 $($asset.name)..." -ForegroundColor Cyan
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zipPath -UseBasicParsing

        # Verify GitHub API digest (sha256:<hex>) when published
        if ($asset.PSObject.Properties['digest'] -and $asset.digest -match '^sha256:([0-9a-fA-F]{64})$') {
            Assert-Sha256Match -FilePath $zipPath -ExpectedHex $Matches[1] -Label $asset.name
        } else {
            Write-Host "    [INFO] GitHub API 未回傳此壓縮檔 digest，將進行壓縮完整性與執行檔標頭檢查。" -ForegroundColor Yellow
        }

        $extractDir = Join-Path $tempRoot 'extract'
        Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force

        $extractedCli = Get-ChildItem -Path $extractDir -Recurse -Filter 'whisper-cli.exe' | Select-Object -First 1
        if ($null -eq $extractedCli) {
            throw "解壓縮後找不到 whisper-cli.exe，請確認發行檔內容或稍後重試。"
        }

        # Verify PE header ("MZ") and ensure no tampered Authenticode signature
        $bytes = [System.IO.File]::ReadAllBytes($extractedCli.FullName)
        if ($bytes.Length -lt 1024 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) {
            throw "whisper-cli.exe 檔案標頭無效，已中止安裝。"
        }
        $sig = Get-AuthenticodeSignature -FilePath $extractedCli.FullName
        if ($sig.Status -eq 'HashMismatch' -or $sig.Status -eq 'NotTrusted') {
            throw "whisper-cli.exe 數位簽章驗證失敗（狀態：$($sig.Status)），已中止安裝。"
        }

        # Copy whisper-cli.exe and required runtime DLLs atomically into $destDir
        Get-ChildItem -Path $extractDir -Recurse -Include '*.exe', '*.dll' | ForEach-Object {
            Copy-Item $_.FullName -Destination (Join-Path $destDir $_.Name) -Force
        }
    } else {
        Write-Host "==> [1/2] 已偵測到現有 whisper-cli.exe，略過重新下載。" -ForegroundColor Green
    }

    # 2. Fetch & verify official ggml-large-v3-turbo-q5_0.bin (~574 MB) via Hugging Face LFS SHA-256 metadata
    $modelPath = Join-Path $destDir $modelFileName
    if (-not (Test-Path $modelPath)) {
        Write-Host "==> [2/2] 查詢 Hugging Face 官方 LFS SHA-256 校驗資訊..." -ForegroundColor Cyan
        $tree = Invoke-RestMethod -Uri $hfTreeApi -Headers @{ 'User-Agent' = 'AniSub-Windows' }
        $modelMeta = $tree | Where-Object { $_.path -eq $modelFileName } | Select-Object -First 1
        $expectedModelSha = $null
        if ($null -ne $modelMeta -and $null -ne $modelMeta.lfs -and $modelMeta.lfs.oid -match '^[0-9a-fA-F]{64}$') {
            $expectedModelSha = $modelMeta.lfs.oid
        }
        if ([string]::IsNullOrWhiteSpace($expectedModelSha)) {
            throw "無法從 Hugging Face 取得 $modelFileName 的官方 SHA-256 校驗值，為確保完整性已中止下載。"
        }

        $tmpModelPath = Join-Path $tempRoot "$modelFileName.download"
        Write-Host "==> 正在下載日文高精度模型 $modelFileName（約 574 MB）..." -ForegroundColor Cyan
        Invoke-WebRequest -Uri $modelUrl -OutFile $tmpModelPath -UseBasicParsing

        Assert-Sha256Match -FilePath $tmpModelPath -ExpectedHex $expectedModelSha -Label $modelFileName

        # Verify GGML magic bytes ("lmgg" / 0x67676d6c little-endian)
        $fs = [System.IO.File]::OpenRead($tmpModelPath)
        try {
            $magic = New-Object byte[] 4
            [void]$fs.Read($magic, 0, 4)
            $magicText = [System.Text.Encoding]::ASCII.GetString($magic)
            if ($magicText -ne 'lmgg') {
                throw "下載的模型檔頭格式異常（非 GGML 模型），已中止安裝。"
            }
        } finally {
            $fs.Dispose()
        }

        Move-Item -Path $tmpModelPath -Destination $modelPath -Force
    } else {
        Write-Host "==> [2/2] 已偵測到現有 $modelFileName，略過重新下載。" -ForegroundColor Green
    }

    Write-Host "==> 完成！已安全驗證並安裝至：$destDir" -ForegroundColor Green
    Write-Host "    執行檔：$cliPath"
    Write-Host "    模型檔：$modelPath"
} catch {
    Write-Error "本機 Whisper 安裝失敗：$($_.Exception.Message)"
    exit 1
} finally {
    if (Test-Path $tempRoot) {
        Remove-Item -Recurse -Force $tempRoot -ErrorAction SilentlyContinue
    }
}
