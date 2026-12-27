import AppKit
import SwiftUI
@preconcurrency import Translation
import UniformTypeIdentifiers

/// Main AniSub SwiftUI window seamlessly switching between:
/// 1. Browse Mode (live ani.gamer.com.tw WKWebView for browsing, login, ads, episode selection)
/// 2. Delayed Sync Theater Mode (background WKWebView runs D seconds AHEAD -> delayed HW video +
///    delayed stereo audio + pre-loaded 0-ms synced draggable single-line Japanese Furigana subtitles!)
public struct MainAnimeShellView: View {
    @Bindable var state: AniSubState

    @State private var urlFieldText: String = "https://ani.gamer.com.tw"
    @State private var subOffsetX: CGFloat = CGFloat(UserDefaults.standard.double(forKey: "anisub.sub.offsetX"))
    @State private var subOffsetY: CGFloat = CGFloat(
        UserDefaults.standard.object(forKey: "anisub.sub.offsetY") as? Double ?? -44.0
    )
    @State private var isHoveringFullscreenPill: Bool = false
    @State private var isDropTargeted: Bool = false

    public init(state: AniSubState) {
        self.state = state
    }

    public var body: some View {
        let hideTopBar = state.isWebPlayerFullscreen || state.mode == .delayedTheater

        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                if !hideTopBar {
                    topToolbar
                }

                // Clear, prominent error/permission banner right at the top (never hidden behind macOS Dock!)
                if let err = state.lastErrorMessage {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow)
                        Text(err)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.white)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if state.needsScreenRecordingPermission {
                            Button("開啟系統設定授權") {
                                state.openScreenRecordingSettings()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.white)
                            .foregroundStyle(.black)
                            .controlSize(.small)
                        }
                        Button("關閉") {
                            state.lastErrorMessage = nil
                            state.needsScreenRecordingPermission = false
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.red.opacity(0.88))
                }

                ZStack(alignment: .bottom) {
                    if state.mode == .browsing {
                        PersistentWebViewContainer(webHost: state.webHost)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        // Browse-mode live / .srt subtitle overlay
                        DraggableSubtitleOverlay(
                            state: state,
                            subOffsetX: $subOffsetX,
                            subOffsetY: $subOffsetY,
                            isPositioningMode: false
                        )
                    } else {
                        // Theater mode hosts DraggableSubtitleOverlay STRICTLY BELOW its Cinema HUD
                        // so the bottom control bar is always 100% clickable!
                        NativeCinemaTheaterView(
                            state: state,
                            subOffsetX: $subOffsetX,
                            subOffsetY: $subOffsetY
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                    handleSRTDrop(providers: providers)
                }
                .overlay {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                            .padding(12)
                            .overlay {
                                Text("放開即可載入 .srt / .vtt 日文字幕（自動標平假名並同步影片）")
                                    .font(.headline)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                                    .background(.ultraThinMaterial, in: Capsule())
                            }
                            .allowsHitTesting(false)
                    }
                }
            }
            .background(state.mode == .delayedTheater ? Color.black.opacity(0.992) : Color(nsColor: .windowBackgroundColor))

            // Always-clickable floating mini pill in Webpage Fullscreen (positioned below macOS menu bar!)
            if state.isWebPlayerFullscreen && state.mode == .browsing {
                HStack {
                    Spacer()
                    HStack(spacing: 8) {
                        Button {
                            Task { await state.enterDelayedTheaterMode() }
                        } label: {
                            Label(
                                state.isStartingSync ? "建立緩衝中…" : "啟動超前同步影院",
                                systemImage: "sparkles.tv.fill"
                            )
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.teal, in: Capsule())
                            .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .disabled(state.isStartingSync)

                        Button {
                            state.webHost.exitWebPlayerFullscreen()
                        } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(6)
                                .background(Color.white.opacity(0.18), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("退出網頁全螢幕 (Esc)")
                    }
                    .padding(6)
                    .background(Color.black.opacity(0.62), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                    .opacity(isHoveringFullscreenPill || state.isStartingSync ? 1.0 : 0.28)
                    .onHover { hovering in
                        withAnimation(.easeInOut(duration: 0.16)) {
                            isHoveringFullscreenPill = hovering
                        }
                    }
                }
                .padding(.top, 38)
                .padding(.trailing, 18)
            }
        }
        .background(WindowAccessorView { window in
            state.mainWindow = window
            // Restore native macOS green-button fullscreen Space for the whole app!
            window.collectionBehavior.remove(.fullScreenNone)
            window.collectionBehavior.insert(.fullScreenPrimary)
        })
        .onChange(of: state.currentURLString) { _, newURL in
            urlFieldText = newURL
        }
        .onExitCommand {
            if state.isWebPlayerFullscreen {
                state.webHost.exitWebPlayerFullscreen()
            }
        }
        .translationTask(state.zhToJaTranslationTaskConfig) { session in
            await state.translationService.attachAndPrepareZhToJaSwiftUISession(session)
            await state.refreshTranslationAvailability()
        }
        .onDisappear {
            // Safety net: if the SwiftUI main window scene is torn down (e.g. red X in Full Screen),
            // immediately tear down bgWindow and terminate the entire app cleanly!
            state.forceShutdownImmediately()
            NSApp.terminate(nil)
        }
        .frame(minWidth: 1000, minHeight: 650)
    }

    // MARK: - Top Control Bar

    private var topToolbar: some View {
        HStack(spacing: 8) {
            if state.mode == .browsing {
                browseNavigationControls
            } else {
                theaterNavigationControls
            }

            Spacer(minLength: 6)

            // Look-ahead delay selector (how many seconds ahead the background player runs!)
            Menu {
                ForEach([2.0, 3.0, 3.5, 5.0, 6.0, 8.0], id: \.self) { sec in
                    Button {
                        state.lookAheadDelaySeconds = sec
                    } label: {
                        HStack {
                            Text(String(format: "超前緩衝 %.1f 秒%@", sec, sec == 5.0 ? "（推薦・含前後句預讀）" : ""))
                            if abs(state.lookAheadDelaySeconds - sec) < 0.05 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Divider()
                ForEach(VideoQualityMode.allCases) { q in
                    Button {
                        state.videoQualityMode = q
                    } label: {
                        HStack {
                            Text(q.displayName)
                            if state.videoQualityMode == q { Image(systemName: "checkmark") }
                        }
                    }
                }
                Divider()
                Toggle("僅顯示影片畫面（裁切網頁外框）", isOn: $state.cropVideoToPlayerBox)
            } label: {
                Label(String(format: "超前 %.1fs", state.lookAheadDelaySeconds), systemImage: "clock.arrow.2.circlepath")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("設定背景影片提前播放秒數（讓 AI 有充裕時間先辨識完再同步呈現）")

            // Primary Hero Button: Enter / Exit Delayed Look-Ahead Sync Theater Mode!
            Button {
                Task {
                    if state.mode == .browsing {
                        await state.enterDelayedTheaterMode()
                    } else {
                        await state.exitDelayedTheaterMode()
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: state.mode == .delayedTheater ? "arrow.uturn.backward.circle.fill" : "sparkles.tv.fill")
                    Text(
                        state.isStartingSync
                            ? "建立緩衝中…"
                            : (state.mode == .delayedTheater ? "返回動畫瘋選集" : "啟動超前同步影院")
                    )
                    .font(.system(size: 12, weight: .semibold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(state.mode == .delayedTheater ? .orange : .teal)
            .controlSize(.small)
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(state.isStartingSync)
            .help("啟動／退出超前同步影院 (⌘⇧S)")

            // Furigana & translation quick menu
            Menu {
                ForEach(FuriganaDisplayMode.allCases) { mode in
                    Button {
                        state.furiganaMode = mode
                    } label: {
                        HStack {
                            Text(mode.displayName)
                            if state.furiganaMode == mode { Image(systemName: "checkmark") }
                        }
                    }
                }
                Divider()
                Toggle("顯示羅馬拼音", isOn: $state.showRomaji)
                Toggle("顯示繁體中文翻譯", isOn: $state.bilingualEnabled)
                Divider()
                Button("載入外掛日文字幕 (.srt/.vtt)…") { state.openSRTFilePicker() }
                if state.mode == .browsing {
                    Button(state.isLiveCaptionsActiveInBrowse ? "停止瀏覽頁即時字幕" : "在瀏覽頁直接開即時字幕（不延遲畫面）") {
                        Task { await state.toggleBrowseLiveCaptions() }
                    }
                }
                Divider()
                Button("重設字幕拖曳位置") {
                    withAnimation(.spring(response: 0.25)) {
                        subOffsetX = 0
                        subOffsetY = -64
                        UserDefaults.standard.set(0.0, forKey: "anisub.sub.offsetX")
                        UserDefaults.standard.set(-64.0, forKey: "anisub.sub.offsetY")
                    }
                }
            } label: {
                Label("あ \(state.furiganaMode.shortName)", systemImage: "character.book.closed.ja")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            // App native macOS Fullscreen toggle (lets the whole app have its own Space!)
            Button {
                state.mainWindow?.toggleFullScreen(nil)
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("f", modifiers: [.command, .control])
            .help("整個 App 切換全螢幕 Space（網頁內的全螢幕按鈕則會直接填滿本視窗、不另跳新 Space）")

            Button {
                state.onOpenSettingsWindow?()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("設定辨識引擎、Whisper／API 與逐字稿")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var browseNavigationControls: some View {
        HStack(spacing: 6) {
            Group {
                Button { state.webHost.webView.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!state.canGoBack)
                Button { state.webHost.webView.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!state.canGoForward)
                Button {
                    if state.isLoadingPage { state.webHost.webView.stopLoading() }
                    else { state.webHost.webView.reload() }
                } label: { Image(systemName: state.isLoadingPage ? "xmark" : "arrow.clockwise") }
                Button {
                    state.webHost.load(urlString: "https://ani.gamer.com.tw")
                } label: { Image(systemName: "house") }
            }
            .buttonStyle(.borderless)

            HStack(spacing: 6) {
                Image(systemName: state.telemetry.hasVideo ? "play.rectangle.fill" : "globe")
                    .font(.caption)
                    .foregroundStyle(state.telemetry.hasVideo ? .green : .secondary)

                TextField("https://ani.gamer.com.tw", text: $urlFieldText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .onSubmit { state.webHost.load(urlString: urlFieldText) }

                if state.telemetry.hasVideo {
                    Text(state.telemetry.isPlaying ? "播放中" : "已就緒")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(state.telemetry.isPlaying ? .green : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                        .fixedSize()
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .frame(minWidth: 260, maxWidth: 500)
        }
    }

    private var theaterNavigationControls: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(state.isTheaterBuffering ? Color.orange : (state.isTheaterPaused ? Color.yellow : Color.green))
                    .frame(width: 8, height: 8)
                Text(state.statusMessage)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }

            if !state.isTheaterBuffering {
                // Subtitle timing micro-offset controls (-0.1s / +0.1s)
                HStack(spacing: 3) {
                    Text("字幕微調")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Button("-0.1s") { state.subtitleSyncOffsetSeconds = ((state.subtitleSyncOffsetSeconds - 0.1) * 10).rounded() / 10 }
                    Text(String(format: "%+.1fs", state.subtitleSyncOffsetSeconds))
                        .font(.system(size: 11).monospacedDigit())
                        .frame(width: 42)
                    Button("+0.1s") { state.subtitleSyncOffsetSeconds = ((state.subtitleSyncOffsetSeconds + 0.1) * 10).rounded() / 10 }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
    }

    private func handleSRTDrop(providers: [NSItemProvider]) -> Bool {
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
                else { url = item as? URL }
                if let url {
                    Task { @MainActor in
                        state.loadSRTFile(url: url)
                    }
                }
            }
            return true
        }
        return false
    }
}

/// Reusable compact feathered frosted-glass draggable Japanese + Furigana subtitle overlay.
/// Placed strictly BELOW the Native Cinema HUD in Theater Mode so it never blocks bottom player controls!
public struct DraggableSubtitleOverlay: View {
    @Bindable var state: AniSubState
    @Binding var subOffsetX: CGFloat
    @Binding var subOffsetY: CGFloat
    public let isPositioningMode: Bool
    @Binding var isPeekingOriginalSub: Bool
    public let onFrameInTheaterChanged: ((CGRect) -> Void)?

    @State private var dragDelta: CGSize = .zero
    @State private var peekTask: Task<Void, Never>?

    public init(
        state: AniSubState,
        subOffsetX: Binding<CGFloat>,
        subOffsetY: Binding<CGFloat>,
        isPositioningMode: Bool = false,
        isPeekingOriginalSub: Binding<Bool> = .constant(false),
        onFrameInTheaterChanged: ((CGRect) -> Void)? = nil
    ) {
        self.state = state
        self._subOffsetX = subOffsetX
        self._subOffsetY = subOffsetY
        self.isPositioningMode = isPositioningMode
        self._isPeekingOriginalSub = isPeekingOriginalSub
        self.onFrameInTheaterChanged = onFrameInTheaterChanged
    }

    public var body: some View {
        let line = state.displayedSubtitle
        let shouldShowCover = (line != nil) ||
            isPositioningMode ||
            (state.mode == .delayedTheater && !state.isTheaterBuffering && state.keepFrostedCoverAlwaysVisible)

        if shouldShowCover {
            let showRuby = state.furiganaMode == .rubyAbove || state.furiganaMode == .both
            let showFull = state.furiganaMode == .fullLine || state.furiganaMode == .both

            let dx = subOffsetX + dragDelta.width
            let dy = subOffsetY + dragDelta.height

            ZStack {
                if let line {
                    VStack(spacing: 4) {
                        RubyTextView(
                            segments: line.rubySegments.isEmpty
                                ? [RubySegment(surface: line.originalText, hiragana: nil)]
                                : line.rubySegments,
                            fontSize: state.overlayFontSize,
                            showRuby: showRuby,
                            originalColor: state.overlayTheme.originalColor,
                            furiganaColor: state.overlayTheme.furiganaColor,
                            isVolatile: !line.isFinal
                        )

                        if showFull, let hira = line.fullHiragana, !hira.isEmpty, hira != line.originalText {
                            Text(hira)
                                .font(.system(size: max(12, state.overlayFontSize * 0.62), weight: .medium, design: .rounded))
                                .foregroundStyle(state.overlayTheme.furiganaColor)
                                .multilineTextAlignment(.center)
                                .shadow(color: .black.opacity(0.95), radius: 1.5, y: 1)
                                .shadow(color: .black.opacity(0.8), radius: 4, y: 1)
                        }

                        if state.showRomaji, let romaji = line.fullRomaji, !romaji.isEmpty {
                            Text(romaji)
                                .font(.system(size: max(11, state.overlayFontSize * 0.50), design: .monospaced))
                                .foregroundStyle(.white.opacity(0.85))
                                .multilineTextAlignment(.center)
                                .shadow(color: .black.opacity(0.95), radius: 2, y: 1)
                        }

                        if state.bilingualEnabled, let trans = line.translatedText, !trans.isEmpty {
                            Text(trans)
                                .font(.system(size: max(13, state.overlayFontSize * 0.76), weight: .medium, design: .rounded))
                                .foregroundStyle(state.overlayTheme.translatedColor)
                                .multilineTextAlignment(.center)
                                .shadow(color: .black.opacity(0.95), radius: 1.5, y: 1)
                                .shadow(color: .black.opacity(0.8), radius: 4, y: 1)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 4)
                } else if isPositioningMode {
                    Text("無邊框高斯模糊遮罩區（拖曳對準原中文字幕）")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.9))
                        .shadow(color: .black.opacity(0.95), radius: 2, y: 1)
                        .padding(.horizontal, 18)
                }
            }
            .frame(
                minWidth: CGFloat(state.frostedCoverWidth),
                maxWidth: max(CGFloat(state.frostedCoverWidth), 780),
                minHeight: CGFloat(state.frostedCoverHeight)
            )
            .fixedSize(horizontal: false, vertical: true)
            .background {
                // In Theater Mode, VideoSurfaceView renders the TRUE borderless live-video GPU Gaussian blur!
                // Only use the soft borderless dark scrim in Browse Mode (where there is no VideoSurfaceView).
                if state.mode == .browsing {
                    SoftBrowseSubtitleBackdropView(
                        tintColor: state.overlayTheme.backgroundTint,
                        tintOpacity: state.overlayBackgroundOpacity
                    )
                }
            }
            .overlay {
                if isPositioningMode {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.teal.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            // NOTE: `.onGeometryChange` is a child of `.offset(x: dx, y: dy)`, so `proxy.frame(in: .named("theaterSpace"))`
            // ALREADY includes `(dx, dy)` — do NOT add `.offsetBy(dx: dy:)` again or the blur patch shifts 2x!
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named("theaterSpace"))
            } action: { newFrame in
                onFrameInTheaterChanged?(newFrame)
            }
            .offset(x: dx, y: dy)
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in dragDelta = value.translation }
                    .onEnded { value in
                        subOffsetX += value.translation.width
                        subOffsetY += value.translation.height
                        dragDelta = .zero
                        UserDefaults.standard.set(Double(subOffsetX), forKey: "anisub.sub.offsetX")
                        UserDefaults.standard.set(Double(subOffsetY), forKey: "anisub.sub.offsetY")
                    }
            )
            .onTapGesture(count: 2) {
                triggerTemporaryPeek()
            }
            .transition(.opacity)
        }
    }

    private func triggerTemporaryPeek() {
        peekTask?.cancel()
        if isPeekingOriginalSub {
            isPeekingOriginalSub = false
            return
        }
        isPeekingOriginalSub = true
        peekTask = Task {
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled else { return }
            isPeekingOriginalSub = false
        }
    }
}
