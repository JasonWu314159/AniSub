import AppKit
import AVFoundation
import Foundation
import Observation
import QuartzCore
import SwiftUI
import Translation
import UniformTypeIdentifiers
@preconcurrency import WebKit

public enum AniSubMode: Equatable, Sendable {
    case browsing          // Normal WKWebView for browsing ani.gamer.com.tw, logging in, picking episodes
    case delayedTheater    // Look-ahead background WKWebView + D-second delayed Video, Audio & Pre-loaded Furigana Subtitles!
}

/// Manages the single persistent WKWebView instance so switching between Browse Mode and
/// Background Live Capture Window NEVER reloads the webpage or interrupts Bahamut's video session!
@MainActor
public final class PersistentAnimeWebHost: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {

    public let webView: WKWebView
    public private(set) var liveCaptureWindow: NSWindow?
    private weak var hostMainWindow: NSWindow?
    private weak var browseContainerView: NSView?
    private var popupWindows: [NSWindow] = []
    private var mainWindowObservers: [NSObjectProtocol] = []

    public var onNavigationChange: ((URL?, String?, Bool, Bool, Bool) -> Void)?
    public var onVideoTelemetry: ((WebVideoTelemetry) -> Void)?
    public var onPageMetadata: ((AnimePageMetadata) -> Void)?
    public var onWebPlayerFullscreenChanged: ((Bool) -> Void)?

    public override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsAirPlayForMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        // Intercept webpage HTML5 fullscreen in JS so clicking 動畫瘋's fullscreen button fills this
        // window/Space cleanly WITHOUT jumping to a second macOS Space!
        config.preferences.isElementFullscreenEnabled = false

        let userContent = WKUserContentController()
        let fullscreenPolyfill = WKUserScript(
            source: Self.inWindowFullscreenPolyfillJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        let observerScript = WKUserScript(
            source: Self.videoObserverJS,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        userContent.addUserScript(fullscreenPolyfill)
        userContent.addUserScript(observerScript)
        config.userContentController = userContent

        self.webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1200, height: 720), configuration: config)
        super.init()

        userContent.add(self, name: "aniSubVideo")
        userContent.add(self, name: "aniSubMeta")
        userContent.add(self, name: "aniSubFullscreen")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"

        if let home = URL(string: "https://ani.gamer.com.tw") {
            webView.load(URLRequest(url: home))
        }
    }

    public func load(urlString: String) {
        var trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !trimmed.contains("://") { trimmed = "https://" + trimmed }
        if let url = URL(string: trimmed) {
            webView.load(URLRequest(url: url))
        }
    }

    public func attachToBrowseContainer(_ container: NSView) {
        self.browseContainerView = container
        // Only reparent back if we are not actively using liveCaptureWindow
        guard liveCaptureWindow == nil else { return }

        if webView.superview !== container {
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.autoresizingMask = [.width, .height]
            webView.frame = container.bounds
            container.addSubview(webView)
        }
    }

    /// Always closes the background capture window, removes background viewport-fill CSS,
    /// and restores WKWebView cleanly into the main window.
    public func restoreToBrowseContainer() {
        for obs in mainWindowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        mainWindowObservers.removeAll()

        setBackgroundTheaterFill(false)

        if let bgWin = liveCaptureWindow {
            webView.removeFromSuperview()
            bgWin.orderOut(nil)
            bgWin.close()
            liveCaptureWindow = nil
        }
        hostMainWindow = nil

        if let container = browseContainerView {
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.autoresizingMask = [.width, .height]
            webView.frame = container.bounds
            container.addSubview(webView)
        }
    }

    /// Immediately tears down WKWebView, closes `liveCaptureWindow` and all OAuth popups synchronously
    /// during app quit so zero borderless background windows or audio ever remain on screen!
    public func forceCloseAllWindowsImmediately() {
        for obs in mainWindowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        mainWindowObservers.removeAll()

        webView.stopLoading()
        webView.evaluateJavaScript("document.querySelectorAll('video,audio').forEach(m=>{try{m.pause();m.muted=true;m.src='';}catch(e){}});", completionHandler: nil)
        webView.loadHTMLString("", baseURL: nil)
        webView.removeFromSuperview()

        if let bgWin = liveCaptureWindow {
            bgWin.contentView = nil
            bgWin.orderOut(nil)
            bgWin.close()
            liveCaptureWindow = nil
        }
        for p in popupWindows {
            p.orderOut(nil)
            p.close()
        }
        popupWindows.removeAll()
        hostMainWindow = nil
        browseContainerView = nil
    }

    public func exitWebPlayerFullscreen() {
        webView.evaluateJavaScript("if (document.exitFullscreen) { document.exitFullscreen(); }", completionHandler: nil)
    }

    /// Expands ONLY the anime video player (#ani_video / .video-js) to 100% of the background WKWebView
    /// and hides the webpage's own Video.js control bar so the Native Cinema view receives 100% pure
    /// edge-to-edge anime video (keeping Bahamut's Chinese subs & danmaku, removing all web chrome!).
    public func setBackgroundTheaterFill(_ enabled: Bool) {
        let js = """
        (function() {
            const vids = Array.from(document.querySelectorAll('video'));
            const v = vids.find(x => !x.paused && x.readyState >= 2) || vids.find(x => x.duration > 30) || vids[0];
            const container = v ? (v.closest('.video-js, #ani_video') || v) : document.querySelector('.video-js, #ani_video');
            if (\(enabled ? "true" : "false")) {
                if (container) {
                    container.classList.add('anisub-inwindow-fs', 'anisub-theater-clean');
                }
                document.documentElement.classList.add('anisub-fs-lock');
                document.body?.classList.add('anisub-fs-lock');
            } else {
                document.querySelectorAll('.anisub-theater-clean').forEach(el => {
                    el.classList.remove('anisub-inwindow-fs', 'anisub-theater-clean');
                });
                document.documentElement.classList.remove('anisub-fs-lock');
                document.body?.classList.remove('anisub-fs-lock');
            }
            window.dispatchEvent(new Event('resize'));
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    /// Moves the active playing WKWebView into an INDEPENDENT borderless backing NSWindow
    /// strictly behind `mainWindow` (NOT addChildWindow — prevents ScreenCaptureKit from compositing
    /// mainWindow into a hall-of-mirrors!), and automatically sends it behind all apps when deactivated!
    public func moveToBackgroundCaptureWindow(behind mainWindow: NSWindow?) -> (windowID: CGWindowID, size: CGSize) {
        self.hostMainWindow = mainWindow

        // Use clean 16:9 dimensions that fit strictly inside mainWindow
        let targetRect: NSRect
        if let mainWindow {
            let contentScreenRect = mainWindow.convertToScreen(mainWindow.contentLayoutRect)
            let maxW = max(640, contentScreenRect.width - 16)
            let maxH = max(360, contentScreenRect.height - 16)
            // Keep clean 16:9 aspect ratio inside mainWindow so zero edges ever peek out
            let fitW = min(maxW, maxH * (16.0 / 9.0))
            let fitH = fitW * (9.0 / 16.0)
            targetRect = NSRect(
                x: contentScreenRect.midX - fitW / 2.0,
                y: contentScreenRect.midY - fitH / 2.0,
                width: fitW.rounded(),
                height: fitH.rounded()
            )
        } else {
            targetRect = NSRect(x: 100, y: 100, width: 1280, height: 720)
        }

        let bgWindow: NSWindow
        if let existing = liveCaptureWindow {
            bgWindow = existing
            bgWindow.setFrame(targetRect, display: true)
        } else {
            let win = NSWindow(
                contentRect: targetRect,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.canHide = true
            win.backgroundColor = .black
            win.hasShadow = false
            win.ignoresMouseEvents = true
            // Keep strictly BELOW normal windows (level = normal - 1) while allowing it to live inside
            // the active Full Screen Space (.fullScreenAuxiliary) so WebKit NEVER suspends/blacks out <video>!
            win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.normalWindow)) - 1)
            win.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .transient]
            bgWindow = win
            self.liveCaptureWindow = win
        }

        if let mainWindow {
            mainWindow.isOpaque = false
            mainWindow.backgroundColor = .clear
        }

        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.width, .height]
        webView.frame = NSRect(origin: .zero, size: targetRect.size)
        bgWindow.contentView = webView

        if let mainWindow {
            bgWindow.order(.below, relativeTo: mainWindow.windowNumber)
            mainWindow.makeKeyAndOrderFront(nil)
        } else {
            bgWindow.orderBack(nil)
        }

        for obs in mainWindowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        mainWindowObservers.removeAll()

        if let mainWindow {
            let moveObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification,
                object: mainWindow,
                queue: .main
            ) { [weak self, weak mainWindow] _ in
                Task { @MainActor in self?.syncBackgroundWindowFrame(behind: mainWindow) }
            }
            let resizeObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification,
                object: mainWindow,
                queue: .main
            ) { [weak self, weak mainWindow] _ in
                Task { @MainActor in self?.syncBackgroundWindowFrame(behind: mainWindow) }
            }
            // When Stage Manager switches to Finder/other apps, push bgWindow to the very back so it never peeks!
            let resignObs = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: NSApp,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.liveCaptureWindow?.orderBack(nil) }
            }
            let activeObs = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: NSApp,
                queue: .main
            ) { [weak self, weak mainWindow] _ in
                Task { @MainActor in self?.syncBackgroundWindowFrame(behind: mainWindow) }
            }
            let enterFSObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didEnterFullScreenNotification,
                object: mainWindow,
                queue: .main
            ) { [weak self, weak mainWindow] _ in
                Task { @MainActor in self?.syncBackgroundWindowFrame(behind: mainWindow) }
            }
            let exitFSObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didExitFullScreenNotification,
                object: mainWindow,
                queue: .main
            ) { [weak self, weak mainWindow] _ in
                Task { @MainActor in self?.syncBackgroundWindowFrame(behind: mainWindow) }
            }
            mainWindowObservers = [moveObs, resizeObs, resignObs, activeObs, enterFSObs, exitFSObs]
        }

        return (CGWindowID(bgWindow.windowNumber), targetRect.size)
    }

    public func syncBackgroundWindowFrame(behind mainWindow: NSWindow?) {
        guard let bgWindow = liveCaptureWindow, let mainWindow else { return }
        mainWindow.isOpaque = false
        mainWindow.backgroundColor = .clear
        let contentScreenRect = mainWindow.convertToScreen(mainWindow.contentLayoutRect)
        let maxW = max(640, contentScreenRect.width - 16)
        let maxH = max(360, contentScreenRect.height - 16)
        let fitW = min(maxW, maxH * (16.0 / 9.0))
        let fitH = fitW * (9.0 / 16.0)
        let targetRect = NSRect(
            x: contentScreenRect.midX - fitW / 2.0,
            y: contentScreenRect.midY - fitH / 2.0,
            width: fitW.rounded(),
            height: fitH.rounded()
        )
        bgWindow.setFrame(targetRect, display: false)
        if mainWindow.styleMask.contains(.fullScreen) {
            bgWindow.orderBack(nil)
        } else {
            bgWindow.order(.below, relativeTo: mainWindow.windowNumber)
        }
    }

    /// Queries the exact current player box bounding rect inside WKWebView right after layout settles.
    public func measurePlayerBoundingRect() async -> CGRect? {
        let js = """
        (function() {
            const vids = Array.from(document.querySelectorAll('video'));
            const v = vids.find(x => !x.paused && x.readyState >= 2) || vids.find(x => x.duration > 30) || vids[0];
            if (!v) return null;
            const container = v.closest('.video-js, #ani_video') || v;
            container.scrollIntoView({ block: 'nearest', inline: 'nearest' });
            const r = container.getBoundingClientRect();
            return { x: Math.max(0, r.left), y: Math.max(0, r.top), w: Math.max(0, r.width), h: Math.max(0, r.height) };
        })();
        """
        guard let result = try? await webView.evaluateJavaScript(js) as? [String: Any],
              let x = result["x"] as? Double,
              let y = result["y"] as? Double,
              let w = result["w"] as? Double,
              let h = result["h"] as? Double,
              w >= 240, h >= 135 else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    // Remote JS controls for the Native SwiftUI Cinema HUD
    public func setVideoPaused(_ paused: Bool) {
        let js = """
        (function() {
            const vids = Array.from(document.querySelectorAll('video'));
            const v = vids.find(x => x.duration > 30) || vids[0];
            if (!v) return;
            if (\(paused ? "true" : "false")) { v.pause(); } else { v.play().catch(()=>{}); }
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    public func seekVideo(byDeltaSeconds delta: Double) {
        let js = """
        (function() {
            const vids = Array.from(document.querySelectorAll('video'));
            const v = vids.find(x => x.duration > 30) || vids[0];
            if (!v || !Number.isFinite(v.currentTime)) return;
            v.currentTime = Math.max(0, Math.min(v.duration || 99999, v.currentTime + (\(delta))));
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    public func seekVideo(toAbsoluteSeconds target: Double) {
        let js = """
        (function() {
            const vids = Array.from(document.querySelectorAll('video'));
            const v = vids.find(x => x.duration > 30) || vids[0];
            if (!v) return;
            v.currentTime = Math.max(0, Math.min(v.duration || 99999, \(target)));
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    public func setPlaybackRate(_ rate: Double) {
        let js = """
        (function() {
            const vids = Array.from(document.querySelectorAll('video'));
            const v = vids.find(x => x.duration > 30) || vids[0];
            if (v) v.playbackRate = \(rate);
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    public func toggleWebDanmaku() {
        let js = """
        (function() {
            const btn = document.querySelector('.vjs-danmu-button, .danmu-switch, [title*="彈幕"], button[aria-label*="彈幕"]');
            if (btn) btn.click();
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - WKNavigationDelegate / WKUIDelegate / WKScriptMessageHandler

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { notify() }
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { notify() }
    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { notify() }

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let host = navigationAction.request.url?.host?.lowercased() ?? ""
        let isAuthPopup = host.contains("apple.com") ||
            host.contains("google.com") ||
            host.contains("facebook.com") ||
            host.contains("line.me") ||
            host.contains("gamer.com.tw") && (navigationAction.request.url?.absoluteString.contains("login") == true || navigationAction.request.url?.absoluteString.contains("auth") == true || navigationAction.request.url?.absoluteString.contains("oauth") == true)

        // Open a real child WKWebView popup window for OAuth / Apple ID sign-in so window.opener works!
        if isAuthPopup || windowFeatures.width != nil || windowFeatures.height != nil {
            let w = max(460, CGFloat(windowFeatures.width?.doubleValue ?? 540))
            let h = max(560, CGFloat(windowFeatures.height?.doubleValue ?? 680))

            let popupWebView = WKWebView(frame: NSRect(x: 0, y: 0, width: w, height: h), configuration: configuration)
            popupWebView.uiDelegate = self
            popupWebView.navigationDelegate = self
            popupWebView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"

            let popupWin = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            popupWin.title = "帳號登入驗證"
            popupWin.contentView = popupWebView
            popupWin.center()
            popupWin.isReleasedWhenClosed = false
            popupWin.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            popupWindows.append(popupWin)
            return popupWebView
        }

        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }

    public func webViewDidClose(_ webView: WKWebView) {
        if let idx = popupWindows.firstIndex(where: { $0.contentView === webView }) {
            let win = popupWindows.remove(at: idx)
            win.close()
        }
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = "網頁訊息"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
        completionHandler()
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = "請確認"
        alert.informativeText = message
        alert.addButton(withTitle: "確定")
        alert.addButton(withTitle: "取消")
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }

    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame else { return }

        if message.name == "aniSubFullscreen" {
            let active = (message.body as? Bool) ?? false
            onWebPlayerFullscreenChanged?(active)
            return
        }

        if message.name == "aniSubMeta", let dict = message.body as? [String: Any] {
            let title = (dict["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let subtitleInfo = (dict["subtitleInfo"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let danmakuOn = (dict["danmakuEnabled"] as? Bool) ?? true
            let rawEps = dict["episodes"] as? [[String: Any]] ?? []
            let eps: [AnimeEpisodeItem] = rawEps.compactMap { item in
                guard let label = item["label"] as? String,
                      let href = item["href"] as? String,
                      !label.isEmpty, !href.isEmpty else { return nil }
                let isCurrent = item["isCurrent"] as? Bool ?? false
                return AnimeEpisodeItem(id: href, label: label, urlString: href, isCurrent: isCurrent)
            }
            onPageMetadata?(AnimePageMetadata(
                title: title,
                subtitleInfo: subtitleInfo,
                episodes: eps,
                danmakuEnabled: danmakuOn
            ))
            return
        }

        guard message.name == "aniSubVideo",
              let dict = message.body as? [String: Any] else { return }
        let rx = dict["rectX"] as? Double ?? 0
        let ry = dict["rectY"] as? Double ?? 0
        let rw = dict["rectW"] as? Double ?? 0
        let rh = dict["rectH"] as? Double ?? 0

        let info = WebVideoTelemetry(
            hasVideo: dict["hasVideo"] as? Bool ?? false,
            isPlaying: dict["isPlaying"] as? Bool ?? false,
            currentTime: dict["currentTime"] as? Double ?? 0,
            duration: dict["duration"] as? Double ?? 0,
            bufferedAhead: dict["bufferedAhead"] as? Double ?? 0,
            playbackRate: dict["playbackRate"] as? Double ?? 1.0,
            videoRect: CGRect(x: rx, y: ry, width: rw, height: rh)
        )
        onVideoTelemetry?(info)
    }

    private func notify() {
        onNavigationChange?(webView.url, webView.title, webView.canGoBack, webView.canGoForward, webView.isLoading)
    }

    /// Intercepts webpage HTML5 fullscreen (e.g. clicking 動畫瘋 player's [ ] fullscreen button)
    /// so the video expands edge-to-edge inside THIS window/Space instead of jumping to a second macOS Space!
    private static let inWindowFullscreenPolyfillJS = """
    (function() {
        if (window.__aniSubFSPolyfill) return;
        window.__aniSubFSPolyfill = true;

        const style = document.createElement('style');
        style.textContent = `
            .anisub-inwindow-fs {
                position: fixed !important;
                top: 0 !important;
                left: 0 !important;
                right: 0 !important;
                bottom: 0 !important;
                width: 100vw !important;
                height: 100vh !important;
                max-width: none !important;
                max-height: none !important;
                margin: 0 !important;
                padding: 0 !important;
                z-index: 2147483640 !important;
                background: #000 !important;
            }
            .anisub-inwindow-fs video {
                width: 100% !important;
                height: 100% !important;
                object-fit: contain !important;
            }
            .anisub-theater-clean .vjs-control-bar,
            .anisub-theater-clean .vjs-big-play-button,
            .anisub-theater-clean .vjs-loading-spinner {
                opacity: 0 !important;
                pointer-events: none !important;
            }
            html.anisub-fs-lock, body.anisub-fs-lock {
                overflow: hidden !important;
            }
        `;
        (document.head || document.documentElement).appendChild(style);

        let fsElement = null;

        function notifyNative(active) {
            try { window.webkit.messageHandlers.aniSubFullscreen.postMessage(Boolean(active)); } catch (e) {}
        }

        function fireFSChange(target) {
            const ev1 = new Event('fullscreenchange', { bubbles: true });
            const ev2 = new Event('webkitfullscreenchange', { bubbles: true });
            (target || document).dispatchEvent(ev1);
            (target || document).dispatchEvent(ev2);
            document.dispatchEvent(new Event('fullscreenchange'));
            document.dispatchEvent(new Event('webkitfullscreenchange'));
            window.dispatchEvent(new Event('resize'));
        }

        function enterFS(el) {
            if (!el) return Promise.resolve();
            if (fsElement && fsElement !== el) {
                fsElement.classList.remove('anisub-inwindow-fs');
            }
            // Prefer the full player wrapper (so 動畫瘋's controls, danmaku, and Chinese subs stay visible!)
            const target = el.closest?.('.video-js, #ani_video') || el;
            fsElement = target;
            fsElement.classList.add('anisub-inwindow-fs');
            document.documentElement.classList.add('anisub-fs-lock');
            document.body?.classList.add('anisub-fs-lock');
            notifyNative(true);
            fireFSChange(fsElement);
            return Promise.resolve();
        }

        function exitFS() {
            if (!fsElement) return Promise.resolve();
            const prev = fsElement;
            fsElement.classList.remove('anisub-inwindow-fs');
            fsElement = null;
            document.documentElement.classList.remove('anisub-fs-lock');
            document.body?.classList.remove('anisub-fs-lock');
            notifyNative(false);
            fireFSChange(prev);
            return Promise.resolve();
        }

        const defineProp = (obj, prop, getter) => {
            try { Object.defineProperty(obj, prop, { configurable: true, get: getter }); } catch (e) {}
        };
        defineProp(Document.prototype, 'fullscreenEnabled', () => true);
        defineProp(Document.prototype, 'webkitFullscreenEnabled', () => true);
        defineProp(Document.prototype, 'fullscreenElement', () => fsElement);
        defineProp(Document.prototype, 'webkitFullscreenElement', () => fsElement);
        defineProp(Document.prototype, 'webkitCurrentFullScreenElement', () => fsElement);

        Element.prototype.requestFullscreen = function() { return enterFS(this); };
        Element.prototype.webkitRequestFullscreen = function() { return enterFS(this); };
        Element.prototype.webkitRequestFullScreen = function() { return enterFS(this); };
        HTMLVideoElement.prototype.webkitEnterFullscreen = function() { return enterFS(this); };
        HTMLVideoElement.prototype.webkitEnterFullScreen = function() { return enterFS(this); };

        Document.prototype.exitFullscreen = exitFS;
        Document.prototype.webkitExitFullscreen = exitFS;
        Document.prototype.webkitCancelFullScreen = exitFS;

        window.addEventListener('keydown', (e) => {
            if (e.key === 'Escape' && fsElement) {
                exitFS();
            }
        }, true);
    })();
    """

    private static let videoObserverJS = """
    (function() {
        if (window.__aniSubHooked) return;
        window.__aniSubHooked = true;
        function pickVideo() {
            const vids = Array.from(document.querySelectorAll('video'));
            if (!vids.length) return null;
            return vids.find(v => !v.paused && v.readyState >= 2)
                || vids.find(v => v.duration > 30)
                || vids[0];
        }
        function pickPlayerContainer(v) {
            // Capture the player box (.video-js / #ani_video) so Anime Crazy's built-in Chinese subs & danmaku stay intact!
            const container = v.closest('.video-js, #ani_video, .vjs-tech')?.parentElement?.closest('.video-js, #ani_video')
                || v.closest('.video-js, #ani_video')
                || v;
            return container.getBoundingClientRect();
        }
        function report() {
            try {
                const v = pickVideo();
                if (!v) {
                    window.webkit.messageHandlers.aniSubVideo.postMessage({ hasVideo: false });
                    return;
                }
                const ct = Number.isFinite(v.currentTime) ? v.currentTime : 0;
                const dur = Number.isFinite(v.duration) ? v.duration : 0;
                let buf = 0;
                if (v.buffered && v.buffered.length > 0) {
                    for (let i = 0; i < v.buffered.length; i++) {
                        const s = v.buffered.start(i), e = v.buffered.end(i);
                        if (ct >= s - 0.5 && ct <= e + 0.5) { buf = Math.max(0, e - ct); break; }
                    }
                }
                const r = pickPlayerContainer(v);
                window.webkit.messageHandlers.aniSubVideo.postMessage({
                    hasVideo: true,
                    isPlaying: !v.paused && !v.ended && v.readyState >= 2,
                    currentTime: ct,
                    duration: dur,
                    bufferedAhead: buf,
                    playbackRate: v.playbackRate || 1.0,
                    rectX: Math.max(0, r.left),
                    rectY: Math.max(0, r.top),
                    rectW: Math.max(0, r.width),
                    rectH: Math.max(0, r.height)
                });
            } catch (e) {}
        }
        function reportMeta() {
            try {
                const titleEl = document.querySelector('.anime_name h1, h1');
                const title = titleEl ? titleEl.textContent.trim() : (document.title || '');
                const infoEl = document.querySelector('.anime_info_detail p, .uploadtime');
                const subtitleInfo = infoEl ? infoEl.textContent.trim() : '';
                const epLinks = Array.from(document.querySelectorAll('section.season ul li a, .season ul li a'));
                const episodes = epLinks.map(a => {
                    const li = a.closest('li');
                    const isCurrent = Boolean(
                        li?.classList.contains('playing') ||
                        a.classList.contains('playing') ||
                        a.href === window.location.href
                    );
                    return {
                        label: (a.textContent || '').trim(),
                        href: a.href || '',
                        isCurrent: isCurrent
                    };
                }).filter(x => x.label && x.href);
                const danmuBtn = document.querySelector('.vjs-danmu-button');
                const danmakuEnabled = danmuBtn ? !danmuBtn.classList.contains('vjs-danmu-off') : true;
                window.webkit.messageHandlers.aniSubMeta.postMessage({
                    title, subtitleInfo, episodes, danmakuEnabled
                });
            } catch (e) {}
        }
        setInterval(report, 150);
        setInterval(reportMeta, 1200);
        setTimeout(reportMeta, 400);
        document.addEventListener('play', report, true);
        document.addEventListener('pause', report, true);
        document.addEventListener('seeked', report, true);
    })();
    """
}

/// Central coordinator for AniSub: manages Look-Ahead Background Playback + Delayed Video/Audio/Subtitles!
@MainActor
@Observable
public final class AniSubState {

    // MARK: - Core Subsystems
    public let webHost = PersistentAnimeWebHost()
    public let audioDelayEngine = AudioDelayEngine()
    public let videoDelayPipeline = VideoDelayPipeline()
    public let timedSubtitleQueue = TimedSubtitleQueue()
    public let screenSubtitleAnalyzer = ScreenSubtitleAnalyzer()
    public let visionRefiner = VisionGuidedSubtitleRefiner()
    public let syncPlayer = SubtitleSyncPlayer()
    public let translationService = TranslationService()

    // MARK: - Live UI State
    public var mode: AniSubMode = .browsing
    public var isStartingSync: Bool = false
    public var isTheaterBuffering: Bool = false
    public var theaterBufferProgress: Double = 0.0   // 0.0 ... 1.0
    public var isTheaterPaused: Bool = false
    public var isWebPlayerFullscreen: Bool = false   // True when webpage's [ ] fullscreen button is toggled (stays in SAME Space!)
    public var isLiveCaptionsActiveInBrowse: Bool = false
    public var needsScreenRecordingPermission: Bool = false
    public var capturedVideoFrames: Int = 0
    public var renderedVideoFrames: Int = 0

    public var statusMessage: String = "請先在動畫瘋點選一集開始播放，再按上方「啟動超前同步影院」"
    public var lastErrorMessage: String?
    public var audioLevel: Float = 0.0
    public var telemetry: WebVideoTelemetry = .none
    public var pageMetadata: AnimePageMetadata = .empty
    public var playbackRate: Double = 1.0

    /// Currently displayed single-line subtitle (nil when silent -> automatically hidden!)
    public var displayedSubtitle: SubtitleLine?
    public var preloadedSubtitleCount: Int = 0
    public var transcriptHistory: [SubtitleLine] = []

    /// Live look-ahead Vision OCR state
    public var lastScreenOCRText: String = ""
    public var visionRefinedCount: Int = 0
    public var activeScreenSubtitleNormalizedBox: CGRect?
    public var appleIntelligenceAvailable: Bool = false
    public var appleIntelligenceStatusText: String = ""

    /// Browser bar state
    public var currentURLString: String = "https://ani.gamer.com.tw"
    public var canGoBack: Bool = false
    public var canGoForward: Bool = false
    public var isLoadingPage: Bool = false

    public var appleTranslationStatus: TranslationService.AvailabilityInfo = .downloadable
    public var translationTaskConfig: TranslationSession.Configuration?
    public var appleZhToJaStatus: TranslationService.AvailabilityInfo = .downloadable
    public var zhToJaTranslationTaskConfig: TranslationSession.Configuration?
    public var screenFallbackCount: Int = 0

    public weak var mainWindow: NSWindow? {
        didSet {
            guard mainWindow !== oldValue else { return }
            if let obs = mainWindowCloseObserver {
                NotificationCenter.default.removeObserver(obs)
                mainWindowCloseObserver = nil
            }
            if let win = mainWindow {
                mainWindowCloseObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.willCloseNotification,
                    object: win,
                    queue: .main
                ) { [weak self] _ in
                    // Closing the main window via the red X button immediately cleans up bgWindow & terminates AniSub!
                    Task { @MainActor in
                        self?.forceShutdownImmediately()
                        NSApp.terminate(nil)
                    }
                }
            }
        }
    }
    private var mainWindowCloseObserver: NSObjectProtocol?
    public var onOpenSettingsWindow: (() -> Void)?

    // MARK: - Persisted Settings
    private let defaults = UserDefaults.standard

    /// How many seconds the background WKWebView runs AHEAD of what the user sees/hears!
    public var lookAheadDelaySeconds: Double {
        didSet {
            defaults.set(lookAheadDelaySeconds, forKey: Keys.lookAheadDelay)
            audioDelayEngine.setDelaySeconds(lookAheadDelaySeconds)
        }
    }

    /// Fine-tune subtitle timing relative to delayed video/audio (-1.5s ... +1.5s)
    public var subtitleSyncOffsetSeconds: Double {
        didSet {
            defaults.set(subtitleSyncOffsetSeconds, forKey: Keys.subtitleOffset)
            // Allow immediate backward/forward jump when the user explicitly clicks 晚0.2s / 早0.2s
            lastMonotonicSubtitleClock = 0
        }
    }

    public var cropVideoToPlayerBox: Bool {
        didSet { defaults.set(cropVideoToPlayerBox, forKey: Keys.cropVideo) }
    }

    public var videoQualityMode: VideoQualityMode {
        didSet { defaults.set(videoQualityMode.rawValue, forKey: Keys.videoQuality) }
    }

    public var theaterVolume: Double {
        didSet {
            defaults.set(theaterVolume, forKey: Keys.theaterVolume)
            audioDelayEngine.setVolume(Float(theaterVolume))
        }
    }

    public var asrEngine: ASREngineKind {
        didSet { defaults.set(asrEngine.rawValue, forKey: Keys.asrEngine) }
    }

    public var furiganaMode: FuriganaDisplayMode {
        didSet { defaults.set(furiganaMode.rawValue, forKey: Keys.furiganaMode) }
    }

    public var showRomaji: Bool {
        didSet { defaults.set(showRomaji, forKey: Keys.showRomaji) }
    }

    public var annotateKatakana: Bool {
        didSet {
            defaults.set(annotateKatakana, forKey: Keys.annotateKatakana)
            timedSubtitleQueue.reanalyzeFurigana(annotateKatakana: annotateKatakana)
            syncPlayer.reanalyzeFurigana(annotateKatakana: annotateKatakana)
        }
    }

    public var bilingualEnabled: Bool {
        didSet { defaults.set(bilingualEnabled, forKey: Keys.bilingualEnabled) }
    }

    public var translationProvider: TranslationProviderKind {
        didSet { defaults.set(translationProvider.rawValue, forKey: Keys.translationProvider) }
    }

    public var overlayTheme: OverlayTheme {
        didSet { defaults.set(overlayTheme.rawValue, forKey: Keys.overlayTheme) }
    }

    public var overlayFontSize: Double {
        didSet { defaults.set(overlayFontSize, forKey: Keys.overlayFontSize) }
    }

    public var overlayBackgroundOpacity: Double {
        didSet { defaults.set(overlayBackgroundOpacity, forKey: Keys.overlayBgOpacity) }
    }

    public var frostedCoverWidth: Double {
        didSet { defaults.set(frostedCoverWidth, forKey: Keys.frostedCoverWidth) }
    }

    public var frostedCoverHeight: Double {
        didSet { defaults.set(frostedCoverHeight, forKey: Keys.frostedCoverHeight) }
    }

    /// Keeps the frosted glass cover continuously visible in Theater Mode to blur out hardcoded Chinese subtitles!
    public var keepFrostedCoverAlwaysVisible: Bool {
        didSet { defaults.set(keepFrostedCoverAlwaysVisible, forKey: Keys.keepFrostedCover) }
    }

    /// Analyze on-screen Chinese subtitles via Apple Vision OCR on look-ahead video frames for frame-exact
    /// timing, automatic cue splitting, and optional AI refinement!
    public var visionSyncEnabled: Bool {
        didSet {
            defaults.set(visionSyncEnabled, forKey: Keys.visionSyncEnabled)
            screenSubtitleAnalyzer.setEnabled(visionSyncEnabled)
            if !visionSyncEnabled {
                activeScreenSubtitleNormalizedBox = nil
                lastScreenOCRText = ""
            }
        }
    }

    public var subtitleRefinementMode: SubtitleRefinementMode {
        didSet { defaults.set(subtitleRefinementMode.rawValue, forKey: Keys.refinementMode) }
    }

    /// How the on-screen Chinese subtitle helps decide which Japanese content to show
    public var screenContentStrategy: ScreenContentStrategy {
        didSet { defaults.set(screenContentStrategy.rawValue, forKey: Keys.screenContentStrategy) }
    }

    /// Automatically tracks & fades the borderless blur cloud to match the detected on-screen Chinese subtitle box
    public var autoTrackScreenSubtitleBlur: Bool {
        didSet {
            defaults.set(autoTrackScreenSubtitleBlur, forKey: Keys.autoTrackScreenBlur)
            if !autoTrackScreenSubtitleBlur {
                activeScreenSubtitleNormalizedBox = nil
            }
        }
    }

    // Whisper & Cloud settings
    public var localWhisperMode: LocalWhisperMode {
        didSet { defaults.set(localWhisperMode.rawValue, forKey: Keys.whisperMode) }
    }
    public var whisperCLIPath: String {
        didSet { defaults.set(whisperCLIPath, forKey: Keys.whisperCLI) }
    }
    public var whisperModelPath: String {
        didSet { defaults.set(whisperModelPath, forKey: Keys.whisperModel) }
    }
    public var whisperServerURL: String {
        didSet { defaults.set(whisperServerURL, forKey: Keys.whisperServer) }
    }
    public var cloudProvider: CloudProviderKind {
        didSet { defaults.set(cloudProvider.rawValue, forKey: Keys.cloudProvider) }
    }
    public var geminiAPIKey: String {
        didSet { KeychainHelper.save(geminiAPIKey, account: "gemini_api_key") }
    }
    public var openAIAPIKey: String {
        didSet { KeychainHelper.save(openAIAPIKey, account: "openai_api_key") }
    }
    public var geminiModel: String {
        didSet { defaults.set(geminiModel, forKey: Keys.geminiModel) }
    }
    public var openAIModel: String {
        didSet { defaults.set(openAIModel, forKey: Keys.openAIModel) }
    }
    public var cloudBaseURL: String {
        didSet { defaults.set(cloudBaseURL, forKey: Keys.cloudBaseURL) }
    }

    // MARK: - Internal Playback Sync Clock
    private struct ActiveScreenCue {
        let id: UUID
        var startTime: TimeInterval
        var endTime: TimeInterval?
        var text: String
        var referenceJapanese: String?
        var normalizedBox: CGRect?
    }

    private var transcriptionEngine: (any TranscriptionEngine)?
    private var renderTimer: DispatchSourceTimer?
    private var activeStreamingUtteranceID: UUID?
    private var activeStreamingUtteranceStart: TimeInterval = 0
    private var activeStreamingLastText: String = ""
    private var lastRawStreamingEventText: String = ""
    private var sealedStreamingRawPrefix: String = ""
    private var activeScreenCue: ActiveScreenCue?
    private var recentScreenCues: [ActiveScreenCue] = []
    private var pendingRefinementTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingFallbackTasks: [UUID: Task<Void, Never>] = [:]
    private var refinedFingerprints: [UUID: String] = [:]
    private var lastLevelUpdate: Date = .distantPast

    private var syncSessionStartWallTime: TimeInterval = 0
    private var pauseStartWallTime: TimeInterval?
    private var accumulatedPauseDuration: TimeInterval = 0
    private var smoothedAudioDelay: Double = 0
    private var lastMonotonicSubtitleClock: TimeInterval = 0
    private var browseAutoHideTask: Task<Void, Never>?
    private var activityToken: NSObjectProtocol?
    private var savedWindowFrame: NSRect?
    private var savedWindowStyleMask: NSWindow.StyleMask?

    public var activeCloudAPIKey: String {
        cloudProvider == .gemini ? geminiAPIKey : openAIAPIKey
    }

    public var activeCloudModel: String {
        cloudProvider == .gemini ? geminiModel : openAIModel
    }

    // MARK: - Init

    public init() {
        let d = UserDefaults.standard
        self.lookAheadDelaySeconds = d.object(forKey: Keys.lookAheadDelay) as? Double ?? 3.5
        self.subtitleSyncOffsetSeconds = d.object(forKey: Keys.subtitleOffset) as? Double ?? 0.0
        self.cropVideoToPlayerBox = d.object(forKey: Keys.cropVideo) as? Bool ?? true
        self.videoQualityMode = VideoQualityMode(rawValue: d.string(forKey: Keys.videoQuality) ?? "") ?? .losslessRaw
        self.theaterVolume = d.object(forKey: Keys.theaterVolume) as? Double ?? 1.0

        self.asrEngine = ASREngineKind(rawValue: d.string(forKey: Keys.asrEngine) ?? "") ?? .appleSpeechAnalyzer
        self.furiganaMode = FuriganaDisplayMode(rawValue: d.string(forKey: Keys.furiganaMode) ?? "") ?? .rubyAbove
        self.showRomaji = d.bool(forKey: Keys.showRomaji)
        self.annotateKatakana = d.bool(forKey: Keys.annotateKatakana)
        self.bilingualEnabled = d.object(forKey: Keys.bilingualEnabled) as? Bool ?? false
        self.translationProvider = TranslationProviderKind(rawValue: d.string(forKey: Keys.translationProvider) ?? "") ?? .appleNative

        // One-time seamless borderless Gaussian-blur cover defaults upgrade
        if d.integer(forKey: "anisub.coverSchema") < 3 {
            d.set(520.0, forKey: Keys.frostedCoverWidth)
            d.set(52.0, forKey: Keys.frostedCoverHeight)
            d.set(0.25, forKey: Keys.overlayBgOpacity)
            d.set(3, forKey: "anisub.coverSchema")
        }

        self.overlayTheme = OverlayTheme(rawValue: d.string(forKey: Keys.overlayTheme) ?? "") ?? .cinemaGold
        self.overlayFontSize = d.object(forKey: Keys.overlayFontSize) as? Double ?? 24.0
        self.overlayBackgroundOpacity = d.object(forKey: Keys.overlayBgOpacity) as? Double ?? 0.25
        self.frostedCoverWidth = d.object(forKey: Keys.frostedCoverWidth) as? Double ?? 520.0
        self.frostedCoverHeight = d.object(forKey: Keys.frostedCoverHeight) as? Double ?? 52.0
        self.keepFrostedCoverAlwaysVisible = d.object(forKey: Keys.keepFrostedCover) as? Bool ?? true
        self.visionSyncEnabled = d.object(forKey: Keys.visionSyncEnabled) as? Bool ?? true
        self.subtitleRefinementMode = SubtitleRefinementMode(rawValue: d.string(forKey: Keys.refinementMode) ?? "") ?? .auto
        self.screenContentStrategy = ScreenContentStrategy(rawValue: d.string(forKey: Keys.screenContentStrategy) ?? "") ?? .smartFusion
        self.autoTrackScreenSubtitleBlur = d.object(forKey: Keys.autoTrackScreenBlur) as? Bool ?? false

        let aiStatus = VisionGuidedSubtitleRefiner.appleIntelligenceStatus()
        self.appleIntelligenceAvailable = aiStatus.available
        self.appleIntelligenceStatusText = aiStatus.description

        self.localWhisperMode = LocalWhisperMode(rawValue: d.string(forKey: Keys.whisperMode) ?? "") ?? .cli
        self.whisperCLIPath = d.string(forKey: Keys.whisperCLI) ?? (LocalWhisperEngine.detectWhisperCLIPath() ?? "")
        self.whisperModelPath = d.string(forKey: Keys.whisperModel) ?? (LocalWhisperEngine.detectWhisperModels().first ?? "")
        self.whisperServerURL = d.string(forKey: Keys.whisperServer) ?? "http://127.0.0.1:8080/v1/audio/transcriptions"
        self.cloudProvider = CloudProviderKind(rawValue: d.string(forKey: Keys.cloudProvider) ?? "") ?? .gemini
        self.geminiAPIKey = KeychainHelper.load(account: "gemini_api_key")
        self.openAIAPIKey = KeychainHelper.load(account: "openai_api_key")
        self.geminiModel = d.string(forKey: Keys.geminiModel) ?? "gemini-2.5-flash"
        self.openAIModel = d.string(forKey: Keys.openAIModel) ?? "gpt-4o-mini-transcribe"
        self.cloudBaseURL = d.string(forKey: Keys.cloudBaseURL) ?? ""

        webHost.onNavigationChange = { [weak self] url, _, back, forward, loading in
            guard let self else { return }
            if let url { self.currentURLString = url.absoluteString }
            self.canGoBack = back
            self.canGoForward = forward
            self.isLoadingPage = loading
        }

        webHost.onVideoTelemetry = { [weak self] info in
            self?.handleTelemetry(info)
        }

        webHost.onPageMetadata = { [weak self] meta in
            self?.pageMetadata = meta
        }

        webHost.onWebPlayerFullscreenChanged = { [weak self] active in
            self?.isWebPlayerFullscreen = active
        }

        syncPlayer.onActiveCueChanged = { [weak self] line in
            guard let self, self.syncPlayer.isLoaded else { return }
            self.displayedSubtitle = line
        }

        Task { await refreshTranslationAvailability() }
    }

    // MARK: - Open Screen Recording Settings Helper

    public func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Mode 1: Enter / Exit Delayed Look-Ahead Sync Theater Mode!

    /// Moves the playing WKWebView into the live background capture window, mutes its direct audio,
    /// starts look-ahead Japanese ASR + D-second delayed Video & Audio buffers!
    public func enterDelayedTheaterMode() async {
        guard mode == .browsing, !isStartingSync else { return }

        // Preflight Screen Recording permission BEFORE detaching WKWebView from mainWindow!
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            needsScreenRecordingPermission = true
            lastErrorMessage = "需要重新授權「螢幕與系統音訊錄製」權限（每次更新重新打包後，請到系統設定將舊的 AniSub 點「－」移除再重新加入並重開 App）。"
            statusMessage = "等待授權螢幕錄製權限"
            return
        }

        if isLiveCaptionsActiveInBrowse {
            await stopBrowseLiveCaptions()
        }

        isStartingSync = true
        needsScreenRecordingPermission = false
        lastErrorMessage = nil
        displayedSubtitle = nil
        timedSubtitleQueue.clear()
        screenSubtitleAnalyzer.reset()
        activeScreenCue = nil
        recentScreenCues.removeAll()
        sealedStreamingRawPrefix = ""
        lastRawStreamingEventText = ""
        refinedFingerprints.removeAll()
        pendingRefinementTasks.values.forEach { $0.cancel() }
        pendingRefinementTasks.removeAll()
        pendingFallbackTasks.values.forEach { $0.cancel() }
        pendingFallbackTasks.removeAll()
        lastScreenOCRText = ""
        visionRefinedCount = 0
        screenFallbackCount = 0
        activeScreenSubtitleNormalizedBox = nil
        preloadedSubtitleCount = 0
        isTheaterPaused = false
        pauseStartWallTime = nil
        accumulatedPauseDuration = 0
        smoothedAudioDelay = lookAheadDelaySeconds
        lastMonotonicSubtitleClock = 0
        statusMessage = "正在建立背景超前緩衝管線…"

        if activityToken == nil {
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .latencyCritical],
                reason: "AniSub Look-Ahead Video & Audio Sync"
            )
        }

        // Move WKWebView cleanly into independent 16:9 backing window behind mainWindow
        // and expand ONLY the anime player (#ani_video) to 100% of bgWindow (zero web navbar/sidebar/chrome!)
        let (windowID, windowSize) = webHost.moveToBackgroundCaptureWindow(behind: mainWindow)
        if cropVideoToPlayerBox {
            webHost.setBackgroundTheaterFill(true)
        }
        try? await Task.sleep(for: .milliseconds(220))

        do {
            let asr = try await startASREngine()
            self.transcriptionEngine = asr

            try await audioDelayEngine.start(
                delaySeconds: lookAheadDelaySeconds,
                muteSourceForDelay: true,
                initialVolume: Float(theaterVolume)
            ) { [weak self, weak asr] buffer in
                asr?.appendAudio(buffer)
                Task { @MainActor [weak self] in
                    self?.updateAudioLevel(buffer.rmsLevel)
                }
            }

            // Wire look-ahead Vision OCR directly to ScreenCaptureKit's live frames (~3.5s ahead!)
            screenSubtitleAnalyzer.configure(enabled: visionSyncEnabled) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleScreenSubtitleEvent(event)
                }
            }
            let analyzer = screenSubtitleAnalyzer
            videoDelayPipeline.onLookAheadFrame = { pixelBuffer, captureTime in
                analyzer.submitLookAheadFrame(pixelBuffer, captureTime: captureTime)
            }

            try await videoDelayPipeline.start(
                windowID: windowID,
                windowPointSize: windowSize,
                cropRectInWindow: nil,
                qualityMode: videoQualityMode,
                delaySeconds: lookAheadDelaySeconds
            )

            mode = .delayedTheater
            isTheaterBuffering = true
            theaterBufferProgress = 0
            syncSessionStartWallTime = CACurrentMediaTime()
            isStartingSync = false
            statusMessage = String(format: "超前預讀畫面、聲音與日文字幕中（延遲 %.1f 秒）…", lookAheadDelaySeconds)

            startSynchronizedRenderLoop()
        } catch {
            if case DelaySyncError.screenCapturePermissionDenied = error {
                needsScreenRecordingPermission = true
            }
            await exitDelayedTheaterMode()
            lastErrorMessage = error.localizedDescription
            statusMessage = "啟動超前同步失敗"
            isStartingSync = false
        }
    }

    /// Synchronous, zero-await emergency shutdown called on red-X close or app quit.
    /// Guarantees `liveCaptureWindow` (borderless bgWindow) closes immediately and Core Audio Tap
    /// is released cleanly in < 5ms — NEVER hangs on async SpeechAnalyzer or SCStream teardown!
    public func forceShutdownImmediately() {
        renderTimer?.cancel()
        renderTimer = nil

        pendingRefinementTasks.values.forEach { $0.cancel() }
        pendingRefinementTasks.removeAll()
        pendingFallbackTasks.values.forEach { $0.cancel() }
        pendingFallbackTasks.removeAll()
        browseAutoHideTask?.cancel()
        browseAutoHideTask = nil

        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }

        // 1. Immediately destroy Core Audio Process Tap & AVAudioEngine synchronously
        audioDelayEngine.stopImmediately()

        // 2. Immediately hide & close the borderless background WKWebView window & popups synchronously!
        videoDelayPipeline.onLookAheadFrame = nil
        videoDelayPipeline.onPresentFrame = nil
        screenSubtitleAnalyzer.reset()
        webHost.forceCloseAllWindowsImmediately()

        // 3. Fire-and-forget async cleanup for SCStream & ASR (process exit reclaims immediately)
        let video = videoDelayPipeline
        let asr = transcriptionEngine
        transcriptionEngine = nil
        Task.detached {
            await video.stop()
            await asr?.stop()
        }

        mode = .browsing
        isLiveCaptionsActiveInBrowse = false
        displayedSubtitle = nil
        timedSubtitleQueue.clear()
    }

    public func exitDelayedTheaterMode() async {
        renderTimer?.cancel()
        renderTimer = nil

        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }

        await videoDelayPipeline.stop()
        videoDelayPipeline.onLookAheadFrame = nil
        screenSubtitleAnalyzer.reset()
        pendingRefinementTasks.values.forEach { $0.cancel() }
        pendingRefinementTasks.removeAll()
        pendingFallbackTasks.values.forEach { $0.cancel() }
        pendingFallbackTasks.removeAll()
        await audioDelayEngine.stop()
        if let asr = transcriptionEngine {
            await asr.stop()
            transcriptionEngine = nil
        }

        // CRITICAL: ALWAYS close liveCaptureWindow and re-attach WKWebView into mainWindow!
        webHost.restoreToBrowseContainer()

        timedSubtitleQueue.clear()
        displayedSubtitle = nil
        activeStreamingUtteranceID = nil
        activeStreamingLastText = ""
        sealedStreamingRawPrefix = ""
        lastRawStreamingEventText = ""
        activeScreenCue = nil
        recentScreenCues.removeAll()
        refinedFingerprints.removeAll()
        lastScreenOCRText = ""
        activeScreenSubtitleNormalizedBox = nil
        isTheaterBuffering = false
        theaterBufferProgress = 0
        isTheaterPaused = false
        capturedVideoFrames = 0
        renderedVideoFrames = 0
        audioLevel = 0
        mode = .browsing
        if lastErrorMessage == nil {
            statusMessage = "已回到動畫瘋瀏覽模式"
        }
    }

    // MARK: - Theater Playback Controls (Pause / Resume / Seek)

    public func toggleTheaterPause() {
        guard mode == .delayedTheater else { return }
        if isTheaterPaused {
            // Resume both background WKWebView and delayed audio/video/subtitle clock!
            let now = CACurrentMediaTime()
            if let pauseStart = pauseStartWallTime {
                let pauseDur = now - pauseStart
                accumulatedPauseDuration += pauseDur
                videoDelayPipeline.shiftTimestamps(by: pauseDur)
                timedSubtitleQueue.shiftTimestamps(by: pauseDur)
                screenSubtitleAnalyzer.shiftTimestamps(by: pauseDur)
                if var cue = activeScreenCue {
                    cue.startTime += pauseDur
                    if let end = cue.endTime { cue.endTime = end + pauseDur }
                    activeScreenCue = cue
                }
                for i in recentScreenCues.indices {
                    recentScreenCues[i].startTime += pauseDur
                    if let end = recentScreenCues[i].endTime { recentScreenCues[i].endTime = end + pauseDur }
                }
                if lastMonotonicSubtitleClock > 0 {
                    lastMonotonicSubtitleClock += pauseDur
                }
                pauseStartWallTime = nil
            }
            isTheaterPaused = false
            audioDelayEngine.setPaused(false)
            webHost.setVideoPaused(false)
        } else {
            // Freeze background WKWebView & delayed playback while preserving the entire D-second buffer!
            isTheaterPaused = true
            pauseStartWallTime = CACurrentMediaTime()
            audioDelayEngine.setPaused(true)
            webHost.setVideoPaused(true)
        }
    }

    public func seekTheater(byDeltaSeconds delta: Double) {
        guard mode == .delayedTheater else { return }
        webHost.seekVideo(byDeltaSeconds: delta)
        resetDelayQueuesForSeek()
    }

    public func seekTheater(toAbsoluteSeconds target: Double) {
        guard mode == .delayedTheater else { return }
        // Seek live background video slightly ahead by delaySeconds so user lands right near `target`
        webHost.seekVideo(toAbsoluteSeconds: target)
        resetDelayQueuesForSeek()
    }

    public func setTheaterPlaybackRate(_ rate: Double) {
        playbackRate = rate
        webHost.setPlaybackRate(rate)
    }

    public func toggleDanmakuInTheater() {
        webHost.toggleWebDanmaku()
    }

    /// Switches to another episode parsed from the webpage HTML!
    /// Returns cleanly to Browse Mode first so user can handle any ad/age-check on the new episode.
    public func selectEpisode(_ episode: AnimeEpisodeItem) async {
        if mode == .delayedTheater {
            await exitDelayedTheaterMode()
        }
        webHost.load(urlString: episode.urlString)
    }

    private func resetDelayQueuesForSeek() {
        videoDelayPipeline.flushBuffer()
        audioDelayEngine.flushDelayBuffer()
        timedSubtitleQueue.clear()
        screenSubtitleAnalyzer.reset()
        pendingRefinementTasks.values.forEach { $0.cancel() }
        pendingRefinementTasks.removeAll()
        pendingFallbackTasks.values.forEach { $0.cancel() }
        pendingFallbackTasks.removeAll()
        displayedSubtitle = nil
        activeStreamingUtteranceID = nil
        activeStreamingLastText = ""
        sealedStreamingRawPrefix = ""
        lastRawStreamingEventText = ""
        activeScreenCue = nil
        recentScreenCues.removeAll()
        refinedFingerprints.removeAll()
        lastScreenOCRText = ""
        activeScreenSubtitleNormalizedBox = nil
        preloadedSubtitleCount = 0
        syncSessionStartWallTime = CACurrentMediaTime()
        accumulatedPauseDuration = 0
        smoothedAudioDelay = lookAheadDelaySeconds
        lastMonotonicSubtitleClock = 0
        isTheaterBuffering = true
        theaterBufferProgress = 0
        if isTheaterPaused {
            toggleTheaterPause()
        }
    }

    // MARK: - Optional Browse-Mode Direct Live Captions (without video delay)

    public func toggleBrowseLiveCaptions() async {
        if isLiveCaptionsActiveInBrowse {
            await stopBrowseLiveCaptions()
        } else {
            await startBrowseLiveCaptions()
        }
    }

    private func startBrowseLiveCaptions() async {
        guard mode == .browsing else { return }
        lastErrorMessage = nil
        displayedSubtitle = nil
        do {
            let asr = try await startASREngine()
            self.transcriptionEngine = asr
            try await audioDelayEngine.start(
                delaySeconds: 0,
                muteSourceForDelay: false
            ) { [weak self, weak asr] buffer in
                asr?.appendAudio(buffer)
                Task { @MainActor [weak self] in
                    self?.updateAudioLevel(buffer.rmsLevel)
                }
            }
            isLiveCaptionsActiveInBrowse = true
        } catch {
            await stopBrowseLiveCaptions()
            lastErrorMessage = error.localizedDescription
        }
    }

    private func stopBrowseLiveCaptions() async {
        browseAutoHideTask?.cancel()
        await audioDelayEngine.stop()
        if let asr = transcriptionEngine {
            await asr.stop()
            transcriptionEngine = nil
        }
        isLiveCaptionsActiveInBrowse = false
        audioLevel = 0
        displayedSubtitle = nil
    }

    // MARK: - High-Precision 60Hz Synchronized Render Timer (Zero Jitter!)

    private func startSynchronizedRenderLoop() {
        renderTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now(), repeating: .microseconds(16_667), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.renderTick()
            }
        }
        timer.resume()
        self.renderTimer = timer
    }

    private func renderTick() {
        guard mode == .delayedTheater else {
            renderTimer?.cancel()
            renderTimer = nil
            return
        }
        if isTheaterPaused { return }

        let now = CACurrentMediaTime()
        let elapsedActive = max(0, (now - syncSessionStartWallTime) - accumulatedPauseDuration)
        let targetDelay = max(1.0, lookAheadDelaySeconds)

        capturedVideoFrames = videoDelayPipeline.capturedFrameCount
        renderedVideoFrames = videoDelayPipeline.renderedFrameCount

        if isTheaterBuffering {
            let audioBuf = audioDelayEngine.currentBufferedSeconds()
            let videoBuf = videoDelayPipeline.bufferedDurationSeconds()
            let progress = min(1.0, max(elapsedActive / targetDelay, min(audioBuf, videoBuf) / targetDelay))
            theaterBufferProgress = progress

            if elapsedActive >= targetDelay && (audioDelayEngine.isDelayBufferReady() || videoBuf >= targetDelay * 0.75) {
                isTheaterBuffering = false
                theaterBufferProgress = 1.0
                statusMessage = String(format: "零延遲同步播放中（超前緩衝 %.1f 秒）", targetDelay)
            } else {
                return
            }
        }

        // Exact delayed display clock = Live Clock - D seconds!
        let displayTime = now - targetDelay
        videoDelayPipeline.renderFrames(upTo: displayTime)

        // Optional adaptive blur box tracking at the exact delayed display frame
        if visionSyncEnabled && autoTrackScreenSubtitleBlur {
            let liveBox = screenSubtitleAnalyzer.activeNormalizedBox(at: displayTime)
            if liveBox != activeScreenSubtitleNormalizedBox {
                activeScreenSubtitleNormalizedBox = liveBox
            }
        } else if activeScreenSubtitleNormalizedBox != nil {
            activeScreenSubtitleNormalizedBox = nil
        }

        // Smooth low-pass filtered audio delay + monotonic subtitleClock so minor CoreAudio ring
        // oscillations NEVER move `subtitleClock` backwards across an entry boundary and flicker!
        let audioBuffered = audioDelayEngine.currentBufferedSeconds()
        let clampedAudioDelay = audioBuffered > 0.5
            ? min(targetDelay + 0.35, max(targetDelay - 0.25, audioBuffered))
            : targetDelay
        if smoothedAudioDelay <= 0.1 {
            smoothedAudioDelay = clampedAudioDelay
        } else {
            smoothedAudioDelay = smoothedAudioDelay * 0.96 + clampedAudioDelay * 0.04
        }
        let rawSubtitleClock = (now - smoothedAudioDelay) + subtitleSyncOffsetSeconds
        let subtitleClock = max(lastMonotonicSubtitleClock, rawSubtitleClock)
        lastMonotonicSubtitleClock = subtitleClock

        let activeLine = timedSubtitleQueue.activeLine(at: subtitleClock)
        if activeLine != displayedSubtitle {
            displayedSubtitle = activeLine
        }
    }

    // MARK: - ASR & Furigana & Translation Pipeline

    private func startASREngine() async throws -> any TranscriptionEngine {
        let cfg = TranscriptionEngineConfig(
            bilingualEnabled: bilingualEnabled,
            whisperMode: localWhisperMode,
            whisperCLIPath: whisperCLIPath,
            whisperModelPath: whisperModelPath,
            whisperServerURL: whisperServerURL,
            cloudProvider: cloudProvider,
            cloudAPIKey: activeCloudAPIKey,
            cloudModel: activeCloudModel,
            cloudBaseURL: cloudBaseURL,
            useSingleShotGeminiBilingual: true
        )

        let onStatus: @Sendable (String) -> Void = { [weak self] msg in
            Task { @MainActor [weak self] in
                guard let self, !self.isTheaterBuffering else { return }
                self.statusMessage = msg
            }
        }
        let onResult: @Sendable (TranscriptionResultEvent) -> Void = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleASREvent(event)
            }
        }
        let onError: @Sendable (Error) -> Void = { [weak self] error in
            Task { @MainActor [weak self] in
                self?.lastErrorMessage = error.localizedDescription
            }
        }

        switch asrEngine {
        case .appleSpeechAnalyzer:
            if #available(macOS 26.0, *) {
                let engine = AppleSpeechAnalyzerEngine()
                do {
                    try await engine.start(config: cfg, onStatus: onStatus, onResult: onResult, onError: onError)
                    return engine
                } catch TranscriptionError.unsupportedLocaleFallbackToLegacy {
                    let legacy = AppleLegacySpeechEngine()
                    try await legacy.start(config: cfg, onStatus: onStatus, onResult: onResult, onError: onError)
                    return legacy
                }
            } else {
                let legacy = AppleLegacySpeechEngine()
                try await legacy.start(config: cfg, onStatus: onStatus, onResult: onResult, onError: onError)
                return legacy
            }
        case .appleLegacySpeech:
            let legacy = AppleLegacySpeechEngine()
            try await legacy.start(config: cfg, onStatus: onStatus, onResult: onResult, onError: onError)
            return legacy
        case .localWhisper:
            let whisper = LocalWhisperEngine()
            try await whisper.start(config: cfg, onStatus: onStatus, onResult: onResult, onError: onError)
            return whisper
        case .cloudAPI:
            let cloud = CloudAPISpeechEngine()
            try await cloud.start(config: cfg, onStatus: onStatus, onResult: onResult, onError: onError)
            return cloud
        }
    }

    // MARK: - Look-Ahead Screen Subtitle Vision OCR Handling

    private func handleScreenSubtitleEvent(_ event: ScreenSubtitleEvent) {
        guard mode == .delayedTheater, visionSyncEnabled else { return }

        switch event.changeKind {
        case .appeared:
            lastScreenOCRText = event.text
            let cue = ActiveScreenCue(
                id: UUID(),
                startTime: event.captureTime,
                endTime: nil,
                text: event.text,
                referenceJapanese: nil,
                normalizedBox: event.normalizedBox
            )
            activeScreenCue = cue
            appendRecentScreenCue(cue)
            prepareScreenCueAssistance(for: cue)

            // If a streaming Japanese sentence JUST began right before this frame, attach hint & refine!
            if let activeID = activeStreamingUtteranceID,
               abs(activeStreamingUtteranceStart - event.captureTime) <= 0.85,
               !activeStreamingLastText.isEmpty {
                timedSubtitleQueue.attachScreenChineseHint(id: activeID, hint: event.text)
                scheduleVisionRefinement(id: activeID, asrText: activeStreamingLastText, screenChinese: event.text, immediate: false)
            }

        case .changed(let previousText):
            lastScreenOCRText = event.text
            // 1. Seal the previous screen cue and refine its matched Japanese line — NEVER truncate brand-new lines!
            if var prevCue = activeScreenCue {
                prevCue.endTime = event.captureTime
                updateRecentScreenCue(prevCue)
            }
            if let prevID = activeStreamingUtteranceID {
                let aliveDuration = event.captureTime - activeStreamingUtteranceStart
                if aliveDuration >= 0.65 {
                    timedSubtitleQueue.sealEndTime(id: prevID, endTime: event.captureTime + 0.05)
                    if !activeStreamingLastText.isEmpty && !previousText.isEmpty {
                        scheduleVisionRefinement(id: prevID, asrText: activeStreamingLastText, screenChinese: previousText, immediate: true)
                    }
                    // Only slice Apple's rolling prefix when the previous sentence already ran >= 0.65s
                    if !lastRawStreamingEventText.isEmpty {
                        sealedStreamingRawPrefix = lastRawStreamingEventText
                    }
                    activeStreamingUtteranceID = nil
                    activeStreamingLastText = ""
                }
            }
            timedSubtitleQueue.sealEntriesStartedBefore(event.captureTime - 0.50, capEndTime: event.captureTime + 0.08)

            let nextCue = ActiveScreenCue(
                id: UUID(),
                startTime: event.captureTime,
                endTime: nil,
                text: event.text,
                referenceJapanese: nil,
                normalizedBox: event.normalizedBox
            )
            activeScreenCue = nextCue
            appendRecentScreenCue(nextCue)
            prepareScreenCueAssistance(for: nextCue)

        case .disappeared(let previousText):
            lastScreenOCRText = ""
            if var prevCue = activeScreenCue {
                prevCue.endTime = event.captureTime
                updateRecentScreenCue(prevCue)
            }
            // Gently cap open lines with a comfortable tail, and NEVER swallow subsequent ASR via sealedStreamingRawPrefix!
            if let prevID = activeStreamingUtteranceID {
                timedSubtitleQueue.sealEndTime(id: prevID, endTime: event.captureTime + 0.45)
                if !activeStreamingLastText.isEmpty && !previousText.isEmpty {
                    scheduleVisionRefinement(id: prevID, asrText: activeStreamingLastText, screenChinese: previousText, immediate: true)
                }
            }
            timedSubtitleQueue.sealEntriesStartedBefore(event.captureTime - 0.35, capEndTime: event.captureTime + 0.45)
            activeScreenCue = nil

        case .steady:
            lastScreenOCRText = event.text
            if var cue = activeScreenCue {
                if event.text.count > cue.text.count {
                    cue.text = event.text
                    activeScreenCue = cue
                    updateRecentScreenCue(cue)
                }
                cue.normalizedBox = event.normalizedBox
                activeScreenCue = cue
            }
        }
    }

    /// Runs asynchronously inside the 3.5s look-ahead window for every confirmed on-screen Chinese subtitle:
    /// 1. Computes an instant (~30ms) offline `zh-Hant -> ja` semantic anchor so ASR clause selection knows
    ///    EXACTLY which spoken Japanese words match this screen subtitle;
    /// 2. If audio ASR misses the line completely after ~0.95s (still ~2.5s BEFORE display!), seamlessly
    ///    fills the cue slot with natural Japanese + Ruby Hiragana derived from the on-screen Chinese subtitle!
    private func prepareScreenCueAssistance(for cue: ActiveScreenCue) {
        let cueID = cue.id
        let chineseText = cue.text
        let strategy = screenContentStrategy
        let refineMode = subtitleRefinementMode
        let provider = cloudProvider
        let apiKey = activeCloudAPIKey
        let model = activeCloudModel
        let baseURL = cloudBaseURL
        let annotateKata = annotateKatakana

        pendingFallbackTasks[cueID]?.cancel()
        pendingFallbackTasks[cueID] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.pendingFallbackTasks.removeValue(forKey: cueID) }

            // Step 1: Fast offline zh-Hant -> ja reference (~30ms when Apple offline pack is installed)
            let offlineJa = await self.translationService.translateChineseToJapaneseOffline(chineseText)
            guard !Task.isCancelled, self.mode == .delayedTheater else { return }

            if let offlineJa, !offlineJa.isEmpty {
                if self.activeScreenCue?.id == cueID {
                    self.activeScreenCue?.referenceJapanese = offlineJa
                }
                if let idx = self.recentScreenCues.lastIndex(where: { $0.id == cueID }) {
                    self.recentScreenCues[idx].referenceJapanese = offlineJa
                }
            }

            guard strategy != .audioOnly else { return }

            // Step 2: Dynamically exploit the FULL look-ahead buffer `D`!
            // e.g. with D = 5.0s, give real Japanese audio ASR a full 3.2s to finish speaking & recognizing
            // (still leaving 1.8s BEFORE display!) so Chinese fallback ONLY triggers when audio is truly silent.
            let waitSeconds = max(1.2, min(3.3, self.lookAheadDelaySeconds - 1.55))
            try? await Task.sleep(for: .milliseconds(Int(waitSeconds * 1000)))
            guard !Task.isCancelled, self.mode == .delayedTheater, self.visionSyncEnabled else { return }

            // Lookup latest cue timestamps (in case the user paused/resumed or the cue ended during the wait!)
            guard let latestCue = self.recentScreenCues.last(where: { $0.id == cueID }) ??
                    (self.activeScreenCue?.id == cueID ? self.activeScreenCue : nil) else { return }

            let cueStart = latestCue.startTime
            let cueEnd = latestCue.endTime ?? (cueStart + 2.6)

            // If real Japanese audio ASR already covered this cue OR is actively streaming speech right now, skip fallback!
            if self.activeStreamingUtteranceID != nil ||
               self.timedSubtitleQueue.hasAudioEntry(overlappingStart: cueStart - 0.3, end: cueEnd + 0.3) {
                return
            }

            // Audio ASR completely missed this subtitle (quiet voice / loud BGM) -> gentle fallback from screen Chinese!
            guard let generatedJa = await self.visionRefiner.generateJapaneseFromScreenChinese(
                cueID: cueID,
                screenChinese: latestCue.text,
                offlineJapaneseFallback: latestCue.referenceJapanese ?? offlineJa,
                mode: refineMode,
                cloudProvider: provider,
                apiKey: apiKey,
                model: model,
                baseURL: baseURL
            ) else { return }

            guard !Task.isCancelled, self.mode == .delayedTheater else { return }

            // Re-check in case real audio ASR arrived while the LLM request was in flight
            let finalCue = self.recentScreenCues.last(where: { $0.id == cueID }) ?? latestCue
            let finalStart = finalCue.startTime
            let finalEnd = finalCue.endTime ?? (finalStart + 2.6)
            if self.timedSubtitleQueue.hasAudioEntry(overlappingStart: finalStart, end: finalEnd) {
                return
            }

            let singleJa = self.extractSingleLine(from: generatedJa, maxChars: 26)
            guard !singleJa.isEmpty else { return }
            let analysis = JapaneseFuriganaService.analyze(singleJa, annotateKatakana: annotateKata)
            let line = SubtitleLine(
                id: cueID,
                originalText: singleJa,
                rubySegments: analysis.segments,
                fullHiragana: analysis.fullHiragana,
                fullRomaji: analysis.fullRomaji,
                translatedText: nil,
                screenChineseHint: finalCue.text,
                isVisionRefined: true,
                isScreenFallback: true,
                isFinal: true
            )
            self.timedSubtitleQueue.insertScreenFallback(
                startTime: finalStart,
                endTime: max(finalStart + 1.6, finalEnd + 0.15),
                line: line
            )
            self.screenFallbackCount += 1
            self.preloadedSubtitleCount += 1
            self.appendHistory(line)
        }
    }

    private func appendRecentScreenCue(_ cue: ActiveScreenCue) {
        recentScreenCues.append(cue)
        if recentScreenCues.count > 30 {
            recentScreenCues.removeFirst(recentScreenCues.count - 30)
        }
    }

    private func updateRecentScreenCue(_ cue: ActiveScreenCue) {
        if let idx = recentScreenCues.lastIndex(where: { abs($0.startTime - cue.startTime) < 0.05 }) {
            recentScreenCues[idx] = cue
        }
    }

    /// Finds the official on-screen Chinese cue whose active window covers `time`.
    private func matchingScreenCue(around time: TimeInterval) -> ActiveScreenCue? {
        guard visionSyncEnabled else { return nil }
        if let active = activeScreenCue, time >= active.startTime - 0.55 {
            return active
        }
        for cue in recentScreenCues.reversed() {
            let end = cue.endTime ?? (cue.startTime + 5.0)
            if time >= cue.startTime - 0.55 && time <= end + 0.45 {
                return cue
            }
        }
        return nil
    }

    /// Returns the Chinese cue immediately preceding `cue` so reversed 2-part Chinese/Japanese sentences
    /// still share context during refinement and clause selection.
    private func previousChineseText(before cue: ActiveScreenCue?) -> String? {
        guard let cue else { return nil }
        if let idx = recentScreenCues.lastIndex(where: { $0.id == cue.id }), idx > 0 {
            return recentScreenCues[idx - 1].text
        }
        return nil
    }

    /// Collects the FULL 3-line Chinese context window (Previous + Current + FUTURE!) around `timestamp`
    /// right before the delayed video reaches `timestamp`!
    private func screenChineseWindow(around timestamp: TimeInterval) -> (prev: String?, current: String?, next: String?) {
        guard !recentScreenCues.isEmpty else { return (nil, nil, nil) }
        var bestIdx: Int?
        var bestDist = TimeInterval.greatestFiniteMagnitude
        for (i, cue) in recentScreenCues.enumerated() {
            let end = cue.endTime ?? (cue.startTime + 4.0)
            if timestamp >= cue.startTime - 0.5 && timestamp <= end + 0.35 {
                bestIdx = i
                break
            }
            let dist = abs(cue.startTime - timestamp)
            if dist < bestDist && dist <= 2.2 {
                bestDist = dist
                bestIdx = i
            }
        }
        guard let idx = bestIdx else { return (nil, nil, nil) }
        let prev = idx > 0 ? recentScreenCues[idx - 1].text : nil
        let curr = recentScreenCues[idx].text
        let next = (idx + 1 < recentScreenCues.count) ? recentScreenCues[idx + 1].text : nil
        return (prev, curr, next)
    }

    /// Schedules Audio-First Vision Refinement timed dynamically to the look-ahead buffer `D`!
    /// Rather than rushing at 0.45s, waits until `entry.startTime + (D - 1.45s)` (e.g. 3.55s into a 5s buffer!)
    /// so we have BOTH the complete finalized spoken Japanese AND the FUTURE Chinese subtitle(s) to resolve
    /// reversed Chinese/Japanese word order — while STILL finishing > 1.0s before the user sees the frame!
    private func scheduleVisionRefinement(
        id: UUID,
        asrText: String,
        screenChinese: String?,
        previousChinese: String? = nil,
        immediate: Bool
    ) {
        guard visionSyncEnabled, !asrText.isEmpty else { return }

        if pendingRefinementTasks[id] != nil && !immediate {
            return
        }

        let entryStart = timedSubtitleQueue.entry(id: id)?.startTime ?? CACurrentMediaTime()
        let bufferHeadroom = max(0.65, lookAheadDelaySeconds - 1.45)
        let targetRefineWallTime = entryStart + min(3.6, bufferHeadroom)
        let delayUntilRefine = max(0.0, targetRefineWallTime - CACurrentMediaTime())

        // Even when `immediate == true` (sentence finalized early), if we still have generous buffer time
        // (e.g. D = 5s and > 1.8s left before display), wait ~1.25s so the FUTURE Chinese subtitle arrives too!
        let waitDuration: TimeInterval
        if immediate {
            waitDuration = min(1.25, delayUntilRefine)
        } else {
            waitDuration = max(0.55, delayUntilRefine)
        }

        let mode = subtitleRefinementMode
        let provider = cloudProvider
        let apiKey = activeCloudAPIKey
        let model = activeCloudModel
        let baseURL = cloudBaseURL
        let annotateKata = annotateKatakana

        pendingRefinementTasks[id]?.cancel()
        pendingRefinementTasks[id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.pendingRefinementTasks.removeValue(forKey: id) }

            if waitDuration > 0.05 {
                try? await Task.sleep(for: .milliseconds(Int(waitDuration * 1000)))
            }
            guard !Task.isCancelled, self.mode == .delayedTheater, self.visionSyncEnabled else { return }

            // Grab the LATEST (typically finalized!) Japanese text from the queue right before refining
            guard let latestEntry = self.timedSubtitleQueue.entry(id: id) else { return }
            let latestASR = latestEntry.line.originalText
            let window = self.screenChineseWindow(around: latestEntry.startTime)
            let zhCurr = window.current ?? screenChinese ?? latestEntry.line.screenChineseHint ?? ""
            let zhPrev = window.prev ?? previousChinese
            let zhNext = window.next
            guard !zhCurr.isEmpty else { return }

            let fingerprint = "\(latestASR)|\(zhPrev ?? "")|\(zhCurr)|\(zhNext ?? "")"
            if self.refinedFingerprints[id] == fingerprint { return }

            guard let improved = await self.visionRefiner.refine(
                entryID: id,
                asrJapanese: latestASR,
                screenChinese: zhCurr,
                previousScreenChinese: zhPrev,
                nextScreenChinese: zhNext,
                mode: mode,
                cloudProvider: provider,
                apiKey: apiKey,
                model: model,
                baseURL: baseURL
            ) else { return }

            let finalSingle = self.extractSingleLine(from: improved, maxChars: 26)
            guard !finalSingle.isEmpty else { return }
            self.refinedFingerprints[id] = "\(finalSingle)|\(zhPrev ?? "")|\(zhCurr)|\(zhNext ?? "")"

            let analysis = JapaneseFuriganaService.analyze(finalSingle, annotateKatakana: annotateKata)
            if let upgraded = self.timedSubtitleQueue.applyVisionRefinement(
                id: id,
                refinedText: finalSingle,
                rubySegments: analysis.segments,
                fullHiragana: analysis.fullHiragana,
                fullRomaji: analysis.fullRomaji,
                screenChineseHint: zhCurr
            ) {
                self.visionRefinedCount += 1
                if self.displayedSubtitle?.id == id {
                    self.displayedSubtitle = upgraded
                }
                if let histIdx = self.transcriptHistory.lastIndex(where: { $0.id == id }) {
                    self.transcriptHistory[histIdx] = upgraded
                }
            }
        }
    }

    /// Safely strips a confirmed previous sentence prefix ONLY when Apple's rolling ASR clearly extended it.
    /// Never swallows a brand-new or revised sentence!
    private static func stripSealedPrefix(from raw: String, sealedPrefix: String) -> (remainder: String, consumedPrefix: Bool) {
        guard !sealedPrefix.isEmpty else { return (raw, false) }
        // Case 1: Exact prefix extension (e.g. "前の文" -> "前の文次の文")
        if raw.hasPrefix(sealedPrefix) {
            let rem = String(raw.dropFirst(sealedPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return (rem, true)
        }
        // Case 2: Anchored on tail of sealed prefix ONLY if raw is strictly longer (real new words after boundary)
        if raw.count > sealedPrefix.count + 1 {
            let tailLen = min(4, sealedPrefix.count)
            if tailLen >= 2 {
                let tail = String(sealedPrefix.suffix(tailLen))
                if let range = raw.range(of: tail, options: .backwards) {
                    let rem = String(raw[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !rem.isEmpty {
                        return (rem, true)
                    }
                }
            }
        }
        // Case 3: Exact same text or minor re-edit without new words -> ignore duplicate without losing future speech
        if raw == sealedPrefix {
            return ("", true)
        }
        // Otherwise Apple reset its session or moved to a fresh sentence -> NEVER drop it!
        return (raw, false)
    }

    private func handleASREvent(_ event: TranscriptionResultEvent) {
        let now = CACurrentMediaTime()

        if mode == .delayedTheater {
            // Schedule into TimedSubtitleQueue BEFORE delayed playback reaches this moment!
            if let chunkStart = event.speechStartTime, let chunkEnd = event.speechEndTime {
                let matchedCue = matchingScreenCue(around: (chunkStart + chunkEnd) / 2.0)
                if visionSyncEnabled && screenContentStrategy == .screenGuidedStrict && matchedCue == nil {
                    return
                }

                let prevZH = previousChineseText(before: matchedCue)
                let normalized = VisionGuidedSubtitleRefiner.quickOfflineNormalize(event.text)
                let guided: String
                if visionSyncEnabled, screenContentStrategy != .audioOnly, let cue = matchedCue {
                    guided = VisionGuidedSubtitleRefiner.selectMatchingClause(
                        fromASR: normalized,
                        referenceJapanese: cue.referenceJapanese,
                        screenChinese: cue.text,
                        previousScreenChinese: prevZH
                    )
                } else {
                    guided = normalized
                }
                let trimmed = extractSingleLine(from: guided)
                guard !trimmed.isEmpty else { return }
                let analysis = JapaneseFuriganaService.analyze(trimmed, annotateKatakana: annotateKatakana)

                let snappedStart: TimeInterval
                if let cue = matchedCue, abs(cue.startTime - chunkStart) <= 0.75 {
                    snappedStart = cue.startTime
                } else {
                    snappedStart = chunkStart
                }
                let snappedEnd: TimeInterval = matchedCue?.endTime.map { min(chunkEnd + 0.25, $0 + 0.20) } ?? chunkEnd

                timedSubtitleQueue.removeScreenFallback(overlapping: snappedStart)
                let line = SubtitleLine(
                    originalText: trimmed,
                    rubySegments: analysis.segments,
                    fullHiragana: analysis.fullHiragana,
                    fullRomaji: analysis.fullRomaji,
                    translatedText: event.translatedText,
                    screenChineseHint: matchedCue?.text,
                    isFinal: true
                )
                timedSubtitleQueue.insertFinalChunk(startTime: snappedStart, endTime: snappedEnd, line: line)
                preloadedSubtitleCount += 1
                appendHistory(line)
                scheduleVisionRefinement(id: line.id, asrText: trimmed, screenChinese: matchedCue?.text, previousChinese: prevZH, immediate: true)
                scheduleTranslationIfNeeded(lineID: line.id, text: trimmed, existing: event.translatedText)
            } else {
                // Apple streaming ASR: strip already-sealed sentence prefix ONLY when clearly extended
                lastRawStreamingEventText = event.text
                let slicedRaw: String
                if visionSyncEnabled && !sealedStreamingRawPrefix.isEmpty {
                    let (rem, matchedPrefix) = Self.stripSealedPrefix(from: event.text, sealedPrefix: sealedStreamingRawPrefix)
                    if !matchedPrefix {
                        sealedStreamingRawPrefix = ""
                    }
                    if rem.isEmpty {
                        if event.isFinal { sealedStreamingRawPrefix = "" }
                        return
                    }
                    slicedRaw = rem
                } else {
                    slicedRaw = event.text
                }

                // Match the active/recent on-screen Chinese cue FIRST so it can guide clause selection!
                let prelimCue = matchingScreenCue(around: now - 0.18) ?? matchingScreenCue(around: now)
                if visionSyncEnabled && screenContentStrategy == .screenGuidedStrict && prelimCue == nil {
                    return
                }

                let prevZH = previousChineseText(before: prelimCue)
                let normalized = VisionGuidedSubtitleRefiner.quickOfflineNormalize(slicedRaw)
                let guided: String
                if visionSyncEnabled, screenContentStrategy != .audioOnly, let cue = prelimCue {
                    guided = VisionGuidedSubtitleRefiner.selectMatchingClause(
                        fromASR: normalized,
                        referenceJapanese: cue.referenceJapanese,
                        screenChinese: cue.text,
                        previousScreenChinese: prevZH
                    )
                } else {
                    guided = normalized
                }
                let trimmed = extractSingleLine(from: guided)
                guard !trimmed.isEmpty else { return }
                let analysis = JapaneseFuriganaService.analyze(trimmed, annotateKatakana: annotateKatakana)

                let isSameSentence = activeStreamingUtteranceID != nil &&
                    Self.isContinuationOfSameSentence(previous: activeStreamingLastText, current: trimmed)

                let id: UUID
                let startTime: TimeInterval
                let matchedCue: ActiveScreenCue?

                if isSameSentence, let existingID = activeStreamingUtteranceID {
                    id = existingID
                    startTime = activeStreamingUtteranceStart
                    matchedCue = matchingScreenCue(around: startTime) ?? prelimCue
                } else {
                    // Audio-first onset: snap to screen Chinese onset ONLY when tightly aligned (<= 0.75s)
                    // so reversed 2-part Chinese/Japanese sentences never pull Part 2 back to Part 1!
                    var newStart = now - 0.18
                    if let cue = prelimCue,
                       (now - cue.startTime) >= -0.20 && (now - cue.startTime) <= 0.75 {
                        newStart = cue.startTime
                        matchedCue = cue
                    } else {
                        matchedCue = prelimCue
                    }

                    if let prevID = activeStreamingUtteranceID {
                        timedSubtitleQueue.sealEndTime(id: prevID, endTime: max(activeStreamingUtteranceStart + 0.55, newStart - 0.04))
                    }
                    id = UUID()
                    startTime = newStart
                    activeStreamingUtteranceID = id
                    activeStreamingUtteranceStart = startTime
                }
                activeStreamingLastText = trimmed

                // If a screen-derived fallback was queued earlier for this cue, upgrade cleanly to real spoken ASR!
                timedSubtitleQueue.removeScreenFallback(overlapping: startTime)

                let line = SubtitleLine(
                    id: id,
                    originalText: trimmed,
                    rubySegments: analysis.segments,
                    fullHiragana: analysis.fullHiragana,
                    fullRomaji: analysis.fullRomaji,
                    translatedText: event.translatedText,
                    screenChineseHint: matchedCue?.text,
                    isFinal: event.isFinal
                )
                let resolvedID = timedSubtitleQueue.upsertStreaming(
                    id: id,
                    startTime: startTime,
                    endTime: max(startTime + 1.5, now + 0.65),
                    line: line
                )
                if resolvedID != id {
                    activeStreamingUtteranceID = resolvedID
                    if let resolvedEntry = timedSubtitleQueue.entry(id: resolvedID) {
                        activeStreamingUtteranceStart = resolvedEntry.startTime
                        activeStreamingLastText = resolvedEntry.line.originalText
                    }
                }

                if let zhHint = matchedCue?.text, !zhHint.isEmpty {
                    scheduleVisionRefinement(
                        id: resolvedID,
                        asrText: activeStreamingLastText,
                        screenChinese: zhHint,
                        previousChinese: previousChineseText(before: matchedCue),
                        immediate: event.isFinal
                    )
                }

                if event.isFinal {
                    activeStreamingUtteranceID = nil
                    activeStreamingLastText = ""
                    sealedStreamingRawPrefix = ""
                    preloadedSubtitleCount += 1
                    appendHistory(line)
                    scheduleTranslationIfNeeded(lineID: resolvedID, text: activeStreamingLastText.isEmpty ? trimmed : activeStreamingLastText, existing: event.translatedText)
                }
            }
        } else {
            // Direct Browse-mode live subtitle (with 3s auto-hide)
            let trimmed = extractSingleLine(from: VisionGuidedSubtitleRefiner.quickOfflineNormalize(event.text))
            guard !trimmed.isEmpty else { return }
            let analysis = JapaneseFuriganaService.analyze(trimmed, annotateKatakana: annotateKatakana)
            let line = SubtitleLine(
                originalText: trimmed,
                rubySegments: analysis.segments,
                fullHiragana: analysis.fullHiragana,
                fullRomaji: analysis.fullRomaji,
                translatedText: event.translatedText,
                isFinal: event.isFinal
            )
            displayedSubtitle = line
            if event.isFinal { appendHistory(line) }
            browseAutoHideTask?.cancel()
            browseAutoHideTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3.0))
                guard !Task.isCancelled, let self, self.mode == .browsing else { return }
                self.displayedSubtitle = nil
            }
        }
    }

    private func scheduleTranslationIfNeeded(lineID: UUID, text: String, existing: String?) {
        guard bilingualEnabled, (existing == nil || existing?.isEmpty == true) else { return }
        Task { [weak self] in
            guard let self else { return }
            if let translated = try? await self.translationService.translate(
                text: text,
                sourceHintCode: "ja",
                provider: self.translationProvider,
                cloudProvider: self.cloudProvider,
                cloudAPIKey: self.activeCloudAPIKey,
                cloudModel: self.activeCloudModel,
                cloudBaseURL: self.cloudBaseURL
            ) {
                self.timedSubtitleQueue.attachTranslation(id: lineID, translatedText: translated)
                if let idx = self.transcriptHistory.lastIndex(where: { $0.id == lineID }) {
                    self.transcriptHistory[idx].translatedText = translated
                }
            }
        }
    }

    /// Determines whether `current` is an incremental refinement of `previous` (same sentence)
    /// rather than a brand-new spoken sentence after punctuation / sliding window cut.
    private static func isContinuationOfSameSentence(previous: String, current: String) -> Bool {
        guard !previous.isEmpty, !current.isEmpty else { return false }
        if current.hasPrefix(previous) || previous.hasPrefix(current) { return true }
        // Handle 34-char sliding-suffix trim of the same long utterance without punctuation
        if current.count >= 6 && previous.contains(current.prefix(5)) { return true }
        // Compare leading 2-4 characters (handles Japanese Kanji re-conversion as Apple refines partial text)
        let prevPrefix = String(previous.prefix(3))
        let currPrefix = String(current.prefix(3))
        if prevPrefix == currPrefix { return true }
        // Compare Hiragana readings of leading characters so かな -> 漢字 conversion stays the same sentence!
        let prevHira = JapaneseFuriganaService.analyze(String(previous.prefix(6))).fullHiragana
        let currHira = JapaneseFuriganaService.analyze(String(current.prefix(6))).fullHiragana
        let checkLen = min(3, min(prevHira.count, currHira.count))
        if checkLen >= 2 && prevHira.prefix(checkLen) == currHira.prefix(checkLen) {
            return true
        }
        return false
    }

    private func extractSingleLine(from raw: String, maxChars: Int = 26) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard cleaned.count > maxChars || cleaned.contains(where: { "。！？!?".contains($0) }) else {
            return cleaned
        }
        var sentences: [String] = []
        var buf = ""
        for ch in cleaned {
            buf.append(ch)
            if "。！？!?".contains(ch) {
                let s = buf.trimmingCharacters(in: .whitespaces)
                if !s.isEmpty { sentences.append(s) }
                buf = ""
            }
        }
        let rem = buf.trimmingCharacters(in: .whitespaces)
        if !rem.isEmpty { sentences.append(rem) }

        var display = sentences.last ?? cleaned
        if display.count <= 4, sentences.count >= 2 {
            let prev = sentences[sentences.count - 2]
            if prev.count + display.count <= maxChars + 2 {
                display = prev + " " + display
            }
        }
        if display.count > maxChars {
            // Prefer splitting cleanly on Japanese comma `、` rather than chopping mid-word!
            let clauses = display.split(separator: "、", omittingEmptySubsequences: true).map(String.init)
            if clauses.count >= 2, let last = clauses.last {
                if last.count >= 6 && last.count <= maxChars {
                    display = last
                } else if clauses.count >= 2 {
                    let pair = clauses[clauses.count - 2] + "、" + last
                    display = pair.count <= maxChars + 4 ? pair : last
                }
            }
            if display.count > maxChars + 4 {
                display = String(display.suffix(maxChars))
            }
        }
        return display
    }

    private func appendHistory(_ line: SubtitleLine) {
        if transcriptHistory.last?.originalText != line.originalText {
            transcriptHistory.append(line)
            if transcriptHistory.count > 500 {
                transcriptHistory.removeFirst(transcriptHistory.count - 500)
            }
        }
    }

    private func handleTelemetry(_ info: WebVideoTelemetry) {
        telemetry = info
        if mode == .browsing && syncPlayer.isLoaded && info.hasVideo {
            syncPlayer.syncToExternalClock(seconds: info.currentTime, isPlaying: info.isPlaying)
        }
    }

    private func updateAudioLevel(_ rms: Float) {
        let now = Date()
        guard now.timeIntervalSince(lastLevelUpdate) >= 0.05 else { return }
        lastLevelUpdate = now
        let norm = min(1.0, sqrt(max(0, rms) * 6.0))
        audioLevel = audioLevel * 0.4 + norm * 0.6
    }

    // MARK: - Helpers

    public func refreshTranslationAvailability() async {
        appleTranslationStatus = await translationService.checkAppleAvailability(sourceLanguageCode: "ja")
        appleZhToJaStatus = await translationService.checkAppleZhToJaAvailability()
    }

    public func triggerAppleTranslationDownload() {
        let src = Locale.Language(identifier: "ja")
        let dst = Locale.Language(identifier: "zh-Hant")
        if translationTaskConfig == nil {
            translationTaskConfig = TranslationSession.Configuration(source: src, target: dst)
        } else {
            translationTaskConfig?.invalidate()
        }
    }

    public func triggerAppleZhToJaDownload() {
        let src = Locale.Language(identifier: "zh-Hant")
        let dst = Locale.Language(identifier: "ja")
        if zhToJaTranslationTaskConfig == nil {
            zhToJaTranslationTaskConfig = TranslationSession.Configuration(source: src, target: dst)
        } else {
            zhToJaTranslationTaskConfig?.invalidate()
        }
    }

    public func openSRTFilePicker() {
        let panel = NSOpenPanel()
        panel.title = "載入外掛日文字幕（.srt / .vtt）"
        let srt = UTType(filenameExtension: "srt") ?? .plainText
        let vtt = UTType(filenameExtension: "vtt") ?? .plainText
        panel.allowedContentTypes = [srt, vtt, .plainText]
        if panel.runModal() == .OK, let url = panel.url {
            loadSRTFile(url: url)
        }
    }

    public func loadSRTFile(url: URL) {
        do {
            try syncPlayer.loadFile(url: url, annotateKatakana: annotateKatakana)
            lastErrorMessage = nil
            statusMessage = "已載入 .srt 字幕（\(syncPlayer.cueCount) 句・自動與網頁影片 0 延遲同步）"
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func copyLatestSubtitle() {
        guard let line = displayedSubtitle ?? transcriptHistory.last else { return }
        var parts = [line.originalText]
        if furiganaMode != .off, let hira = line.fullHiragana, !hira.isEmpty { parts.append(hira) }
        if bilingualEnabled, let t = line.translatedText, !t.isEmpty { parts.append(t) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(parts.joined(separator: "\n"), forType: .string)
    }

    public func exportSRT() {
        guard !transcriptHistory.isEmpty else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "AniSub_日文字幕.srt"
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let content = SubtitleExporter.toSRT(
            lines: transcriptHistory,
            includeHiragana: furiganaMode != .off,
            includeTranslation: bilingualEnabled
        )
        try? content.write(to: url, atomically: true, encoding: .utf8)
    }

    private enum Keys {
        static let lookAheadDelay = "anisub.lookAheadDelay"
        static let subtitleOffset = "anisub.subtitleOffset"
        static let cropVideo = "anisub.cropVideo"
        static let videoQuality = "anisub.videoQuality"
        static let theaterVolume = "anisub.theaterVolume"
        static let asrEngine = "anisub.asrEngine"
        static let furiganaMode = "anisub.furiganaMode"
        static let showRomaji = "anisub.showRomaji"
        static let annotateKatakana = "anisub.annotateKatakana"
        static let bilingualEnabled = "anisub.bilingualEnabled"
        static let translationProvider = "anisub.translationProvider"
        static let overlayTheme = "anisub.overlayTheme"
        static let overlayFontSize = "anisub.overlayFontSize"
        static let overlayBgOpacity = "anisub.overlayBgOpacity"
        static let frostedCoverWidth = "anisub.frostedCoverWidth"
        static let frostedCoverHeight = "anisub.frostedCoverHeight"
        static let keepFrostedCover = "anisub.keepFrostedCover"
        static let visionSyncEnabled = "anisub.visionSyncEnabled"
        static let refinementMode = "anisub.refinementMode"
        static let screenContentStrategy = "anisub.screenContentStrategy"
        static let autoTrackScreenBlur = "anisub.autoTrackScreenBlur"
        static let whisperMode = "anisub.whisperMode"
        static let whisperCLI = "anisub.whisperCLI"
        static let whisperModel = "anisub.whisperModel"
        static let whisperServer = "anisub.whisperServer"
        static let cloudProvider = "anisub.cloudProvider"
        static let geminiModel = "anisub.geminiModel"
        static let openAIModel = "anisub.openAIModel"
        static let cloudBaseURL = "anisub.cloudBaseURL"
    }
}
