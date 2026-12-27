import AppKit
import SwiftUI
@preconcurrency import Translation
import UniformTypeIdentifiers

public struct AniSubSettingsView: View {
    @Bindable var state: AniSubState
    @State private var searchQuery: String = ""
    @State private var detectNote: String = ""

    public init(state: AniSubState) {
        self.state = state
    }

    public var body: some View {
        TabView {
            syncAndEngineTab
                .tabItem { Label("超前同步與引擎", systemImage: "clock.arrow.2.circlepath") }

            furiganaTab
                .tabItem { Label("平假名與外觀", systemImage: "character.book.closed.ja") }

            transcriptTab
                .tabItem { Label("本集逐字稿", systemImage: "text.alignleft") }
        }
        .padding(16)
        .frame(minWidth: 660, minHeight: 520)
        .translationTask(state.translationTaskConfig) { session in
            await state.translationService.attachAndPrepareSwiftUISession(session)
            await state.refreshTranslationAvailability()
        }
        .translationTask(state.zhToJaTranslationTaskConfig) { session in
            await state.translationService.attachAndPrepareZhToJaSwiftUISession(session)
            await state.refreshTranslationAvailability()
        }
    }

    // MARK: - Tab 1: Look-Ahead Sync & ASR Engine

    private var syncAndEngineTab: some View {
        Form {
            Section("超前緩衝零延遲設定") {
                HStack {
                    Text("超前緩衝秒數：\(String(format: "%.1f 秒", state.lookAheadDelaySeconds))")
                    Slider(value: $state.lookAheadDelaySeconds, in: 1.5...8.0, step: 0.5)
                }
                Text("背景瀏覽器會提前這段秒數播放並搶先完成日文語音辨識，再將畫面、立體聲與字幕同步呈現。\n建議值：Apple 引擎 3.0～3.5 秒；本機 Whisper / 雲端 Gemini 4.5～6.0 秒。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Text("字幕同步微調：\(String(format: "%+.1f 秒", state.subtitleSyncOffsetSeconds))")
                    Slider(value: $state.subtitleSyncOffsetSeconds, in: -1.5...1.5, step: 0.1)
                }

                Toggle("影院模式自動裁切至影片播放區域（隱藏網頁外框）", isOn: $state.cropVideoToPlayerBox)

                Picker("延遲畫面畫質模式", selection: $state.videoQualityMode) {
                    ForEach(VideoQualityMode.allCases) { q in
                        Text(q.displayName).tag(q)
                    }
                }
                Text("「原畫無損直通」完全不經影片壓縮，直接原畫質 NV12 緩衝，畫質與原片 100% 一致；若超前延遲設到 6～8 秒想省記憶體，可改選 HEVC 30 Mbps。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("畫面中文字幕輔助決策與校對（Apple Vision OCR）") {
                Toggle("分析當前畫面中文字幕輔助決定顯示內容與時間點", isOn: $state.visionSyncEnabled)

                if state.visionSyncEnabled {
                    Picker("中文字幕輔助策略", selection: $state.screenContentStrategy) {
                        ForEach(ScreenContentStrategy.allCases) { s in
                            Text(s.displayName).tag(s)
                        }
                    }

                    Picker("AI 語意校對與補漏引擎", selection: $state.subtitleRefinementMode) {
                        ForEach(SubtitleRefinementMode.allCases) { m in
                            Text(m.displayName).tag(m)
                        }
                    }

                    HStack {
                        Text("Apple 離線中→日對照語言包（免 API Key 自動選句＆聽漏補全）：")
                            .font(.caption)
                        Spacer()
                        if state.appleZhToJaStatus == .installed {
                            Label("已就緒", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else {
                            Button("一鍵下載離線包") {
                                state.triggerAppleZhToJaDownload()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }

                    Toggle("依畫面原中文字幕有無與位置，自動動態調整柔焦區", isOn: $state.autoTrackScreenSubtitleBlur)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: state.appleIntelligenceAvailable ? "checkmark.seal.fill" : "sparkles")
                                .foregroundStyle(state.appleIntelligenceAvailable ? .green : .teal)
                            Text(state.appleIntelligenceStatusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text("運作方式（充分利用超前緩衝＋語音最高權重）：(1) 依據你設定的超前秒數（如 5 秒），自動預讀「前句＋當句＋未來後句」三句完整中字脈絡，徹底解決中日語序倒裝問題；(2) 嚴格保留聲優實際說出的日文語序與口語，附平假名發音相似度保護機制；(3) 等到畫面播出前約 1.5 秒仍完全沒聽到原聲時，才用中字補出備援日文。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if !state.lastScreenOCRText.isEmpty || state.screenFallbackCount > 0 {
                            Text("目前畫面中字：「\(state.lastScreenOCRText)」 · 校對 \(state.visionRefinedCount) 句 · 聽漏補全 \(state.screenFallbackCount) 句")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.teal)
                        }
                    }
                }
            }

            Section("日文語音辨識引擎") {
                Picker("辨識引擎", selection: $state.asrEngine) {
                    ForEach(ASREngineKind.allCases) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                }
                .onChange(of: state.asrEngine) { _, newEngine in
                    state.lookAheadDelaySeconds = newEngine.recommendedDelaySeconds
                }

                if state.asrEngine == .localWhisper {
                    Picker("執行模式", selection: $state.localWhisperMode) {
                        ForEach(LocalWhisperMode.allCases) { m in Text(m.displayName).tag(m) }
                    }
                    if state.localWhisperMode == .cli {
                        HStack {
                            TextField("/opt/homebrew/bin/whisper-cli", text: $state.whisperCLIPath)
                                .textFieldStyle(.roundedBorder)
                            Button("自動偵測") {
                                if let cli = LocalWhisperEngine.detectWhisperCLIPath() {
                                    state.whisperCLIPath = cli
                                    detectNote = "已找到：\(cli)"
                                } else {
                                    detectNote = "尚未安裝，可執行：brew install whisper-cpp"
                                }
                                if state.whisperModelPath.isEmpty, let m = LocalWhisperEngine.detectWhisperModels().first {
                                    state.whisperModelPath = m
                                }
                            }
                        }
                        HStack {
                            TextField("ggml 模型檔路徑（例如 ggml-large-v3-turbo.bin）", text: $state.whisperModelPath)
                                .textFieldStyle(.roundedBorder)
                            Button("瀏覽…") { chooseWhisperModel() }
                        }
                        if !detectNote.isEmpty {
                            Text(detectNote).font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        TextField("http://127.0.0.1:8080/v1/audio/transcriptions", text: $state.whisperServerURL)
                            .textFieldStyle(.roundedBorder)
                    }
                }

                if state.asrEngine == .cloudAPI || state.translationProvider == .cloudAI || state.subtitleRefinementMode == .cloudOrLocalLLM || state.subtitleRefinementMode == .auto {
                    Picker("雲端／本機 LLM 服務（語音辨識、翻譯或視覺校對共用）", selection: $state.cloudProvider) {
                        ForEach(CloudProviderKind.allCases) { p in Text(p.displayName).tag(p) }
                    }
                    if state.cloudProvider == .gemini {
                        SecureField("Gemini API Key（存於 Keychain）", text: $state.geminiAPIKey)
                            .textFieldStyle(.roundedBorder)
                        TextField("模型（預設 gemini-2.5-flash）", text: $state.geminiModel)
                            .textFieldStyle(.roundedBorder)
                    } else {
                        SecureField("OpenAI API Key（存於 Keychain）", text: $state.openAIAPIKey)
                            .textFieldStyle(.roundedBorder)
                        TextField("模型（預設 gpt-4o-mini-transcribe）", text: $state.openAIModel)
                            .textFieldStyle(.roundedBorder)
                    }
                    TextField("自訂 Base URL（可留空）", text: $state.cloudBaseURL)
                        .textFieldStyle(.roundedBorder)
                }
            }

            Section("系統權限捷徑") {
                HStack(spacing: 10) {
                    Button("螢幕與系統音訊錄製") {
                        openPrefs("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                    }
                    Button("語音辨識") {
                        openPrefs("x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
                    }
                }
                .controlSize(.small)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 2: Furigana & Appearance

    private var furiganaTab: some View {
        Form {
            Section("日文平假名效果預覽") {
                let sample = "この世界を守るために、絶対に諦めない！"
                let analyzed = JapaneseFuriganaService.analyze(sample, annotateKatakana: state.annotateKatakana)
                VStack(spacing: 6) {
                    RubyTextView(
                        segments: analyzed.segments,
                        fontSize: min(26, state.overlayFontSize),
                        showRuby: state.furiganaMode == .rubyAbove || state.furiganaMode == .both,
                        originalColor: state.overlayTheme.originalColor,
                        furiganaColor: state.overlayTheme.furiganaColor
                    )
                    if state.furiganaMode == .fullLine || state.furiganaMode == .both {
                        Text(analyzed.fullHiragana)
                            .font(.system(size: 13, weight: .medium, design: .rounded))
                            .foregroundStyle(state.overlayTheme.furiganaColor)
                    }
                    if state.showRomaji {
                        Text(analyzed.fullRomaji)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    if state.bilingualEnabled {
                        Text("為了守護這個世界，絕對不會放棄！")
                            .font(.system(size: 15, weight: .medium, design: .rounded))
                            .foregroundStyle(state.overlayTheme.translatedColor)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(14)
                .background(state.overlayTheme.backgroundTint.opacity(max(0.25, state.overlayBackgroundOpacity)), in: RoundedRectangle(cornerRadius: 12))
            }

            Section("平假名與翻譯") {
                Picker("平假名顯示方式", selection: $state.furiganaMode) {
                    ForEach(FuriganaDisplayMode.allCases) { m in Text(m.displayName).tag(m) }
                }
                Toggle("片假名也標註平假名", isOn: $state.annotateKatakana)
                Toggle("顯示羅馬拼音 (Romaji)", isOn: $state.showRomaji)
                Toggle("附加繁體中文翻譯（動畫瘋本身已有中字，建議可關閉）", isOn: $state.bilingualEnabled)

                if state.bilingualEnabled {
                    Picker("翻譯引擎", selection: $state.translationProvider) {
                        ForEach(TranslationProviderKind.allCases) { p in Text(p.displayName).tag(p) }
                    }
                    if state.translationProvider == .appleNative {
                        HStack {
                            Text("Apple 離線語言包（日 → 繁中）：")
                            Spacer()
                            if state.appleTranslationStatus == .installed {
                                Label("已安裝", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                            } else {
                                Button("下載離線語言包") { state.triggerAppleTranslationDownload() }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                            }
                        }
                    }
                }
            }

            Section("字幕與毛玻璃遮罩外觀") {
                Picker("色彩主題", selection: $state.overlayTheme) {
                    ForEach(OverlayTheme.allCases) { t in Text(t.displayName).tag(t) }
                }
                HStack {
                    Text("主字體大小：\(Int(state.overlayFontSize)) pt")
                    Slider(value: $state.overlayFontSize, in: 14...44, step: 1)
                }
                Toggle("常駐毛玻璃遮住動畫瘋原本的中文字幕（雙擊毛玻璃可偷看 2.5 秒）", isOn: $state.keepFrostedCoverAlwaysVisible)
                HStack {
                    Text("毛玻璃深淺濃度：\(Int(state.overlayBackgroundOpacity * 100))%")
                    Slider(value: $state.overlayBackgroundOpacity, in: 0.0...1.0, step: 0.05)
                }
                HStack {
                    Text("毛玻璃遮罩寬度：\(Int(state.frostedCoverWidth)) px")
                    Slider(value: $state.frostedCoverWidth, in: 260...960, step: 20)
                }
                HStack {
                    Text("毛玻璃遮罩高度：\(Int(state.frostedCoverHeight)) px")
                    Slider(value: $state.frostedCoverHeight, in: 44...130, step: 2)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 3: Transcript

    private var transcriptTab: some View {
        VStack(spacing: 10) {
            HStack {
                TextField("搜尋日文台詞或平假名", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                Button("匯出 .srt") { state.exportSRT() }
                    .disabled(state.transcriptHistory.isEmpty)
                Button(role: .destructive) {
                    state.transcriptHistory.removeAll()
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(state.transcriptHistory.isEmpty)
            }

            if filtered.isEmpty {
                ContentUnavailableView(
                    "尚無台詞紀錄",
                    systemImage: "sparkles.tv",
                    description: Text("啟動「超前同步影院」後，每一句預先辨識的日文台詞與平假名都會保存在這裡。")
                )
            } else {
                List(filtered) { line in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Text(line.originalText)
                                .font(.body.weight(.semibold))
                                .textSelection(.enabled)
                            if line.isScreenFallback {
                                Text("中字補全")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.teal.opacity(0.25), in: Capsule())
                                    .foregroundStyle(.teal)
                            } else if line.isVisionRefined {
                                Image(systemName: "sparkles")
                                    .font(.caption2)
                                    .foregroundStyle(.mint)
                                    .help("已由畫面字幕視覺校對修正")
                            }
                        }
                        if let hira = line.fullHiragana, !hira.isEmpty, hira != line.originalText {
                            Text(hira)
                                .font(.caption)
                                .foregroundStyle(.teal)
                                .textSelection(.enabled)
                        }
                        if let zhHint = line.screenChineseHint, !zhHint.isEmpty {
                            Text("畫面中字：\(zhHint)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        if let trans = line.translatedText, !trans.isEmpty {
                            Text(trans)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
    }

    private var filtered: [SubtitleLine] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return state.transcriptHistory.reversed() }
        return state.transcriptHistory.reversed().filter {
            $0.originalText.localizedCaseInsensitiveContains(q) ||
            ($0.fullHiragana?.localizedCaseInsensitiveContains(q) == true)
        }
    }

    private func chooseWhisperModel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "bin") ?? .data]
        if panel.runModal() == .OK, let url = panel.url {
            state.whisperModelPath = url.path
        }
    }

    private func openPrefs(_ s: String) {
        if let u = URL(string: s) { NSWorkspace.shared.open(u) }
    }
}
