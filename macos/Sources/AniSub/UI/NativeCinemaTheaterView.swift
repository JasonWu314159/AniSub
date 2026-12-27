import AppKit
import SwiftUI

/// Pure SwiftUI IINA / Apple TV+ style Native Cinema Player driven by HTML parsed from the
/// background 巴哈姆特動畫瘋 WKWebView (title, episode list, timeline, speed, danmaku),
/// displaying lossless delayed video + delayed stereo audio + 0-ms synced Furigana subtitles!
public struct NativeCinemaTheaterView: View {
    @Bindable var state: AniSubState
    @Binding var subOffsetX: CGFloat
    @Binding var subOffsetY: CGFloat

    @State private var isBottomPanelVisible: Bool = false
    @State private var isTopBarVisible: Bool = false
    @State private var isHoveringBottomBar: Bool = false
    @State private var isHoveringTopBar: Bool = false
    @State private var isPositioningSubtitle: Bool = false
    @State private var isPeekingOriginalSub: Bool = false
    @State private var subtitleCoverRect: CGRect = .zero
    @State private var theaterSize: CGSize = .zero
    @State private var bottomHideTask: Task<Void, Never>?
    @State private var topHideTask: Task<Void, Never>?
    @State private var showEpisodeDrawer: Bool = false
    @State private var isScrubbing: Bool = false
    @State private var scrubTargetSeconds: Double = 0

    public init(state: AniSubState, subOffsetX: Binding<CGFloat>, subOffsetY: Binding<CGFloat>) {
        self.state = state
        self._subOffsetX = subOffsetX
        self._subOffsetY = subOffsetY
    }

    private var delayedCurrentSeconds: Double {
        if isScrubbing { return scrubTargetSeconds }
        return max(0, state.telemetry.currentTime - state.lookAheadDelaySeconds)
    }

    private var totalSeconds: Double {
        max(1, state.telemetry.duration)
    }

    public var body: some View {
        let autoRect = computedAutoBlurRect(in: theaterSize)
        let usingAutoTrack = state.visionSyncEnabled && state.autoTrackScreenSubtitleBlur && !isPositioningSubtitle
        // In auto-track mode: use verified OCR box when available; if Japanese speech is active on a tricky
        // bright frame where OCR briefly missed, gracefully fall back to `subtitleCoverRect` so subs stay covered!
        let effectiveBlurRect: CGRect = {
            if usingAutoTrack {
                if let autoRect { return autoRect }
                if state.displayedSubtitle != nil { return subtitleCoverRect }
                return .zero
            }
            return subtitleCoverRect
        }()
        let shouldBlurCover: Bool = {
            guard !state.isTheaterBuffering, !isPeekingOriginalSub else { return false }
            if usingAutoTrack {
                return autoRect != nil || state.displayedSubtitle != nil
            }
            return state.displayedSubtitle != nil || state.keepFrostedCoverAlwaysVisible || isPositioningSubtitle
        }()

        ZStack {
            Color.black.opacity(0.992)
                .zIndex(0)

            // 1. Edge-to-edge lossless GPU IOSurface delayed anime video + seamless live-video GPU Gaussian blur
            DelayedVideoPlayerView(
                pipeline: state.videoDelayPipeline,
                blurCoverRect: effectiveBlurRect,
                isBlurActive: shouldBlurCover,
                scrimOpacity: state.overlayBackgroundOpacity * 0.55
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .zIndex(0.5)

            // 1a. Tiny 1x1pt `.behindWindow` keeper placed strictly inside bgWindow's centered 16:9 rect
            // (accounting for 16:10 MacBook letterboxing!) so macOS WindowServer NEVER marks bgWindow
            // occluded in Full Screen Space when all HUD bars are hidden!
            let keeperPos = occlusionKeeperPoint(in: theaterSize)
            BehindWindowOcclusionKeeperView()
                .frame(width: 2, height: 2)
                .position(x: keeperPos.x, y: keeperPos.y)
                .allowsHitTesting(false)
                .zIndex(0.75)

            // 1b. Pure SwiftUI tap target behind subtitles & HUD
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if !isPositioningSubtitle {
                        state.mainWindow?.toggleFullScreen(nil)
                    }
                }
                .onTapGesture(count: 1) {
                    if showEpisodeDrawer {
                        withAnimation(.easeInOut(duration: 0.2)) { showEpisodeDrawer = false }
                    }
                }
                .zIndex(1)

            // 2. Draggable subtitle overlay — STRICTLY BELOW the Cinema HUD
            // so the bottom control bar is NEVER blocked, while reporting its live frame
            // directly to `DelayedVideoPlayerView` for 0-lag borderless video-color Gaussian blur!
            ZStack(alignment: .bottom) {
                Color.clear
                    .allowsHitTesting(false)
                DraggableSubtitleOverlay(
                    state: state,
                    subOffsetX: $subOffsetX,
                    subOffsetY: $subOffsetY,
                    isPositioningMode: isPositioningSubtitle,
                    isPeekingOriginalSub: $isPeekingOriginalSub,
                    onFrameInTheaterChanged: { newRect in
                        subtitleCoverRect = newRect
                    }
                )
            }
            .zIndex(2)

            // 3. Initial D-second pre-fill buffering ring
            if state.isTheaterBuffering {
                bufferingOverlay
                    .zIndex(3)
            }

            // 4. Region-triggered Native Top & Bottom Cinema HUD (ALWAYS ON TOP of subtitles -> 100% clickable!)
            VStack(spacing: 0) {
                if isPositioningSubtitle {
                    subtitlePositioningBanner
                        .padding(.top, 14)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                } else if isTopBarVisible || isHoveringTopBar || showEpisodeDrawer || state.isTheaterBuffering {
                    nativeTopBar
                        .onHover { hovering in
                            isHoveringTopBar = hovering
                            if hovering {
                                topHideTask?.cancel()
                            } else {
                                scheduleTopBarHide(after: 0.30)
                            }
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                Spacer()

                if !isPositioningSubtitle && !state.isTheaterBuffering && (isBottomPanelVisible || isHoveringBottomBar || isScrubbing) {
                    nativeBottomPlayerBar
                        .padding(.horizontal, 24)
                        .padding(.bottom, 18)
                        .onHover { hovering in
                            isHoveringBottomBar = hovering
                            if hovering {
                                bottomHideTask?.cancel()
                            } else {
                                scheduleBottomPanelHide(after: 0.30)
                            }
                        }
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .zIndex(4)

            // 5. Native Slide-Over Episode Drawer (parsed from 動畫瘋 page HTML!)
            if showEpisodeDrawer {
                HStack {
                    Spacer()
                    episodeDrawerView
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
                .zIndex(5)
            }
        }
        .coordinateSpace(name: "theaterSpace")
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { newSize in
            theaterSize = newSize
        }
        .onContinuousHover(coordinateSpace: .named("theaterSpace")) { phase in
            guard !isPositioningSubtitle else { return }
            switch phase {
            case .active(let location):
                handlePointerHover(at: location)
            case .ended:
                if !isHoveringBottomBar && !isScrubbing {
                    scheduleBottomPanelHide(after: 0.25)
                }
                if !isHoveringTopBar && !showEpisodeDrawer {
                    scheduleTopBarHide(after: 0.25)
                }
            }
        }
        .onExitCommand {
            if isPositioningSubtitle {
                withAnimation(.easeInOut(duration: 0.2)) { isPositioningSubtitle = false }
            } else if showEpisodeDrawer {
                withAnimation(.easeInOut(duration: 0.2)) { showEpisodeDrawer = false }
            }
        }
    }

    // MARK: - Subtitle Positioning Top Pill (hides bottom bar temporarily for unobstructed dragging!)

    private var subtitlePositioningBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                .foregroundStyle(Color.teal)
            Text("直接拖曳下方毛玻璃對準原字幕")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)

            Divider().frame(height: 16).overlay(Color.white.opacity(0.25))

            HStack(spacing: 4) {
                Text("寬")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.7))
                Button {
                    state.frostedCoverWidth = max(240, state.frostedCoverWidth - 30)
                } label: {
                    Text("－")
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                        .contentShape(Rectangle())
                }
                Button {
                    state.frostedCoverWidth = min(820, state.frostedCoverWidth + 30)
                } label: {
                    Text("＋")
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                        .contentShape(Rectangle())
                }
            }
            .font(.system(size: 11, weight: .bold))

            HStack(spacing: 4) {
                Text("高")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.7))
                Button {
                    state.frostedCoverHeight = max(36, state.frostedCoverHeight - 6)
                } label: {
                    Text("－")
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                        .contentShape(Rectangle())
                }
                Button {
                    state.frostedCoverHeight = min(130, state.frostedCoverHeight + 6)
                } label: {
                    Text("＋")
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                        .contentShape(Rectangle())
                }
            }
            .font(.system(size: 11, weight: .bold))

            Button("重設") {
                withAnimation(.spring(response: 0.25)) {
                    subOffsetX = 0
                    subOffsetY = -44
                    state.frostedCoverWidth = 520
                    state.frostedCoverHeight = 52
                    UserDefaults.standard.set(0.0, forKey: "anisub.sub.offsetX")
                    UserDefaults.standard.set(-44.0, forKey: "anisub.sub.offsetY")
                }
            }
            .font(.system(size: 11.5, weight: .medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.14), in: Capsule())

            Button("完成") {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isPositioningSubtitle = false
                }
            }
            .font(.system(size: 12, weight: .bold))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Color.teal, in: Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.teal.opacity(0.65), lineWidth: 1)
                .allowsHitTesting(false)
        )
        .environment(\.colorScheme, .dark)
    }

    // MARK: - Top Native Cinema Header

    private var nativeTopBar: some View {
        HStack(spacing: 12) {
            Button {
                Task { await state.exitDelayedTheaterMode() }
            } label: {
                Label("返回瀏覽頁", systemImage: "chevron.left")
                    .font(.system(size: 12.5, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                Text(state.pageMetadata.title.isEmpty ? "巴哈姆特動畫瘋・原生劇院模式" : state.pageMetadata.title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                HStack(spacing: 8) {
                    Text("\(state.videoQualityMode.shortName) · 超前 \(String(format: "%.1fs", state.lookAheadDelaySeconds))")
                        .foregroundStyle(Color.teal)
                    if state.visionSyncEnabled {
                        let summary: String = {
                            if state.visionRefinedCount > 0 || state.screenFallbackCount > 0 {
                                return "中字輔助 校對\(state.visionRefinedCount)·補漏\(state.screenFallbackCount)"
                            }
                            return "中字輔助：\(state.screenContentStrategy.shortName)"
                        }()
                        Text(summary)
                            .foregroundStyle(Color.mint)
                    }
                    Text("預載 \(state.preloadedSubtitleCount) 句")
                        .foregroundStyle(.white.opacity(0.75))
                    if state.renderedVideoFrames > 0 {
                        Text("影格 \(state.renderedVideoFrames)")
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
                .font(.system(size: 11, weight: .medium).monospacedDigit())
            }

            Spacer()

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
                Toggle("分析畫面原中文字幕輔助顯示", isOn: $state.visionSyncEnabled)
                if state.visionSyncEnabled {
                    Menu("中字輔助策略：\(state.screenContentStrategy.shortName)") {
                        ForEach(ScreenContentStrategy.allCases) { strat in
                            Button {
                                state.screenContentStrategy = strat
                            } label: {
                                HStack {
                                    Text(strat.displayName)
                                    if state.screenContentStrategy == strat { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                    if state.appleZhToJaStatus != .installed {
                        Button("下載離線中→日語言包（免 Key 自動選句補漏）") {
                            state.triggerAppleZhToJaDownload()
                        }
                    }
                }
                Toggle("自動追蹤原字幕位置動態柔焦", isOn: $state.autoTrackScreenSubtitleBlur)
                    .disabled(!state.visionSyncEnabled)
                Divider()
                Button("調整毛玻璃字幕位置與大小") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isHoveringBottomBar = false
                        isHoveringTopBar = false
                        isBottomPanelVisible = false
                        isTopBarVisible = false
                        isPositioningSubtitle = true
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
            } label: {
                Label("あ \(state.furiganaMode.shortName)", systemImage: "character.book.closed.ja")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.14), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            // Native Parsed Episode List button
            if !state.pageMetadata.episodes.isEmpty {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        showEpisodeDrawer.toggle()
                    }
                } label: {
                    Label("集數 (\(state.pageMetadata.episodes.count))", systemImage: "list.number")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(showEpisodeDrawer ? Color.teal.opacity(0.85) : Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Button {
                state.onOpenSettingsWindow?()
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 13))
                    .padding(7)
                    .background(Color.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .help("設定")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 18)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.82), Color.black.opacity(0.0)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    // MARK: - Bottom Native IINA-Style Player Dock

    private var nativeBottomPlayerBar: some View {
        VStack(spacing: 10) {
            // Interactive timeline scrubber synced to background <video>
            HStack(spacing: 10) {
                Text(SubtitleSyncPlayer.formatClock(delayedCurrentSeconds))
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 48, alignment: .trailing)

                Slider(
                    value: Binding(
                        get: { min(totalSeconds, delayedCurrentSeconds) },
                        set: { newVal in
                            isScrubbing = true
                            scrubTargetSeconds = newVal
                        }
                    ),
                    in: 0...totalSeconds
                ) { editing in
                    if !editing && isScrubbing {
                        let target = scrubTargetSeconds
                        isScrubbing = false
                        state.seekTheater(toAbsoluteSeconds: target)
                    }
                }
                .tint(.teal)

                Text(SubtitleSyncPlayer.formatClock(state.telemetry.duration))
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.70))
                    .frame(width: 48, alignment: .leading)
            }

            // Transport, speed, subtitle micro-sync, danmaku, volume, fullscreen
            HStack(spacing: 14) {
                // Playback transport
                HStack(spacing: 12) {
                    Button { state.seekTheater(byDeltaSeconds: -10) } label: {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .help("倒退 10 秒")

                    Button { state.toggleTheaterPause() } label: {
                        Image(systemName: state.isTheaterPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 20, weight: .bold))
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.16), in: Circle())
                            .contentShape(Circle())
                    }
                    .keyboardShortcut(.space, modifiers: [])
                    .help("播放／暫停 (空白鍵)")

                    Button { state.seekTheater(byDeltaSeconds: 10) } label: {
                        Image(systemName: "goforward.10")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .help("快轉 10 秒")
                }

                Divider().frame(height: 18).overlay(Color.white.opacity(0.25))

                // Subtitle sync micro-adjustment (晚 = later / 早 = earlier)
                HStack(spacing: 4) {
                    Text("字幕")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.65))
                    Button {
                        state.subtitleSyncOffsetSeconds = ((state.subtitleSyncOffsetSeconds - 0.2) * 10).rounded() / 10
                    } label: {
                        Text("晚0.2s")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .help("字幕太早出現？點這裡讓字幕晚 0.2 秒")

                    Text(String(format: "%+.1fs", state.subtitleSyncOffsetSeconds))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .frame(width: 40)

                    Button {
                        state.subtitleSyncOffsetSeconds = ((state.subtitleSyncOffsetSeconds + 0.2) * 10).rounded() / 10
                    } label: {
                        Text("早0.2s")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .help("字幕太慢出現？點這裡讓字幕早 0.2 秒")

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isHoveringBottomBar = false
                            isHoveringTopBar = false
                            isBottomPanelVisible = false
                            isTopBarVisible = false
                            isPositioningSubtitle = true
                        }
                    } label: {
                        Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .help("暫時隱藏底部控制列，自由拖曳並微調毛玻璃字幕區位置與大小")
                }

                Spacer()

                // Playback speed picker
                Menu {
                    ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                        Button {
                            state.setTheaterPlaybackRate(rate)
                        } label: {
                            HStack {
                                Text(String(format: "%.2gx", rate))
                                if abs(state.playbackRate - rate) < 0.01 { Image(systemName: "checkmark") }
                            }
                        }
                    }
                } label: {
                    Text(String(format: "%.2gx", state.playbackRate))
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("播放速度")

                // Toggle webpage danmaku cleanly
                Button {
                    state.toggleDanmakuInTheater()
                } label: {
                    Image(systemName: state.pageMetadata.danmakuEnabled ? "captions.bubble.fill" : "captions.bubble")
                        .font(.system(size: 14))
                        .foregroundStyle(state.pageMetadata.danmakuEnabled ? Color.teal : .white.opacity(0.55))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .help("開關動畫瘋彈幕")

                // Volume
                HStack(spacing: 6) {
                    Image(systemName: state.theaterVolume < 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 12))
                        .frame(width: 16)
                    Slider(value: $state.theaterVolume, in: 0...1)
                        .frame(width: 78)
                        .tint(.white)
                }

                // Native App Fullscreen Space
                Button {
                    state.mainWindow?.toggleFullScreen(nil)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .help("切換全螢幕")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                .allowsHitTesting(false)
        )
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .environment(\.colorScheme, .dark)
        .frame(maxWidth: 880)
    }

    // MARK: - Native Slide-Over Episode Drawer (Parsed from Page HTML)

    private var episodeDrawerView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("選擇集數")
                        .font(.headline)
                        .foregroundStyle(.white)
                    if !state.pageMetadata.subtitleInfo.isEmpty {
                        Text(state.pageMetadata.subtitleInfo)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                }
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showEpisodeDrawer = false }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
            }

            Divider().overlay(Color.white.opacity(0.15))

            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 56), spacing: 8)], spacing: 8) {
                    ForEach(state.pageMetadata.episodes) { ep in
                        Button {
                            showEpisodeDrawer = false
                            Task { await state.selectEpisode(ep) }
                        } label: {
                            Text(ep.label)
                                .font(.system(size: 13, weight: ep.isCurrent ? .bold : .medium))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(
                                    ep.isCurrent ? Color.teal : Color.white.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Text("切換集數會暫時回到網頁載入新集數（如有廣告或年齡確認可正常操作），播放後一鍵回到劇院。")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.55))
        }
        .padding(18)
        .frame(width: 280)
        .frame(maxHeight: .infinity)
        .background(.ultraThinMaterial)
        .overlay(alignment: .leading) {
            Rectangle().fill(Color.white.opacity(0.12)).frame(width: 1)
        }
        .environment(\.colorScheme, .dark)
    }

    // MARK: - Buffering Progress Ring

    private var bufferingOverlay: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.16), lineWidth: 6)
                    .frame(width: 74, height: 74)
                Circle()
                    .trim(from: 0, to: state.theaterBufferProgress)
                    .stroke(Color.teal, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 74, height: 74)
                    .animation(.linear(duration: 0.1), value: state.theaterBufferProgress)
                Text("\(Int(state.theaterBufferProgress * 100))%")
                    .font(.system(size: 16, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
            }

            VStack(spacing: 6) {
                Text(String(format: "背景超前預讀中（%.1f 秒・%@）", state.lookAheadDelaySeconds, state.videoQualityMode.shortName))
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("正在緩衝原畫無損畫面、延遲立體聲與 AI 日文平假名字幕")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.72))
                if state.preloadedSubtitleCount > 0 {
                    Text("已超前預載 \(state.preloadedSubtitleCount) 句日文字幕待命")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.teal)
                        .padding(.top, 2)
                }
            }
        }
        .padding(28)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
        .environment(\.colorScheme, .dark)
    }

    // MARK: - Region-Based HUD Visibility (Bottom Panel ONLY when hovering Bottom Control Area!)

    /// Computes a point guaranteed to lie strictly inside `bgWindow`'s centered 16:9 frame
    /// (top-left corner + 14pt inset) across 16:10 MacBooks, 16:9 displays, and ultrawide monitors.
    private func occlusionKeeperPoint(in size: CGSize) -> CGPoint {
        guard size.width > 120, size.height > 120 else {
            return CGPoint(x: max(20, size.width / 2), y: max(20, size.height / 2))
        }
        let maxW = max(640, size.width - 16)
        let maxH = max(360, size.height - 16)
        let fitW = min(maxW, maxH * (16.0 / 9.0))
        let fitH = fitW * (9.0 / 16.0)
        let left = (size.width - fitW) / 2.0
        let top = (size.height - fitH) / 2.0
        return CGPoint(x: left + 14.0, y: top + 14.0)
    }

    /// Converts the Vision normalized [0...1] bottom-left subtitle bounding box from the 16:9 video frame
    /// into exact top-left `theaterSpace` points for optional automatic dynamic blur tracking.
    private func computedAutoBlurRect(in size: CGSize) -> CGRect? {
        guard let normBox = state.activeScreenSubtitleNormalizedBox,
              size.width > 120, size.height > 120 else { return nil }
        let videoAspect: CGFloat = 16.0 / 9.0
        let scaleW = size.width
        let scaleH = size.height
        let dispW: CGFloat
        let dispH: CGFloat
        if scaleW / scaleH > videoAspect {
            dispH = scaleH
            dispW = dispH * videoAspect
        } else {
            dispW = scaleW
            dispH = dispW / videoAspect
        }
        let dispX = (scaleW - dispW) / 2.0
        let dispY = (scaleH - dispH) / 2.0

        // Vision coordinates are full-image bottom-left [0...1] -> convert to top-left view coordinates
        let rawX = dispX + normBox.minX * dispW
        let rawW = normBox.width * dispW
        let rawH = normBox.height * dispH
        let rawYTop = dispY + (1.0 - normBox.maxY) * dispH

        // Strict safety bounds: max height 13.5% of video (~110pt), centered within bottom subtitle band
        let safeW = min(min(dispW * 0.84, 780), max(200, rawW + 32))
        let safeH = min(min(dispH * 0.14, 108), max(40, rawH + 14))
        let safeX = max(dispX + 16, min(dispX + dispW - 16 - safeW, rawX + rawW / 2.0 - safeW / 2.0))
        let safeYTop = max(dispY + dispH * 0.74, min(dispY + dispH - 12 - safeH, rawYTop + rawH / 2.0 - safeH / 2.0))
        return CGRect(x: safeX, y: safeYTop, width: safeW, height: safeH)
    }

    private func handlePointerHover(at location: CGPoint) {
        guard theaterSize.width > 100, theaterSize.height > 100 else { return }

        // Bottom control panel hot-zone matches the exact centered bar footprint (maxWidth 880, bottom ~122pt)
        let panelHalfW = min(theaterSize.width - 48, 880) / 2.0 + 16.0
        let inBottomZone = abs(location.x - theaterSize.width / 2.0) <= panelHalfW &&
            location.y >= max(0, theaterSize.height - 122.0)

        if inBottomZone {
            bottomHideTask?.cancel()
            if !isBottomPanelVisible {
                withAnimation(.easeOut(duration: 0.16)) { isBottomPanelVisible = true }
            }
        } else if isBottomPanelVisible && !isHoveringBottomBar && !isScrubbing {
            scheduleBottomPanelHide(after: 0.25)
        }

        // Top header bar only shows when hovering near the top edge (so middle-screen mouse moves stay 100% clean)
        let inTopZone = location.y <= 74.0
        if inTopZone {
            topHideTask?.cancel()
            if !isTopBarVisible {
                withAnimation(.easeOut(duration: 0.16)) { isTopBarVisible = true }
            }
        } else if isTopBarVisible && !isHoveringTopBar && !showEpisodeDrawer {
            scheduleTopBarHide(after: 0.25)
        }
    }

    private func scheduleBottomPanelHide(after seconds: Double) {
        bottomHideTask?.cancel()
        bottomHideTask = Task {
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            guard !Task.isCancelled else { return }
            if !isHoveringBottomBar && !isScrubbing {
                withAnimation(.easeInOut(duration: 0.22)) {
                    isBottomPanelVisible = false
                }
            }
        }
    }

    private func scheduleTopBarHide(after seconds: Double) {
        topHideTask?.cancel()
        topHideTask = Task {
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            guard !Task.isCancelled else { return }
            if !isHoveringTopBar && !showEpisodeDrawer && !state.isTheaterBuffering {
                withAnimation(.easeInOut(duration: 0.22)) {
                    isTopBarVisible = false
                }
            }
        }
    }
}
