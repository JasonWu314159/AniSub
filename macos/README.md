# AniSub (macOS) — 巴哈姆特動畫瘋「超前緩衝・零延遲」日文平假名字幕 App

專為 macOS 打造的純原生 SwiftUI 應用程式（獨立 Bundle ID `com.jason.AniSub`）。

## 核心運作原理

透過**單一 `WKWebView` 真實瀏覽器連線**（保留登入 Cookie、支援第三方 OAuth 登入彈窗、不繞過任何廣告或驗證），按下 **「啟動超前同步影院」**（`⌘⇧S`）後同步運作四條管線：

1. **背景超前播放（2.0～8.0 秒，推薦 5.0 秒）**：將播放中的 `WKWebView` 無縫移至背景獨立 16:9 視窗繼續提前播放。
2. **Core Audio Process Tap ＋ 立體聲延遲環形緩衝**：
   - 使用 `CATapMuted` 精準靜音 `WebKit.GPU` / `WebKit.WebContent` 直接輸出（排除主程式自身 PID，零回音）。
   - 一路即時送進日文語音辨識（Apple `SpeechAnalyzer` / `SFSpeechRecognizer` / 本機 Whisper / Gemini / OpenAI）並離線以 `CFStringTokenizer` 加上漢字上方平假名（ふりがな）。
   - 另一路經 `AVAudioSourceNode` 延遲 `D` 秒平滑輸出。
3. **原畫無損 1080p NV12 延遲影像 ＋ Metal 無邊框柔焦遮罩**：
   - 透過 `ScreenCaptureKit` 以原生 1080p NV12 `IOSurface` 緩衝（0% 壓縮失真，另可選 HEVC 30 Mbps 省記憶體），並以 60Hz 精準計時器零撕裂播放。
   - 使用 Metal `Core Image` 直接在當下影格的字幕位置做局部 `CIGaussianBlur`＋單層高斯羽化遮罩，完全無邊框、無雙槽形，自然融進背景蓋住原中字；雙擊可透視原中字 2.5 秒。
4. **Apple Vision OCR 畫面中字視覺輔助 ＋ 原生劇院介面**：
   - 超前裁切畫面底部 21% 字幕帶進行繁中 OCR，吃滿緩衝預讀「前句＋當句＋未來後句」三句脈絡，以語音辨識為最高權重＋平假名發音相似度保護機制修正同音漢字與專有名詞，並支援單調防跳動佇列與選用動態追焦。
   - 下方控制面板僅在鼠標移至底部面板區域時顯示；支援側滑集數清單、時間軸拖拉、`晚0.2s`/`早0.2s` 微調、`✥` 自由拖曳調整柔焦寬高、`.srt`/`.vtt` 拖放匯入匯出；按主視窗紅 `×` 立刻同步釋放所有背景視窗與音訊並退出 App。

## 建置與執行

```bash
chmod +x Scripts/build_app.sh
./Scripts/build_app.sh release
open AniSub.app
```

首次啟動「超前同步影院」時，macOS 會要求「**螢幕與系統音訊錄製**」與「**語音辨識**」權限；授權後重啟 App 即可流暢播放。
