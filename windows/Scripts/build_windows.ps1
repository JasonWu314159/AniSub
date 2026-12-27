$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

Write-Host "==> [1/3] 檢查 Node.js..." -ForegroundColor Cyan
if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
    throw "尚未安裝 Node.js，請先至 https://nodejs.org 安裝 Node.js 20+ LTS。"
}

Write-Host "==> [2/3] 安裝套件與編譯 TypeScript..." -ForegroundColor Cyan
npm install
npm run build

Write-Host "==> [3/3] 打包 Windows .exe（NSIS 安裝檔 + Portable 免安裝版）..." -ForegroundColor Cyan
npm run dist:win

Write-Host "`n==> 打包完成！請查看：$root\release\" -ForegroundColor Green
