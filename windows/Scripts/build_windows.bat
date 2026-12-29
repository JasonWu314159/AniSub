@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0.."

echo ==> [1/4] 檢查 Node.js 環境...
where node >nul 2>nul
if errorlevel 1 (
    echo [錯誤] 尚未安裝 Node.js，請先至 https://nodejs.org 安裝 Node.js 20+ LTS。
    pause
    exit /b 1
)

echo ==> [2/4] 安裝相依套件、執行單元測試並編譯 TypeScript...
call npm install
if errorlevel 1 exit /b 1

call npm test
if errorlevel 1 exit /b 1

call npm run build
if errorlevel 1 exit /b 1

echo ==> [3/4] 打包正式 Windows x64 安裝包 (AniSub-Setup-x64.exe)...
call npm run dist:win
if errorlevel 1 exit /b 1

echo ==> [4/4] 計算 SHA-256 校驗值...
powershell -NoProfile -Command "$f='release\AniSub-Setup-x64.exe'; if(!(Test-Path $f)){exit 1}; $h=(Get-FileHash $f -Algorithm SHA256).Hash.ToLower(); Set-Content ($f+'.sha256') ($h+'  AniSub-Setup-x64.exe') -Encoding Ascii; Write-Host ('    SHA256: '+$h)"
if errorlevel 1 exit /b 1

echo.
echo ==> 打包完成！請查看：
echo     %CD%\release\AniSub-Setup-x64.exe
echo     %CD%\release\AniSub-Setup-x64.exe.sha256
pause
