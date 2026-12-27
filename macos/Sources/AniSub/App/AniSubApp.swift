import AppKit
import SwiftUI

@MainActor
public final class AniSubAppDelegate: NSObject, NSApplicationDelegate {
    public let state = AniSubState()
    private var settingsWindow: NSWindow?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        state.onOpenSettingsWindow = { [weak self] in
            self?.openSettingsWindow()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    public func openSettingsWindow() {
        if let existing = settingsWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(rootView: AniSubSettingsView(state: state))
        let win = NSWindow(contentViewController: hosting)
        win.title = "AniSub 設定與台詞紀錄"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.setContentSize(NSSize(width: 680, height: 540))
        win.minSize = NSSize(width: 600, height: 460)
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.settingsWindow = win
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        NSApp.presentationOptions = []
        settingsWindow?.orderOut(nil)
        settingsWindow?.close()
        // Synchronous zero-hang teardown closes borderless bgWindow & Core Audio Tap in < 5ms!
        state.forceShutdownImmediately()
        return .terminateNow
    }

    public func applicationWillTerminate(_ notification: Notification) {
        NSApp.presentationOptions = []
        state.forceShutdownImmediately()
    }
}

@main
struct AniSubApp: App {
    @NSApplicationDelegateAdaptor(AniSubAppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup("AniSub・巴哈姆特動畫瘋零延遲日文字幕") {
            MainAnimeShellView(state: delegate.state)
        }
        .defaultSize(width: 1240, height: 780)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("偏好設定…") {
                    delegate.openSettingsWindow()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("同步影院") {
                Button(delegate.state.mode == .delayedTheater ? "返回動畫瘋瀏覽頁" : "啟動超前同步影院") {
                    Task {
                        if delegate.state.mode == .delayedTheater {
                            await delegate.state.exitDelayedTheaterMode()
                        } else {
                            await delegate.state.enterDelayedTheaterMode()
                        }
                    }
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            }
        }
    }
}
