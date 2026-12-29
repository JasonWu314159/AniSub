# AniSub — 巴哈姆特動畫瘋「超前緩衝・零延遲」日文平假名字幕播放器

專為 **巴哈姆特動畫瘋（`ani.gamer.com.tw`）** 設計的零延遲日文字幕與平假名（ふりがな）學習播放器，提供 **macOS 原生版** 與 **Windows 版**。

## 專案結構

```text
AniSub/
├── macos/      # macOS 原生 SwiftUI 版（ScreenCaptureKit + Core Audio Tap + Apple SpeechAnalyzer + Vision OCR + Metal 柔焦）
└── windows/    # Windows 10/11 版（Electron + TypeScript + WebCodecs GPU 延遲 + WebAudio DelayNode + WinRT OCR + Kuromoji）
```

## 核心特色

- **背景超前緩衝（預設 5.0 秒，可調 2.0～8.0 秒）**：背景真實瀏覽器提前播放並先完成日文語音辨識、漢字上方平假名標註與畫面中字脈絡校對，再將原畫無損影像、延遲立體聲與字幕零延遲同步播出（不繞過任何登入、廣告或驗證）。
- **無邊框動畫同色系柔焦遮罩**：直接對當下動畫影格在字幕位置進行局部高斯模糊與單層平滑羽化，完全無外框、無玻璃槽形，自然融進畫面背景蓋住原中文字幕；雙擊字幕區可暫時透視原中字 2.5 秒。
- **語音最高權重 ＋ 畫面中字視覺輔助**：超前掃描動畫瘋畫面底部官方中文字幕，充分利用 5 秒緩衝預讀「前句＋當句＋未來後句」三句脈絡，解決中日語序倒裝；搭配平假名發音相似度保護機制與佇列去重防跳動，只修正同音漢字與專有名詞，絕不覆蓋原聲語序。
- **純原生劇院體驗**：滑鼠移至下方控制面板區才滑出控制列（時間軸、`-10s`/`+10s`、`晚0.2s`/`早0.2s` 字幕微調、`✥` 拖曳微調柔焦位置大小、倍速、彈幕開關、側滑集數清單），按下視窗紅 `×` 即乾淨釋放資源並退出整個 App。

## 快速開始

### macOS 版（macOS 15+，推薦 macOS 26+ Apple Silicon）
```bash
cd macos
chmod +x Scripts/build_app.sh
./Scripts/build_app.sh release
open AniSub.app
```
詳細說明請見 [macos/README.md](macos/README.md)。

### Windows 版（Windows 10 / 11 x64）
- **一般使用者**：請至 [GitHub Releases](https://github.com/JasonWu314159/AniSub/releases) 下載單一安裝包 **`AniSub-Setup-x64.exe`**（勿下載 `Source code` 壓縮檔），雙擊安裝至 `%LOCALAPPDATA%\Programs\AniSub`，安裝完成後即可刪除原始安裝包；支援原地升級、App 內與 Windows 系統設定解除安裝（可選保留資料或完整清除 App 私有目錄）。
- **開發者本機打包**（需 Node.js 20+）：在 Windows 上執行 `windows\Scripts\build_windows.bat` 或 `windows\Scripts\build_windows.ps1`，將產生 `windows\release\AniSub-Setup-x64.exe` 與 `.sha256` 校驗檔；開發啟動可執行：
```powershell
cd windows
npm install
npm test
npm start
```
詳細安裝、更新與解除安裝說明請見 [windows/README.md](windows/README.md)。
