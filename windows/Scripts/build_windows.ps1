﻿#!/usr/bin/env pwsh
# Build the single official Windows x64 Setup installer (AniSub-Setup-x64.exe) and its SHA-256 checksum.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

Write-Host "==> [1/4] 檢查 Node.js 環境..." -ForegroundColor Cyan
if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
    throw "尚未安裝 Node.js，請先至 https://nodejs.org 安裝 Node.js 20+ LTS。"
}

Write-Host "==> [2/4] 安裝相依套件、執行單元測試並編譯 TypeScript..." -ForegroundColor Cyan
npm install
npm test
npm run build

Write-Host "==> [3/4] 打包單一正式 Windows x64 安裝包（AniSub-Setup-x64.exe）..." -ForegroundColor Cyan
npm run dist:win

$setupPath = Join-Path $root 'release\AniSub-Setup-x64.exe'
if (-not (Test-Path $setupPath)) {
    throw "找不到預期產物：$setupPath"
}

Write-Host "==> [4/4] 產生 SHA-256 校驗值..." -ForegroundColor Cyan
$hash = (Get-FileHash -Path $setupPath -Algorithm SHA256).Hash.ToLowerInvariant()
$shaFile = "$setupPath.sha256"
Set-Content -Path $shaFile -Value "$hash  AniSub-Setup-x64.exe" -Encoding Ascii

$pkg = Get-Content (Join-Path $root 'package.json') -Raw | ConvertFrom-Json
Write-Host "`n==> 打包完成！AniSub v$($pkg.version) (Windows x64)" -ForegroundColor Green
Write-Host "    安裝包：$setupPath"
Write-Host "    校驗檔：$shaFile"
Write-Host "    SHA256：$hash"
