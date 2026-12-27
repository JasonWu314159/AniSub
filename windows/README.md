# AniSub for Windows — 巴哈姆特動畫瘋「超前緩衝・零延遲」日文平假名字幕播放器

與 macOS 版 `AniSub` 及通用工具 `LiveSub` 完全獨立的 Windows 10/11 專屬應用程式（Electron + TypeScript + WebCodecs GPU 延遲管線 + WebAudio 零漂移延遲 + Windows 原生 WinRT OCR + Kuromoji 離線平假名）。

## 核心功能（完整對齊 macOS 版）

1. **真實瀏覽器連線（不繞過任何登入、廣告或驗證）**：
   - 內建 Chromium 瀏覽器直接開啟 `https://ani.gamer.com.tw`，保留登入 Cookie，支援第三方 OAuth 登入彈窗；網頁內點 `[ ]` 全螢幕會直接在目前視窗展開，按 `F11` 可將整個 App 切換全螢幕。
2. **背景超前緩衝（預設 5.0 秒，可調 2.0～8.0 秒）＋ 零延遲同步影院**：
   - **原畫無損 GPU 影像延遲**：以 WebCodecs `VideoFrame` VRAM 佇列緩衝背景 1080p 畫面（0% 壓縮失真）。
   - **WebAudio `DelayNode` 立體聲延遲**：直接攔截網頁 `<video>` 音訊分流——一路延遲 `D` 秒輸出喇叭（零回音、免 WASAPI 權限）、一路即時 16kHz 單聲道送進日文語音辨識。
3. **無邊框動畫同色系柔焦遮罩**：
   - 直接在當下動畫影格的 `<canvas>` 上做局部高斯模糊＋單層平滑羽化遮罩，完全沒有外框或玻璃槽形，自然融進動畫背景；雙擊字幕區可透視原中文字幕 2.5 秒。
   - 按底部控制列的 `✥` 按鈕可暫時收起控制列，直接拖曳並微調柔焦寬高。
4. **純原生風格劇院控制列**：
   - **只有滑鼠移到下方控制面板區域時才顯示底部控制面板**（移到最上方才顯示標題列），看片零干擾。
   - 內建時間軸拖拉、`-10s`／播放暫停（空白鍵）／`+10s`、`晚0.2s`／`早0.2s` 字幕微調、倍速（`0.75x–2.0x`）、彈幕開關、音量與從頁面 HTML 解析的側滑集數選單。
   - **按下視窗右上角紅色 `×` 立即清理背景視窗、音訊與 OCR 程序並完全退出整個 App**。
5. **語音最高權重 ＋ 畫面中字視覺輔助（Windows 原生 WinRT OCR）**：
   - 透過 Windows 10/11 內建 `Windows.Media.Ocr.OcrEngine`（`zh-Hant`）超前掃描畫面底部 21% 中文字幕帶，動態吃滿整個 5 秒緩衝預讀「前句＋當句＋未來後句」三句脈絡，徹底解決中日語序倒裝；搭配**平假名發音相似度保護機制**與**佇列去重防跳動**，只修正同音漢字與專有名詞，絕不覆蓋原聲語序。
   - 支援 **本機 Whisper（100% 離線免費，內附一鍵安裝腳本）**、**Google Gemini 2.5 Flash**、**OpenAI** 與本機 **Ollama**；API Key 以 Windows DPAPI 加密儲存。
   - 離線 **Kuroshiro + Kuromoji** 漢字上方平假名（ふりがな）自動拆送假名，並支援拖放 `.srt`／`.vtt` 字幕與匯出本集逐字稿 `.srt`。

## 在 Windows 10 / 11 上執行與打包成 `.exe`

1. 安裝 [Node.js 20+ LTS](https://nodejs.org/)。
2. 將 `AniSub-Windows` 資料夾複製到 Windows 電腦，直接雙擊執行：
   - **`Scripts\build_windows.bat`**（或 PowerShell 執行 `.\Scripts\build_windows.ps1`）
   - 完成後會在 `release\` 產生：
     - `AniSub-1.0.0-x64-nsis.exe`（標準 Windows 安裝檔）
     - `AniSub-1.0.0-x64-portable.exe`（免安裝單檔綠色版）
3. 開發模式直接啟動：
   ```powershell
   npm install
   npm start
   ```
4. **本機免費離線語音辨識（推薦）**：
   - 打開 AniSub → `Ctrl+,` 開啟設定 → 點 **「⬇ 一鍵安裝 Windows 本機 Whisper 與日文模型」**（或手動執行 `.\Scripts\install_whisper.ps1`），就會自動把 `whisper-cli.exe` 與 `ggml-large-v3-turbo-q5_0.bin` 裝到 `%LOCALAPPDATA%\AniSub\whisper`。
   - 或直接改選「雲端 AI API」填入 Gemini / OpenAI API Key 即可使用。
