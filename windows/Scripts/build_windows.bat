@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0.."

echo ==> [1/3] 檢查 Node.js 環境...
where node >nul 2>nul
if errorlevel 1 (
    echo [錯誤] 尚未安裝 Node.js，請先至 https://nodejs.org 安裝 Node.js 20+ LTS。
    pause
    exit /b 1
)

echo ==> [2/3] 安裝相依套件並編譯 TypeScript...
call npm install
if errorlevel 1 exit /b 1

call npm run build
if errorlevel 1 exit /b 1

echo ==> [3/3] 打包 Windows 安裝檔與免安裝版 (.exe)...
call npm run dist:win
if errorlevel 1 exit /b 1

echo.
echo ==> 打包完成！輸出檔案位於：
echo     %CD%\release\
pause
