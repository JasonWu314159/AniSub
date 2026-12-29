# AniSub for Windows — 巴哈姆特動畫瘋「超前緩衝・零延遲」日文平假名字幕播放器

與 macOS 版 `AniSub` 及通用工具 `LiveSub` 完全獨立的 Windows 10 / 11（x64）專屬應用程式（Electron + TypeScript + WebCodecs GPU 延遲管線 + WebAudio 零漂移延遲 + Windows 原生 WinRT OCR + Kuromoji 離線平假名）。

## 一般使用者：安裝、啟動、更新與解除安裝

### 1. 下載與安裝（單一安裝包）
- 支援系統：**Windows 10 / Windows 11（64 位元 x64）**。
- 請前往 [官方 GitHub Releases](https://github.com/JasonWu314159/AniSub/releases) 下載單一正式安裝包：
  - **`AniSub-Setup-x64.exe`**
  - *(註：GitHub 自動附加的 `Source code (zip)` 與 `Source code (tar.gz)` 為開發者原始碼，並非安裝包，一般使用者只需下載 `AniSub-Setup-x64.exe`。)*
- （選用）驗證 SHA-256 校驗值：可對照 Release 附帶的 `AniSub-Setup-x64.exe.sha256`，於 PowerShell 執行 `Get-FileHash .\AniSub-Setup-x64.exe -Algorithm SHA256`。
- 雙擊 `AniSub-Setup-x64.exe` 依精靈完成安裝：
  - 採用最小權限 **per-user** 安裝，預設安裝至 `%LOCALAPPDATA%\Programs\AniSub`（無須系統管理員權限）。
  - 自動建立 **桌面捷徑** 與 **開始功能表捷徑**（指向正式安裝位置的 `AniSub.exe`），並自動註冊至 Windows「設定 → 應用程式 → 已安裝的應用程式」。
  - 安裝完成後即可直接刪除原始下載的 `AniSub-Setup-x64.exe`，不會影響應用程式運作。

### 2. 日常啟動、開機自啟與完整退出
- 可由桌面捷徑、開始功能表或系統匣圖示開啟；內建單一實例機制，重複點擊捷徑會自動喚回現有視窗而不會重複產生背景程序。
- **開機自動啟動**：預設關閉；可在「設定（`Ctrl+,`）→ 關於與管理」內隨時切換。
- **完整退出**：按下視窗右上角紅色 `×`、系統匣選單「結束應用程式」或「設定 → 關於與管理 → 結束應用程式」，皆會完整停止背景播放視窗、延遲音訊、WinRT OCR 與 Whisper 子程序並真正退出（不會縮到背景常駐）；若尚有未匯出的本集逐字稿或進行中的下載，會先提醒確認。

### 3. 原地升級更新
- 在「設定 → 關於與管理」可點擊 **「檢查官方新版本」** 或 **「前往官方 GitHub Releases」**。
- 直接下載並執行新版 `AniSub-Setup-x64.exe` 即可原地升級，**不須先手動解除安裝舊版**；升級過程會自動關閉運行中的程式，並完整保留設定檔、DPAPI 加密 API Key、內建瀏覽器登入狀態與本機 Whisper 模型。
- App 內自動下載更新僅允許來自官方 `https://github.com/JasonWu314159/AniSub/releases/download/` 的 HTTPS 來源，且須通過官方 SHA-256 校驗才會啟動安裝程式。

### 4. 解除安裝與資料清理
- **從 App 內解除安裝**：開啟「設定 → 關於與管理」，可選擇：
  - **一般解除安裝（保留設定）**：呼叫官方解除安裝程式，移除主程式、桌面／開始功能表捷徑、開機自啟註冊與系統已安裝清單項目，並**保留**個人設定與本機 Whisper 模型。
  - **完整卸載並清除 App 私有資料**：經雙重確認後，由官方解除安裝程式一併清除僅屬於 AniSub 的私有目錄：
    - `%APPDATA%\AniSub`（設定檔、加密 API Key、內建瀏覽器快取與登入資料）
    - `%LOCALAPPDATA%\AniSub`（透過 AniSub 安裝的本機 Whisper 執行檔與模型、更新暫存）
    - **不會**刪除您自行匯出或建立的 `.srt`（預設匯出至「文件」資料夾）或其他個人文件。
- **從 Windows 系統設定解除安裝**：無須啟動 AniSub，亦可隨時至 Windows「設定 → 應用程式 → 已安裝的應用程式」找到 **AniSub** 直接解除安裝；解除安裝精靈同樣會預設保留資料，並詢問是否需要一併清除上述兩個 AniSub 私有目錄。

---

## 核心功能（完整對齊 macOS 版）

1. **真實瀏覽器連線（不繞過任何登入、廣告或驗證）**：
   - 內建 Chromium 瀏覽器直接開啟 `https://ani.gamer.com.tw`，保留登入 Cookie，支援第三方 OAuth 登入彈窗；網頁內點 `[ ]` 全螢幕會直接在目前視窗展開，按 `F11` 可將整個 App 切換全螢幕。
2. **背景超前緩衝（預設 5.0 秒，可調 2.0～8.0 秒）＋ 零延遲同步影院**：
   - **原畫無損 GPU 影像延遲**：以 WebCodecs `VideoFrame` VRAM 佇列緩衝背景 1080p 畫面（0% 壓縮失真）。
   - **WebAudio `DelayNode` 立體聲延遲**：直接攔截網頁 `<video>` 音訊分流——一路延遲 `D` 秒輸出喇叭（零回音、免 WASAPI 權限）、一路即時 16kHz 單聲道送進日文語音辨識。
3. **無邊框動畫同色系柔焦遮罩**：
   - 直接在當下動畫影格的 `<canvas>` 上做局部高斯模糊＋單層平滑羽化遮罩，完全沒有外框或玻璃槽形，自然融進動畫背景；雙擊字幕區可透視原中文字幕 2.5 秒；按 `✥` 可自由拖曳並微調柔焦寬高。
4. **純原生風格劇院控制列**：
   - 只有滑鼠移到下方控制面板區域時才顯示底部控制面板（移到最上方才顯示標題列），看片零干擾。
5. **語音最高權重 ＋ 畫面中字視覺輔助（Windows 原生 WinRT OCR）**：
   - 透過 Windows 10/11 內建 `Windows.Media.Ocr.OcrEngine`（`zh-Hant`）超前掃描畫面底部 21% 中文字幕帶，動態預讀「前句＋當句＋未來後句」三句脈絡，搭配平假名發音相似度保護機制與佇列去重防跳動。
   - **本機免費離線語音辨識（推薦）**：開啟「設定 → 超前同步與引擎」點 **「⬇ 一鍵安裝 Windows 本機 Whisper 與日文模型」**，確認下載來源與用途後，會自動透過 HTTPS 下載官方 `whisper.cpp` 與 `ggml-large-v3-turbo-q5_0.bin` 並驗證 SHA-256 安裝至 `%LOCALAPPDATA%\AniSub\whisper`。
   - 亦支援 **Google Gemini 2.5 Flash**、**OpenAI** 與本機 **Ollama**（API Key 以 Windows DPAPI 加密儲存），以及離線 **Kuroshiro + Kuromoji** 漢字上方平假名與 `.srt`／`.vtt` 匯入匯出。

---

## 開發者：在 Windows 10 / 11 上建置與打包

1. 安裝 [Node.js 20+ LTS](https://nodejs.org/)（建議 Node.js 24 LTS）。
2. 在 `AniSub\windows` 目錄直接雙擊 **`Scripts\build_windows.bat`**（或於 PowerShell 執行 `.\Scripts\build_windows.ps1`）：
   - 自動執行 `npm install`、`npm test`、`npm run build`、`npm run dist:win`，並產生單一正式安裝包與校驗檔：
     - `release\AniSub-Setup-x64.exe`
     - `release\AniSub-Setup-x64.exe.sha256`
3. 開發模式直接啟動：
   ```powershell
   npm install
   npm test
   npm start
   ```
4. CI 自動驗證：本專案附帶 [`.github/workflows/windows-build.yml`](../.github/workflows/windows-build.yml)，會於 `windows-latest` 自動執行單元測試、打包 `AniSub-Setup-x64.exe`、驗證靜默安裝／捷徑／已安裝清單／原地升級／一般卸載／完整卸載流程，並僅上傳建置產物（不自動發布公開 Release）。
