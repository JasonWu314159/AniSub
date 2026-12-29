import { ChildProcess, execFile } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  app,
  BrowserWindow,
  dialog,
  globalShortcut,
  ipcMain,
  Menu,
  nativeImage,
  shell,
  Tray,
  WebContentsView
} from 'electron';
import {
  AnimeEpisodeItem,
  AnimePageMetadata,
  AniSubMode,
  AniSubSettings,
  AppRuntimeInfo,
  NormalizedRect,
  ScreenSubtitleEvent,
  SubtitleLine,
  UninstallActionResult,
  UpdateDownloadResult,
  WebVideoTelemetry
} from '../shared/types';
import {
  APP_ID,
  APP_NAME,
  APP_PUBLISHER,
  APP_UNINSTALL_GUID,
  buildUninstallArgs,
  checkForOfficialUpdate,
  downloadVerifiedSetupInstaller,
  isApprovedReleasesPageURL,
  isRunningFromTempOrDownloads,
  launchDetachedWindowsExecutable,
  OFFICIAL_RELEASES_URL,
  OFFICIAL_WHISPER_MODEL_URL,
  OFFICIAL_WHISPER_RELEASES_URL,
  resolveAppManagedPaths,
  resolveRegisteredUninstaller
} from './app-management';
import { ASRResultEvent, detectWindowsWhisper, WindowsASREngine } from './asr-engine';
import { JapaneseFuriganaService } from './furigana-service';
import { SettingsStore } from './settings-store';
import { exportLinesToSRT, parseSRTOrVTT, SRTCue } from './srt-utils';
import { selectStableSingleLine, VisionGuidedSubtitleRefiner } from './subtitle-refiner';
import { TimedSubtitleQueue } from './timed-subtitle-queue';
import { resolveOCRWorkerScriptPath, WindowsScreenSubtitleAnalyzer } from './win-ocr-service';

interface ActiveScreenCue {
  id: string;
  startTime: number;
  endTime: number | null;
  text: string;
  normalizedBox: NormalizedRect | null;
}

const TOOLBAR_HEIGHT = 48;

class AniSubWindowsController {
  private mainWin: BrowserWindow | null = null;
  private bgWin: BrowserWindow | null = null;
  private animeView: WebContentsView | null = null;
  private tray: Tray | null = null;

  private readonly settingsStore: SettingsStore;
  private readonly furigana = new JapaneseFuriganaService();
  private readonly subtitleQueue = new TimedSubtitleQueue();
  private readonly refiner: VisionGuidedSubtitleRefiner;
  private readonly asrEngine: WindowsASREngine;
  private readonly ocrAnalyzer: WindowsScreenSubtitleAnalyzer;

  private mode: AniSubMode = 'browsing';
  private isPaused = false;
  private isWebFullscreen = false;
  private isQuitting = false;
  private allowImmediateClose = false;
  private historyExported = true;
  private activeWhisperInstallProc: ChildProcess | null = null;
  private activeUpdateAbort: AbortController | null = null;

  private pauseStartSec: number | null = null;
  private lastMonotonicClock = 0;
  private subtitleTickTimer: NodeJS.Timeout | null = null;

  private activeScreenCue: ActiveScreenCue | null = null;
  private recentScreenCues: ActiveScreenCue[] = [];
  private pendingRefineTimers = new Map<string, NodeJS.Timeout>();
  private pendingFallbackTimers = new Map<string, NodeJS.Timeout>();
  private refinedFingerprints = new Map<string, string>();

  private preloadedCount = 0;
  private refinedCount = 0;
  private fallbackCount = 0;
  private lastOCRText = '';
  private lastSentSubKey = '';
  private history: SubtitleLine[] = [];

  private srtCues: SRTCue[] = [];
  private latestTelemetry: WebVideoTelemetry = {
    hasVideo: false,
    isPlaying: false,
    currentTime: 0,
    duration: 0,
    bufferedAhead: 0,
    playbackRate: 1.0
  };
  private latestMetadata: AnimePageMetadata = {
    title: '',
    subtitleInfo: '',
    episodes: [],
    danmakuEnabled: true
  };

  constructor() {
    this.settingsStore = new SettingsStore(app.getPath('userData'));
    this.refiner = new VisionGuidedSubtitleRefiner(this.furigana);
    this.asrEngine = new WindowsASREngine(
      () => this.settingsStore.get(),
      (ev) => void this.handleASRResult(ev),
      (msg) => this.sendError(msg)
    );
    const ocrScript = resolveOCRWorkerScriptPath(app.isPackaged, process.resourcesPath);
    this.ocrAnalyzer = new WindowsScreenSubtitleAnalyzer(ocrScript, (ev) => this.handleScreenOCREvent(ev));

    // Pre-warm offline Kuromoji dictionary in background
    void this.furigana.ensureReady();
  }

  public focusExistingMainWindow(): void {
    if (!this.mainWin || this.mainWin.isDestroyed()) return;
    if (this.mainWin.isMinimized()) {
      this.mainWin.restore();
    }
    this.mainWin.show();
    this.mainWin.focus();
  }

  public createMainWindow(): void {
    const iconPath = app.isPackaged
      ? path.join(process.resourcesPath, 'icon.ico')
      : path.resolve(__dirname, '..', '..', 'Resources', 'icon.ico');
    this.mainWin = new BrowserWindow({
      width: 1280,
      height: 780,
      minWidth: 1000,
      minHeight: 650,
      title: 'AniSub・巴哈姆特動畫瘋零延遲日文字幕',
      backgroundColor: '#0e1015',
      icon: fs.existsSync(iconPath) ? iconPath : undefined,
      autoHideMenuBar: true,
      webPreferences: {
        preload: path.join(__dirname, '..', 'preload', 'ui-preload.js'),
        contextIsolation: true,
        nodeIntegration: false,
        backgroundThrottling: false
      }
    });

    Menu.setApplicationMenu(null);
    void this.mainWin.loadFile(path.join(__dirname, '..', 'renderer-esm', 'renderer', 'index.html'));

    // Single persistent Chromium WebContentsView hosting real https://ani.gamer.com.tw
    this.animeView = new WebContentsView({
      webPreferences: {
        preload: path.join(__dirname, '..', 'preload', 'anime-preload.js'),
        contextIsolation: false, // Required so fullscreen polyfill & WebAudio hook access page <video>
        nodeIntegration: false,
        sandbox: false,
        backgroundThrottling: false
      }
    });

    // Authentic Chrome/Edge Windows UA so Bahamut & OAuth login work seamlessly
    this.animeView.webContents.setUserAgent(
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Safari/537.36'
    );

    // Real OAuth / Apple ID / Google login popups with working window.opener!
    this.animeView.webContents.setWindowOpenHandler(({ url }) => {
      const lower = url.toLowerCase();
      const isAuth =
        lower.includes('apple.com') ||
        lower.includes('google.com') ||
        lower.includes('facebook.com') ||
        lower.includes('line.me') ||
        lower.includes('gamer.com.tw/login') ||
        lower.includes('oauth');

      if (isAuth) {
        return {
          action: 'allow',
          overrideBrowserWindowOptions: {
            width: 540,
            height: 680,
            autoHideMenuBar: true,
            title: '帳號登入驗證'
          }
        };
      }
      void this.animeView?.webContents.loadURL(url);
      return { action: 'deny' };
    });

    const emitNav = () => {
      if (!this.animeView || !this.mainWin || this.mainWin.isDestroyed()) return;
      const wc = this.animeView.webContents;
      this.mainWin.webContents.send('anisub:nav-update', {
        url: wc.getURL(),
        canGoBack: wc.navigationHistory.canGoBack(),
        canGoForward: wc.navigationHistory.canGoForward(),
        isLoading: wc.isLoading()
      });
    };

    this.animeView.webContents.on('did-start-loading', emitNav);
    this.animeView.webContents.on('did-stop-loading', emitNav);
    this.animeView.webContents.on('did-navigate', emitNav);
    this.animeView.webContents.on('did-navigate-in-page', emitNav);

    this.attachAnimeViewToMain();
    void this.animeView.webContents.loadURL('https://ani.gamer.com.tw');

    this.mainWin.on('resize', () => this.layoutAnimeView());
    this.mainWin.on('enter-full-screen', () => this.layoutAnimeView());
    this.mainWin.on('leave-full-screen', () => this.layoutAnimeView());

    // Pressing red X on the main window genuinely exits the entire app (never hides to tray).
    // If an active Whisper/update download is running, warn first before terminating child tasks.
    this.mainWin.on('close', (event) => {
      if (this.isQuitting || this.allowImmediateClose) {
        this.forceShutdownImmediately();
        return;
      }
      if (this.activeWhisperInstallProc || this.activeUpdateAbort) {
        event.preventDefault();
        void this.confirmAndExitApp(false);
        return;
      }
      this.forceShutdownImmediately();
    });

    this.mainWin.on('closed', () => {
      this.mainWin = null;
      if (!this.isQuitting) {
        this.isQuitting = true;
        app.quit();
      }
    });

    this.createSystemTray(iconPath);
    this.registerShortcuts();
    this.registerIPC();

    const recoveryNotice = this.settingsStore.getRecoveryNotice();
    if (recoveryNotice) {
      this.mainWin.webContents.once('did-finish-load', () => {
        this.sendError(recoveryNotice);
      });
    }
  }

  private createSystemTray(iconPath: string): void {
    if (this.tray || !fs.existsSync(iconPath)) return;
    try {
      const icon = nativeImage.createFromPath(iconPath);
      if (icon.isEmpty()) return;
      this.tray = new Tray(icon);
      this.tray.setToolTip(`${APP_NAME} v${app.getVersion()}`);
      this.tray.on('double-click', () => this.focusExistingMainWindow());

      const contextMenu = Menu.buildFromTemplate([
        { label: `${APP_NAME} v${app.getVersion()}`, enabled: false },
        { type: 'separator' },
        {
          label: '顯示主視窗',
          click: () => this.focusExistingMainWindow()
        },
        {
          label: '關於、更新與解除安裝…',
          click: () => {
            this.focusExistingMainWindow();
            this.mainWin?.webContents.send('anisub:open-management-tab');
          }
        },
        {
          label: '前往官方 GitHub Releases',
          click: () => {
            void shell.openExternal(OFFICIAL_RELEASES_URL);
          }
        },
        { type: 'separator' },
        {
          label: '結束應用程式',
          click: () => {
            void this.confirmAndExitApp(true);
          }
        }
      ]);
      this.tray.setContextMenu(contextMenu);
    } catch {
      this.tray = null;
    }
  }

  public async confirmAndExitApp(promptOnUnsavedHistory: boolean): Promise<{ canceled: boolean }> {
    const hasBusyDownload = Boolean(this.activeWhisperInstallProc || this.activeUpdateAbort);
    const hasUnsavedTranscript = promptOnUnsavedHistory && this.history.length > 0 && !this.historyExported;

    if ((hasBusyDownload || hasUnsavedTranscript) && this.mainWin && !this.mainWin.isDestroyed()) {
      const reasons: string[] = [];
      if (hasBusyDownload) {
        reasons.push('• 目前有正在進行的元件或更新下載作業，結束將會中止下載並清理暫存檔。');
      }
      if (hasUnsavedTranscript) {
        reasons.push(`• 本集尚有 ${this.history.length} 句日文逐字稿尚未匯出為 .srt 字幕檔。`);
      }

      const buttons = hasUnsavedTranscript
        ? ['先匯出逐字稿 (.srt)', '直接結束應用程式', '取消']
        : ['結束應用程式', '取消'];
      const cancelId = buttons.length - 1;

      const res = await dialog.showMessageBox(this.mainWin, {
        type: 'question',
        title: `結束 ${APP_NAME}`,
        message: `確定要結束 ${APP_NAME} 嗎？`,
        detail: `${reasons.join('\n')}\n\n結束將會完整停止背景播放視窗、音訊、OCR 與所有相關子程序。`,
        buttons,
        defaultId: 0,
        cancelId
      });

      if (res.response === cancelId) {
        return { canceled: true };
      }

      if (hasUnsavedTranscript && res.response === 0) {
        const exported = await this.exportHistoryDialog(this.history);
        if (!exported) {
          return { canceled: true };
        }
      }
    }

    this.allowImmediateClose = true;
    this.forceShutdownImmediately();
    if (this.mainWin && !this.mainWin.isDestroyed()) {
      this.mainWin.destroy();
    }
    app.quit();
    return { canceled: false };
  }

  public forceShutdownImmediately(): void {
    if (this.isQuitting) return;
    this.isQuitting = true;

    this.stopSubtitleLoop();
    this.clearPendingTimers();
    this.asrEngine.stop();
    this.refiner.abortAll();
    this.ocrAnalyzer.stop();

    if (this.activeUpdateAbort) {
      try {
        this.activeUpdateAbort.abort();
      } catch {
        // Ignore
      }
      this.activeUpdateAbort = null;
    }

    if (this.activeWhisperInstallProc) {
      try {
        this.activeWhisperInstallProc.kill();
      } catch {
        // Ignore
      }
      this.activeWhisperInstallProc = null;
    }

    if (this.tray) {
      try {
        this.tray.destroy();
      } catch {
        // Ignore
      }
      this.tray = null;
    }

    if (this.animeView) {
      try {
        this.animeView.webContents.setAudioMuted(true);
        void this.animeView.webContents.executeJavaScript(
          "document.querySelectorAll('video,audio').forEach(m=>{try{m.pause();m.muted=true;m.src='';}catch(e){}});"
        );
      } catch {
        // Ignore
      }
    }

    if (this.bgWin && !this.bgWin.isDestroyed()) {
      try {
        if (this.animeView) {
          this.bgWin.contentView.removeChildView(this.animeView);
        }
        this.bgWin.destroy();
      } catch {
        // Ignore
      }
      this.bgWin = null;
    }

    try {
      globalShortcut.unregisterAll();
    } catch {
      // Ignore
    }
  }

  private registerShortcuts(): void {
    this.mainWin?.webContents.on('before-input-event', (event, input) => {
      if (input.type !== 'keyDown') return;
      if (input.control && input.shift && input.key.toLowerCase() === 's') {
        event.preventDefault();
        this.mainWin?.webContents.send('anisub:shortcut-toggle-theater');
      } else if (input.control && input.key === ',') {
        event.preventDefault();
        this.mainWin?.webContents.send('anisub:shortcut-open-settings');
      } else if (input.key === 'F11') {
        event.preventDefault();
        if (this.mainWin) {
          this.mainWin.setFullScreen(!this.mainWin.isFullScreen());
        }
      }
    });
  }

  private attachAnimeViewToMain(): void {
    if (!this.mainWin || !this.animeView || this.mainWin.isDestroyed()) return;
    if (this.bgWin && !this.bgWin.isDestroyed()) {
      try {
        this.bgWin.contentView.removeChildView(this.animeView);
      } catch {
        // Ignore
      }
      this.bgWin.destroy();
      this.bgWin = null;
    }
    this.mainWin.contentView.addChildView(this.animeView);
    this.layoutAnimeView();
  }

  private layoutAnimeView(): void {
    if (!this.mainWin || !this.animeView || this.mode !== 'browsing' || this.mainWin.isDestroyed()) return;
    const [w, h] = this.mainWin.getContentSize();
    const topOffset = this.isWebFullscreen ? 0 : TOOLBAR_HEIGHT;
    this.animeView.setBounds({ x: 0, y: topOffset, width: Math.max(100, w), height: Math.max(100, h - topOffset) });
  }

  private moveAnimeViewToBackgroundCaptureWindow(): string {
    if (!this.mainWin || !this.animeView) {
      throw new Error('主視窗尚未初始化。');
    }

    try {
      this.mainWin.contentView.removeChildView(this.animeView);
    } catch {
      // Ignore
    }

    // Create a clean 16:9 1280x720 borderless backing capture window (off-taskbar, non-focusable, strictly behind mainWin!)
    // On Windows, WGC (`getMediaSourceId()`) captures active HWNDs with backgroundThrottling: false at full 1080p/720p!
    const mainBounds = this.mainWin.getBounds();
    const capW = 1280;
    const capH = 720;
    const bgX = mainBounds.x + Math.max(0, Math.floor((mainBounds.width - capW) / 2));
    const bgY = mainBounds.y + Math.max(0, Math.floor((mainBounds.height - capH) / 2));

    const bg = new BrowserWindow({
      x: bgX,
      y: bgY,
      width: capW,
      height: capH,
      frame: false,
      show: true,
      skipTaskbar: true,
      focusable: false,
      resizable: false,
      minimizable: false,
      maximizable: false,
      hasShadow: false,
      backgroundColor: '#000000',
      webPreferences: {
        backgroundThrottling: false
      }
    });
    bg.setIgnoreMouseEvents(true);
    bg.contentView.addChildView(this.animeView);
    this.animeView.setBounds({ x: 0, y: 0, width: capW, height: capH });
    this.bgWin = bg;

    // Keep mainWin strictly in front of bgWin
    this.mainWin.focus();
    this.mainWin.moveTop();

    return bg.getMediaSourceId();
  }

  // MARK: - Theater Lifecycle

  private async enterTheaterMode(): Promise<{ ok: boolean; error?: string; mediaSourceId?: string }> {
    if (this.mode === 'delayedTheater') {
      return { ok: true, mediaSourceId: this.bgWin?.getMediaSourceId() };
    }
    if (!this.animeView || !this.mainWin) {
      return { ok: false, error: '瀏覽器尚未就緒。' };
    }

    const cfg = this.settingsStore.get();
    try {
      this.clearPendingTimers();
      this.subtitleQueue.clear();
      this.activeScreenCue = null;
      this.recentScreenCues = [];
      this.refinedFingerprints.clear();
      this.preloadedCount = 0;
      this.refinedCount = 0;
      this.fallbackCount = 0;
      this.lastOCRText = '';
      this.lastSentSubKey = '';
      this.lastMonotonicClock = 0;
      this.isPaused = false;
      this.pauseStartSec = null;

      const mediaSourceId = this.moveAnimeViewToBackgroundCaptureWindow();

      this.animeView.webContents.send('anisub:cmd-theater-mode', {
        enabled: true,
        delaySeconds: cfg.lookAheadDelaySeconds,
        volume: cfg.theaterVolume
      });

      this.asrEngine.start();
      this.ocrAnalyzer.setEnabled(cfg.visionSyncEnabled);
      if (cfg.visionSyncEnabled) {
        this.ocrAnalyzer.start();
      }

      this.mode = 'delayedTheater';
      this.startSubtitleLoop();
      return { ok: true, mediaSourceId };
    } catch (err) {
      await this.exitTheaterMode();
      return { ok: false, error: err instanceof Error ? err.message : String(err) };
    }
  }

  private async exitTheaterMode(): Promise<void> {
    this.stopSubtitleLoop();
    this.clearPendingTimers();
    this.asrEngine.stop();
    this.refiner.abortAll();
    this.ocrAnalyzer.stop();

    if (this.animeView) {
      this.animeView.webContents.send('anisub:cmd-theater-mode', {
        enabled: false,
        delaySeconds: 0,
        volume: 1.0
      });
    }

    this.mode = 'browsing';
    this.isPaused = false;
    this.pauseStartSec = null;
    this.subtitleQueue.clear();
    this.activeScreenCue = null;
    this.recentScreenCues = [];
    this.refinedFingerprints.clear();
    this.lastOCRText = '';
    this.attachAnimeViewToMain();
    this.pushSubtitleDisplay(null, null);
  }

  private resetQueuesForSeek(): void {
    this.clearPendingTimers();
    this.subtitleQueue.clear();
    this.asrEngine.resetForSeek();
    this.ocrAnalyzer.reset();
    this.activeScreenCue = null;
    this.recentScreenCues = [];
    this.refinedFingerprints.clear();
    this.lastMonotonicClock = 0;
    this.lastSentSubKey = '';
    this.pushSubtitleDisplay(null, null);
  }

  private clearPendingTimers(): void {
    for (const t of this.pendingRefineTimers.values()) clearTimeout(t);
    this.pendingRefineTimers.clear();
    for (const t of this.pendingFallbackTimers.values()) clearTimeout(t);
    this.pendingFallbackTimers.clear();
  }

  // MARK: - Synchronized Monotonic Subtitle Clock Loop (30Hz)

  private startSubtitleLoop(): void {
    this.stopSubtitleLoop();
    this.subtitleTickTimer = setInterval(() => {
      if (this.mode !== 'delayedTheater' || this.isPaused) return;
      const cfg = this.settingsStore.get();
      const now = performance.now() / 1000;
      const displayTime = now - Math.max(1.0, cfg.lookAheadDelaySeconds);
      const rawClock = displayTime + cfg.subtitleSyncOffsetSeconds;
      const subtitleClock = Math.max(this.lastMonotonicClock, rawClock);
      this.lastMonotonicClock = subtitleClock;

      const activeLine = this.subtitleQueue.activeLine(subtitleClock);
      const autoBox =
        cfg.visionSyncEnabled && cfg.autoTrackScreenSubtitleBlur
          ? this.ocrAnalyzer.activeNormalizedBox(displayTime)
          : null;

      const key = `${activeLine?.id ?? ''}|${activeLine?.originalText ?? ''}|${autoBox ? `${autoBox.x.toFixed(3)},${autoBox.y.toFixed(3)},${autoBox.width.toFixed(3)},${autoBox.height.toFixed(3)}` : ''}`;
      if (key !== this.lastSentSubKey) {
        this.lastSentSubKey = key;
        this.pushSubtitleDisplay(activeLine, autoBox);
      }
    }, 33);
  }

  private stopSubtitleLoop(): void {
    if (this.subtitleTickTimer) {
      clearInterval(this.subtitleTickTimer);
      this.subtitleTickTimer = null;
    }
  }

  private pushSubtitleDisplay(line: SubtitleLine | null, autoBox: NormalizedRect | null): void {
    if (!this.mainWin || this.mainWin.isDestroyed()) return;
    this.mainWin.webContents.send('anisub:subtitle-display', {
      line,
      autoBox,
      preloadedCount: this.preloadedCount,
      refinedCount: this.refinedCount,
      fallbackCount: this.fallbackCount,
      ocrText: this.lastOCRText
    });
  }

  // MARK: - ASR + Vision OCR Fusion (Full D-Second Look-Ahead & Audio-First Priority!)

  private async handleASRResult(ev: ASRResultEvent): Promise<void> {
    if (this.mode !== 'delayedTheater') return;
    const cfg = this.settingsStore.get();
    const midTime = (ev.speechStartTime + ev.speechEndTime) / 2;
    const matchedCue = this.matchingScreenCue(midTime);

    if (cfg.visionSyncEnabled && cfg.screenContentStrategy === 'screenGuidedStrict' && !matchedCue) {
      return;
    }

    const single = selectStableSingleLine(ev.text, 26);
    if (!single) return;

    const analyzed = await this.furigana.analyze(single, cfg.annotateKatakana);
    let snappedStart = ev.speechStartTime;
    if (matchedCue && Math.abs(matchedCue.startTime - ev.speechStartTime) <= 0.75) {
      snappedStart = matchedCue.startTime;
    }
    const snappedEnd = matchedCue?.endTime ? Math.min(ev.speechEndTime + 0.25, matchedCue.endTime + 0.2) : ev.speechEndTime;

    this.subtitleQueue.removeScreenFallback(snappedStart);

    const line: SubtitleLine = {
      id: crypto.randomUUID(),
      timestampMs: Date.now(),
      originalText: single,
      rubySegments: analyzed.segments,
      fullHiragana: analyzed.fullHiragana,
      fullRomaji: analyzed.fullRomaji,
      translatedText: ev.translatedText,
      screenChineseHint: matchedCue?.text,
      isFinal: true
    };

    const resolvedID = this.subtitleQueue.insertFinalChunk(snappedStart, snappedEnd, line);
    this.preloadedCount++;
    this.appendHistory(line);

    if (cfg.visionSyncEnabled && matchedCue?.text) {
      this.scheduleLookAheadRefinement(resolvedID, matchedCue.text);
    }

    if (cfg.bilingualEnabled && !ev.translatedText) {
      void this.scheduleTranslation(resolvedID, single);
    }
  }

  private handleScreenOCREvent(ev: ScreenSubtitleEvent): void {
    if (this.mode !== 'delayedTheater') return;
    const cfg = this.settingsStore.get();
    if (!cfg.visionSyncEnabled) return;

    if (ev.changeKind === 'appeared') {
      this.lastOCRText = ev.text;
      const cue: ActiveScreenCue = {
        id: crypto.randomUUID(),
        startTime: ev.captureTime,
        endTime: null,
        text: ev.text,
        normalizedBox: ev.normalizedBox
      };
      this.activeScreenCue = cue;
      this.pushRecentCue(cue);
      this.scheduleMissedLineFallback(cue);
    } else if (ev.changeKind === 'changed') {
      this.lastOCRText = ev.text;
      if (this.activeScreenCue) {
        this.activeScreenCue.endTime = ev.captureTime;
        this.updateRecentCue(this.activeScreenCue);
      }
      this.subtitleQueue.sealEntriesStartedBefore(ev.captureTime - 0.5, ev.captureTime + 0.08);
      const next: ActiveScreenCue = {
        id: crypto.randomUUID(),
        startTime: ev.captureTime,
        endTime: null,
        text: ev.text,
        normalizedBox: ev.normalizedBox
      };
      this.activeScreenCue = next;
      this.pushRecentCue(next);
      this.scheduleMissedLineFallback(next);
    } else if (ev.changeKind === 'disappeared') {
      this.lastOCRText = '';
      if (this.activeScreenCue) {
        this.activeScreenCue.endTime = ev.captureTime;
        this.updateRecentCue(this.activeScreenCue);
      }
      this.subtitleQueue.sealEntriesStartedBefore(ev.captureTime - 0.35, ev.captureTime + 0.45);
      this.activeScreenCue = null;
    } else if (ev.changeKind === 'steady') {
      this.lastOCRText = ev.text;
      if (this.activeScreenCue) {
        if (ev.text.length > this.activeScreenCue.text.length) {
          this.activeScreenCue.text = ev.text;
          this.updateRecentCue(this.activeScreenCue);
        }
        this.activeScreenCue.normalizedBox = ev.normalizedBox;
      }
    }
  }

  /**
   * Exploits the full `D`-second look-ahead buffer: waits until `startTime + (D - 1.45s)` so we have
   * Past + Current + FUTURE Chinese subtitles to resolve reversed Chinese/Japanese word order cleanly!
   */
  private scheduleLookAheadRefinement(entryID: string, fallbackZH: string): void {
    const cfg = this.settingsStore.get();
    if (!cfg.visionSyncEnabled || cfg.subtitleRefinementMode === 'timingOnly') return;
    if (this.pendingRefineTimers.has(entryID)) return;

    const entry = this.subtitleQueue.entry(entryID);
    const entryStart = entry?.startTime ?? performance.now() / 1000;
    const headroom = Math.max(0.65, cfg.lookAheadDelaySeconds - 1.45);
    const targetWall = entryStart + Math.min(3.5, headroom);
    const waitMs = Math.max(150, Math.min(2600, Math.round((targetWall - performance.now() / 1000) * 1000)));

    const timer = setTimeout(() => {
      this.pendingRefineTimers.delete(entryID);
      void this.runLookAheadRefinement(entryID, fallbackZH);
    }, waitMs);
    this.pendingRefineTimers.set(entryID, timer);
  }

  private async runLookAheadRefinement(entryID: string, fallbackZH: string): Promise<void> {
    if (this.mode !== 'delayedTheater') return;
    const cfg = this.settingsStore.get();
    const latest = this.subtitleQueue.entry(entryID);
    if (!latest) return;

    const win = this.chineseContextWindow(latest.startTime);
    const currZH = win.current ?? fallbackZH;
    if (!currZH) return;

    const fp = `${latest.line.originalText}|${win.prev ?? ''}|${currZH}|${win.next ?? ''}`;
    if (this.refinedFingerprints.get(entryID) === fp) return;

    const apiKey = cfg.cloudProvider === 'gemini' ? cfg.geminiAPIKey : cfg.openAIAPIKey;
    const model = cfg.cloudProvider === 'gemini' ? cfg.geminiModel : cfg.openAIModel;

    const improved = await this.refiner.refine({
      entryID,
      asrJapanese: latest.line.originalText,
      screenChinese: currZH,
      previousChinese: win.prev,
      nextChinese: win.next,
      mode: cfg.subtitleRefinementMode,
      cloudProvider: cfg.cloudProvider,
      apiKey,
      model,
      baseURL: cfg.cloudBaseURL
    });
    if (!improved || this.mode !== 'delayedTheater') return;

    const single = selectStableSingleLine(improved, 26);
    if (!single) return;
    this.refinedFingerprints.set(entryID, `${single}|${win.prev ?? ''}|${currZH}|${win.next ?? ''}`);

    const analyzed = await this.furigana.analyze(single, cfg.annotateKatakana);
    const upgraded = this.subtitleQueue.applyVisionRefinement(
      entryID,
      single,
      analyzed.segments,
      analyzed.fullHiragana,
      analyzed.fullRomaji,
      currZH
    );
    if (upgraded) {
      this.refinedCount++;
      const hIdx = this.history.findIndex((h) => h.id === entryID);
      if (hIdx >= 0) {
        this.history[hIdx] = upgraded;
        this.pushHistory();
      }
    }
  }

  private scheduleMissedLineFallback(cue: ActiveScreenCue): void {
    const cfg = this.settingsStore.get();
    if (!cfg.visionSyncEnabled || cfg.screenContentStrategy === 'audioOnly') return;
    const waitSec = Math.max(1.2, Math.min(3.3, cfg.lookAheadDelaySeconds - 1.55));
    const timer = setTimeout(() => {
      this.pendingFallbackTimers.delete(cue.id);
      void this.runMissedLineFallback(cue.id);
    }, Math.round(waitSec * 1000));
    this.pendingFallbackTimers.set(cue.id, timer);
  }

  private async runMissedLineFallback(cueID: string): Promise<void> {
    if (this.mode !== 'delayedTheater') return;
    const cfg = this.settingsStore.get();
    const cue = this.recentScreenCues.find((c) => c.id === cueID);
    if (!cue) return;

    const end = cue.endTime ?? cue.startTime + 2.6;
    if (this.subtitleQueue.hasAudioEntry(cue.startTime - 0.3, end + 0.3)) return;

    const apiKey = cfg.cloudProvider === 'gemini' ? cfg.geminiAPIKey : cfg.openAIAPIKey;
    const model = cfg.cloudProvider === 'gemini' ? cfg.geminiModel : cfg.openAIModel;
    const generated = await this.refiner.generateJapaneseFromScreenChinese({
      cueID,
      screenChinese: cue.text,
      mode: cfg.subtitleRefinementMode,
      cloudProvider: cfg.cloudProvider,
      apiKey,
      model,
      baseURL: cfg.cloudBaseURL
    });
    if (!generated || this.mode !== 'delayedTheater') return;

    const latestCue = this.recentScreenCues.find((c) => c.id === cueID) ?? cue;
    const finalEnd = latestCue.endTime ?? latestCue.startTime + 2.6;
    if (this.subtitleQueue.hasAudioEntry(latestCue.startTime - 0.3, finalEnd + 0.3)) return;

    const single = selectStableSingleLine(generated, 26);
    if (!single) return;
    const analyzed = await this.furigana.analyze(single, cfg.annotateKatakana);
    const line: SubtitleLine = {
      id: cueID,
      timestampMs: Date.now(),
      originalText: single,
      rubySegments: analyzed.segments,
      fullHiragana: analyzed.fullHiragana,
      fullRomaji: analyzed.fullRomaji,
      screenChineseHint: latestCue.text,
      isVisionRefined: true,
      isScreenFallback: true,
      isFinal: true
    };
    this.subtitleQueue.insertScreenFallback(latestCue.startTime, Math.max(latestCue.startTime + 1.6, finalEnd + 0.15), line);
    this.fallbackCount++;
    this.preloadedCount++;
    this.appendHistory(line);
  }

  private async scheduleTranslation(entryID: string, japanese: string): Promise<void> {
    const cfg = this.settingsStore.get();
    const apiKey = cfg.cloudProvider === 'gemini' ? cfg.geminiAPIKey : cfg.openAIAPIKey;
    const model = cfg.cloudProvider === 'gemini' ? cfg.geminiModel : cfg.openAIModel;
    const zh = await this.refiner.translateJaToZhHant({
      japanese,
      cloudProvider: cfg.cloudProvider,
      apiKey,
      model,
      baseURL: cfg.cloudBaseURL
    });
    if (zh) {
      this.subtitleQueue.attachTranslation(entryID, zh);
      const idx = this.history.findIndex((h) => h.id === entryID);
      if (idx >= 0) {
        this.history[idx] = { ...this.history[idx], translatedText: zh };
        this.pushHistory();
      }
    }
  }

  private pushRecentCue(cue: ActiveScreenCue): void {
    this.recentScreenCues.push(cue);
    if (this.recentScreenCues.length > 30) {
      this.recentScreenCues.splice(0, this.recentScreenCues.length - 30);
    }
  }

  private updateRecentCue(cue: ActiveScreenCue): void {
    const idx = this.recentScreenCues.findIndex((c) => c.id === cue.id);
    if (idx >= 0) this.recentScreenCues[idx] = { ...cue };
  }

  private matchingScreenCue(time: number): ActiveScreenCue | null {
    if (this.activeScreenCue && time >= this.activeScreenCue.startTime - 0.55) {
      return this.activeScreenCue;
    }
    for (let i = this.recentScreenCues.length - 1; i >= 0; i--) {
      const c = this.recentScreenCues[i];
      const end = c.endTime ?? c.startTime + 5.0;
      if (time >= c.startTime - 0.55 && time <= end + 0.45) return c;
    }
    return null;
  }

  private chineseContextWindow(timestamp: number): { prev?: string; current?: string; next?: string } {
    if (this.recentScreenCues.length === 0) return {};
    let bestIdx = -1;
    let bestDist = Infinity;
    for (let i = 0; i < this.recentScreenCues.length; i++) {
      const c = this.recentScreenCues[i];
      const end = c.endTime ?? c.startTime + 4.0;
      if (timestamp >= c.startTime - 0.5 && timestamp <= end + 0.35) {
        bestIdx = i;
        break;
      }
      const d = Math.abs(c.startTime - timestamp);
      if (d < bestDist && d <= 2.2) {
        bestDist = d;
        bestIdx = i;
      }
    }
    if (bestIdx < 0) return {};
    return {
      prev: bestIdx > 0 ? this.recentScreenCues[bestIdx - 1].text : undefined,
      current: this.recentScreenCues[bestIdx].text,
      next: bestIdx + 1 < this.recentScreenCues.length ? this.recentScreenCues[bestIdx + 1].text : undefined
    };
  }

  private appendHistory(line: SubtitleLine): void {
    if (this.history[this.history.length - 1]?.originalText !== line.originalText) {
      this.history.push(line);
      this.historyExported = false;
      if (this.history.length > 500) this.history.splice(0, this.history.length - 500);
      this.pushHistory();
    }
  }

  private async exportHistoryDialog(lines: SubtitleLine[]): Promise<boolean> {
    if (!this.mainWin || this.mainWin.isDestroyed() || lines.length === 0) return false;
    const cfg = this.settingsStore.get();
    const defaultExportPath = path.join(app.getPath('documents'), 'AniSub_日文字幕.srt');
    const res = await dialog.showSaveDialog(this.mainWin, {
      defaultPath: defaultExportPath,
      filters: [{ name: 'SRT Subtitle', extensions: ['srt'] }]
    });
    if (res.canceled || !res.filePath) return false;
    const srt = exportLinesToSRT(lines, cfg.furiganaMode !== 'off', cfg.bilingualEnabled);
    fs.writeFileSync(res.filePath, srt, 'utf8');
    this.historyExported = true;
    return true;
  }

  private async buildAppRuntimeInfo(): Promise<AppRuntimeInfo> {
    const localAppData = process.env.LOCALAPPDATA ?? path.join(os.homedir(), 'AppData', 'Local');
    const registeredUninstaller = await resolveRegisteredUninstaller(path.dirname(process.execPath), app.isPackaged);
    const paths = resolveAppManagedPaths({
      execPath: process.execPath,
      isPackaged: app.isPackaged,
      appDataDir: app.getPath('appData'),
      localAppDataDir: localAppData,
      documentsDir: app.getPath('documents'),
      uninstallerOverride: registeredUninstaller
    });

    const isInstalledBuild = app.isPackaged && Boolean(paths.uninstallerPath);
    let launchAtLogin = false;
    if (process.platform === 'win32' && app.isPackaged) {
      try {
        launchAtLogin = Boolean(app.getLoginItemSettings({ path: process.execPath }).openAtLogin);
      } catch {
        launchAtLogin = false;
      }
    }

    return {
      appName: APP_NAME,
      version: app.getVersion(),
      publisher: APP_PUBLISHER,
      appId: APP_ID,
      uninstallGuid: APP_UNINSTALL_GUID,
      arch: process.arch,
      platform: process.platform,
      isPackaged: app.isPackaged,
      isInstalledBuild,
      runningFromUnsafeLocation: isRunningFromTempOrDownloads(process.execPath, app.isPackaged),
      launchAtLogin,
      canToggleLaunchAtLogin: process.platform === 'win32' && app.isPackaged,
      canUninstall: process.platform === 'win32' && Boolean(paths.uninstallerPath),
      officialReleasesUrl: OFFICIAL_RELEASES_URL,
      paths,
      settingsRecoveryNotice: this.settingsStore.getRecoveryNotice()
    };
  }

  private async handleUninstallRequest(fullClean: boolean): Promise<UninstallActionResult> {
    if (process.platform !== 'win32') {
      return { ok: false, message: '解除安裝功能僅適用於 Windows 正式安裝版。' };
    }

    const info = await this.buildAppRuntimeInfo();
    if (!info.paths.uninstallerPath || !fs.existsSync(info.paths.uninstallerPath)) {
      return {
        ok: false,
        message: '目前為開發模式或找不到官方解除安裝程式（Uninstall AniSub.exe），請至 Windows「設定 → 應用程式 → 已安裝的應用程式」操作。'
      };
    }

    if (!this.mainWin || this.mainWin.isDestroyed()) {
      return { ok: false, message: '主視窗不可用，無法顯示確認對話框。' };
    }

    const title = fullClean ? `完整卸載 ${APP_NAME} 並清除資料` : `解除安裝 ${APP_NAME}`;
    const detail = fullClean
      ? [
          `將啟動官方解除安裝程式移除 ${APP_NAME} 應用程式、桌面與開始功能表捷徑、開機自啟項目與 Windows 已安裝應用程式註冊。`,
          '',
          '同時會清除以下僅屬於 AniSub 的私有資料夾：',
          `• ${info.paths.roamingDataDir}（設定檔、加密 API Key、內建瀏覽器快取與登入狀態）`,
          `• ${info.paths.localDataDir}（透過 AniSub 下載的本機 Whisper 執行檔與模型、更新暫存）`,
          '',
          '不會刪除您自行匯出或建立的 .srt 等個人文件，也不會影響其他應用程式。',
          '按下確認後本程式將自動關閉並交由官方解除安裝程式執行。'
        ].join('\n')
      : [
          `將啟動官方解除安裝程式移除 ${APP_NAME} 應用程式、桌面與開始功能表捷徑、開機自啟項目與 Windows 已安裝應用程式註冊。`,
          '',
          `一般解除安裝預設會保留您的設定、登入狀態與本機 Whisper 模型（位於 ${info.paths.roamingDataDir} 與 ${info.paths.localDataDir}）。`,
          '按下確認後本程式將自動關閉並交由官方解除安裝程式執行。'
        ].join('\n');

    const confirm1 = await dialog.showMessageBox(this.mainWin, {
      type: fullClean ? 'warning' : 'question',
      title,
      message: fullClean ? `確定要完整卸載 ${APP_NAME} 並清除所有 App 私有資料嗎？` : `確定要解除安裝 ${APP_NAME} 嗎？`,
      detail,
      buttons: [fullClean ? '繼續（需再次確認清除資料）' : '啟動解除安裝程式', '取消'],
      defaultId: 1,
      cancelId: 1
    });

    if (confirm1.response !== 0) {
      return { ok: false, canceled: true, message: '已取消解除安裝。' };
    }

    if (fullClean) {
      const confirm2 = await dialog.showMessageBox(this.mainWin, {
        type: 'warning',
        title: '最後確認：清除 AniSub 私有資料',
        message: '此動作無法復原，確定一併移除 AniSub 的設定、快取與本機 Whisper 模型？',
        detail: `將刪除：\n• ${info.paths.roamingDataDir}\n• ${info.paths.localDataDir}\n\n個人文件夾（例如「文件」中的 .srt 字幕）將完整保留。`,
        buttons: ['確認完整卸載並清除資料', '取消'],
        defaultId: 1,
        cancelId: 1
      });
      if (confirm2.response !== 0) {
        return { ok: false, canceled: true, message: '已取消完整卸載。' };
      }
    }

    try {
      const args = buildUninstallArgs(fullClean);
      launchDetachedWindowsExecutable(info.paths.uninstallerPath, args);
      this.allowImmediateClose = true;
      this.forceShutdownImmediately();
      if (this.mainWin && !this.mainWin.isDestroyed()) {
        this.mainWin.destroy();
      }
      app.quit();
      return { ok: true, message: '已啟動官方解除安裝程式，AniSub 正在關閉。' };
    } catch (err) {
      return {
        ok: false,
        message: `無法啟動官方解除安裝程式：${err instanceof Error ? err.message : String(err)}`
      };
    }
  }

  private pushHistory(): void {
    if (!this.mainWin || this.mainWin.isDestroyed()) return;
    this.mainWin.webContents.send('anisub:history-update', this.history);
  }

  private sendError(msg: string | null): void {
    if (!this.mainWin || this.mainWin.isDestroyed()) return;
    this.mainWin.webContents.send('anisub:toast-error', msg);
  }

  // MARK: - IPC Registration

  private registerIPC(): void {
    ipcMain.handle('anisub:nav-load', (_e, rawUrl: string) => {
      let url = rawUrl.trim();
      if (!url) return;
      if (!url.includes('://')) url = 'https://' + url;
      void this.animeView?.webContents.loadURL(url);
    });
    ipcMain.handle('anisub:nav-back', () => this.animeView?.webContents.navigationHistory.goBack());
    ipcMain.handle('anisub:nav-forward', () => this.animeView?.webContents.navigationHistory.goForward());
    ipcMain.handle('anisub:nav-reload', () => this.animeView?.webContents.reload());
    ipcMain.handle('anisub:nav-home', () => void this.animeView?.webContents.loadURL('https://ani.gamer.com.tw'));
    ipcMain.handle('anisub:exit-web-fs', () => this.animeView?.webContents.send('anisub:cmd-exit-web-fs'));

    ipcMain.handle('anisub:enter-theater', () => this.enterTheaterMode());
    ipcMain.handle('anisub:exit-theater', () => this.exitTheaterMode());

    ipcMain.handle('anisub:toggle-pause', () => {
      if (this.mode !== 'delayedTheater') return false;
      if (this.isPaused) {
        const now = performance.now() / 1000;
        if (this.pauseStartSec !== null) {
          const delta = now - this.pauseStartSec;
          this.subtitleQueue.shiftTimestamps(delta);
          this.ocrAnalyzer.shiftTimestamps(delta);
          if (this.activeScreenCue) {
            this.activeScreenCue.startTime += delta;
            if (this.activeScreenCue.endTime !== null) this.activeScreenCue.endTime += delta;
          }
          for (const c of this.recentScreenCues) {
            c.startTime += delta;
            if (c.endTime !== null) c.endTime += delta;
          }
          if (this.lastMonotonicClock > 0) this.lastMonotonicClock += delta;
          this.pauseStartSec = null;
        }
        this.isPaused = false;
      } else {
        this.isPaused = true;
        this.pauseStartSec = performance.now() / 1000;
      }
      this.animeView?.webContents.send('anisub:cmd-pause', this.isPaused);
      return this.isPaused;
    });

    ipcMain.handle('anisub:seek-delta', (_e, delta: number) => {
      if (this.mode !== 'delayedTheater') return;
      this.animeView?.webContents.send('anisub:cmd-seek-delta', delta);
      this.resetQueuesForSeek();
    });

    ipcMain.handle('anisub:seek-absolute', (_e, target: number) => {
      if (this.mode !== 'delayedTheater') return;
      this.animeView?.webContents.send('anisub:cmd-seek-abs', target);
      this.resetQueuesForSeek();
    });

    ipcMain.handle('anisub:set-rate', (_e, rate: number) => {
      this.animeView?.webContents.send('anisub:cmd-rate', rate);
    });

    ipcMain.handle('anisub:set-volume', (_e, vol: number) => {
      this.settingsStore.update({ theaterVolume: vol });
      this.animeView?.webContents.send('anisub:cmd-set-volume', vol);
    });

    ipcMain.handle('anisub:toggle-danmaku', () => {
      this.animeView?.webContents.send('anisub:cmd-danmaku');
    });

    ipcMain.handle('anisub:select-episode', async (_e, ep: AnimeEpisodeItem) => {
      if (this.mode === 'delayedTheater') {
        await this.exitTheaterMode();
      }
      if (ep.urlString) {
        void this.animeView?.webContents.loadURL(ep.urlString);
      }
    });

    ipcMain.handle('anisub:toggle-fullscreen', () => {
      if (this.mainWin) {
        this.mainWin.setFullScreen(!this.mainWin.isFullScreen());
      }
    });

    ipcMain.handle('anisub:get-settings', () => this.settingsStore.get());
    ipcMain.handle('anisub:update-settings', (_e, patch: Partial<AniSubSettings>) => {
      const updated = this.settingsStore.update(patch);
      if (patch.subtitleSyncOffsetSeconds !== undefined) {
        this.lastMonotonicClock = 0;
      }
      if (patch.lookAheadDelaySeconds !== undefined && this.mode === 'delayedTheater') {
        this.animeView?.webContents.send('anisub:cmd-set-delay', updated.lookAheadDelaySeconds);
      }
      if (patch.theaterVolume !== undefined && this.mode === 'delayedTheater') {
        this.animeView?.webContents.send('anisub:cmd-set-volume', updated.theaterVolume);
      }
      if (patch.visionSyncEnabled !== undefined) {
        this.ocrAnalyzer.setEnabled(updated.visionSyncEnabled);
        if (this.mode === 'delayedTheater') {
          if (updated.visionSyncEnabled) this.ocrAnalyzer.start();
          else this.ocrAnalyzer.stop();
        }
      }
      return updated;
    });

    ipcMain.handle('anisub:detect-whisper', () => detectWindowsWhisper());

    ipcMain.handle('anisub:pick-file', async (_e, kind: 'whisperCLI' | 'whisperModel' | 'srt') => {
      if (!this.mainWin) return null;
      const filters =
        kind === 'whisperCLI'
          ? [{ name: 'Executable', extensions: ['exe'] }]
          : kind === 'whisperModel'
            ? [{ name: 'GGML Model', extensions: ['bin'] }]
            : [{ name: 'Subtitle', extensions: ['srt', 'vtt'] }];
      const res = await dialog.showOpenDialog(this.mainWin, { properties: ['openFile'], filters });
      return res.canceled ? null : res.filePaths[0] ?? null;
    });

    ipcMain.handle('anisub:install-whisper', async () => {
      if (process.platform !== 'win32') {
        return { ok: false, message: '一鍵安裝腳本僅支援 Windows 系統。' };
      }
      if (this.activeWhisperInstallProc) {
        return { ok: false, message: 'Whisper 元件正在下載安裝中，請稍候完成。' };
      }
      const script = app.isPackaged
        ? path.join(process.resourcesPath, 'scripts', 'install_whisper.ps1')
        : path.resolve(__dirname, '..', '..', 'Scripts', 'install_whisper.ps1');
      if (!fs.existsSync(script)) {
        return { ok: false, message: '找不到 Scripts/install_whisper.ps1。' };
      }

      if (this.mainWin && !this.mainWin.isDestroyed()) {
        const localAppData = process.env.LOCALAPPDATA ?? path.join(os.homedir(), 'AppData', 'Local');
        const targetDir = path.join(localAppData, APP_NAME, 'whisper');
        const consent = await dialog.showMessageBox(this.mainWin, {
          type: 'info',
          title: '下載並安裝本機 Whisper 離線語音元件',
          message: '即將下載第三方開源離線語音辨識元件（約 574 MB），是否繼續？',
          detail: [
            '用途：提供 100% 本機離線日文語音轉文字（不須上傳音訊至雲端）。',
            '',
            '下載來源（HTTPS）：',
            `• whisper.cpp Windows x64 執行檔：${OFFICIAL_WHISPER_RELEASES_URL}`,
            `• 日文語音模型（ggml-large-v3-turbo-q5_0.bin）：${OFFICIAL_WHISPER_MODEL_URL}`,
            '',
            `安裝位置：${targetDir}`,
            '下載過程將驗證官方 SHA-256 雜湊值與檔案格式；若下載失敗會自動清理暫存檔。'
          ].join('\n'),
          buttons: ['開始下載並驗證安裝', '取消'],
          defaultId: 0,
          cancelId: 1
        });
        if (consent.response !== 0) {
          return { ok: false, message: '已取消下載本機 Whisper 元件。' };
        }
      }

      return new Promise<{ ok: boolean; message: string }>((resolve) => {
        const child = execFile(
          'powershell.exe',
          ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script],
          { timeout: 600_000, windowsHide: true },
          (err, stdout, stderr) => {
            if (this.activeWhisperInstallProc === child) {
              this.activeWhisperInstallProc = null;
            }
            if (err) {
              resolve({ ok: false, message: (stderr || stdout || err.message).trim() });
            } else {
              const detected = detectWindowsWhisper();
              if (detected.cliPath || detected.modelPath) {
                this.settingsStore.update({
                  whisperCLIPath: detected.cliPath,
                  whisperModelPath: detected.modelPath
                });
              }
              resolve({ ok: true, message: stdout.trim() || '本機 Whisper 安裝並驗證完成！' });
            }
          }
        );
        this.activeWhisperInstallProc = child;
      });
    });

    ipcMain.handle('anisub:export-srt', async (_e, lines: SubtitleLine[]) => {
      return this.exportHistoryDialog(lines);
    });

    ipcMain.handle('anisub:load-srt', async (_e, filePath: string) => {
      try {
        const raw = fs.readFileSync(filePath, 'utf8');
        const cfg = this.settingsStore.get();
        this.srtCues = await parseSRTOrVTT(raw, this.furigana, cfg.annotateKatakana);
        return { ok: true, cueCount: this.srtCues.length };
      } catch (err) {
        return { ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    });

    ipcMain.handle('anisub:clear-history', () => {
      this.history = [];
      this.historyExported = true;
      this.pushHistory();
    });

    ipcMain.handle('anisub:get-app-info', () => this.buildAppRuntimeInfo());

    ipcMain.handle('anisub:set-launch-at-login', (_e, enabled: boolean) => {
      if (process.platform !== 'win32' || !app.isPackaged) {
        return {
          ok: false,
          launchAtLogin: false,
          message: '開機自動啟動僅能在 Windows 正式安裝版中切換。'
        };
      }
      try {
        app.setLoginItemSettings({
          openAtLogin: Boolean(enabled),
          path: process.execPath
        });
        const actual = Boolean(app.getLoginItemSettings({ path: process.execPath }).openAtLogin);
        return { ok: true, launchAtLogin: actual };
      } catch (err) {
        return {
          ok: false,
          launchAtLogin: false,
          message: `設定開機自啟動失敗：${err instanceof Error ? err.message : String(err)}`
        };
      }
    });

    ipcMain.handle('anisub:open-releases', async (_e, rawUrl?: string) => {
      const target = rawUrl && isApprovedReleasesPageURL(rawUrl) ? rawUrl : OFFICIAL_RELEASES_URL;
      await shell.openExternal(target);
    });

    ipcMain.handle('anisub:check-updates', async () => {
      return checkForOfficialUpdate(app.getVersion());
    });

    ipcMain.handle(
      'anisub:download-update',
      async (_e, payload: { downloadUrl: string; expectedSha256: string | null }): Promise<UpdateDownloadResult> => {
        if (process.platform !== 'win32') {
          return { ok: false, message: 'Windows 安裝包更新僅適用於 Windows 系統。' };
        }
        if (this.activeUpdateAbort) {
          return { ok: false, message: '更新安裝包正在下載中，請稍候完成。' };
        }
        const info = await this.buildAppRuntimeInfo();
        const abort = new AbortController();
        this.activeUpdateAbort = abort;
        try {
          const dl = await downloadVerifiedSetupInstaller({
            downloadUrl: payload.downloadUrl,
            expectedSha256: payload.expectedSha256,
            stagingDir: info.paths.updateStagingDir,
            currentVersion: app.getVersion(),
            signal: abort.signal
          });
          if (!dl.ok || !dl.installerPath) {
            return { ok: false, message: dl.message };
          }

          if (this.mainWin && !this.mainWin.isDestroyed()) {
            const confirm = await dialog.showMessageBox(this.mainWin, {
              type: 'info',
              title: `升級 ${APP_NAME}`,
              message: '新版官方安裝包已通過 SHA-256 驗證，是否立即關閉本程式並啟動升級？',
              detail: [
                `已驗證 SHA-256：${dl.verifiedSha256}`,
                `安裝包路徑：${dl.installerPath}`,
                '',
                '升級過程會自動保留您的設定、加密 API Key、登入狀態與本機 Whisper 模型。'
              ].join('\n'),
              buttons: ['立即啟動升級安裝包', '稍後再更新'],
              defaultId: 0,
              cancelId: 1
            });
            if (confirm.response !== 0) {
              return {
                ok: true,
                verifiedSha256: dl.verifiedSha256,
                installerPath: dl.installerPath,
                launched: false,
                message: `新版安裝包已驗證並保存在 ${dl.installerPath}，您可稍後再升級。`
              };
            }
          }

          launchDetachedWindowsExecutable(dl.installerPath, []);
          this.allowImmediateClose = true;
          this.forceShutdownImmediately();
          if (this.mainWin && !this.mainWin.isDestroyed()) {
            this.mainWin.destroy();
          }
          app.quit();
          return {
            ok: true,
            verifiedSha256: dl.verifiedSha256,
            installerPath: dl.installerPath,
            launched: true,
            message: '已啟動官方安裝包，AniSub 正在關閉以完成原地升級。'
          };
        } finally {
          if (this.activeUpdateAbort === abort) {
            this.activeUpdateAbort = null;
          }
        }
      }
    );

    ipcMain.handle('anisub:request-exit', () => this.confirmAndExitApp(true));

    ipcMain.handle('anisub:request-uninstall', (_e, fullClean: boolean) => this.handleUninstallRequest(Boolean(fullClean)));

    // Inbound messages from anime-preload.ts & renderer
    ipcMain.on('anisub:audio-pcm', (_e, data: { samples: Float32Array; captureTime: number }) => {
      if (this.mode !== 'delayedTheater' || this.isPaused) return;
      const arr = data.samples instanceof Float32Array ? data.samples : new Float32Array(data.samples);
      this.asrEngine.appendPCM(arr, data.captureTime);
    });

    ipcMain.on('anisub:ocr-strip', (_e, data: { captureTime: number; pngBase64: string }) => {
      if (this.mode !== 'delayedTheater' || this.isPaused) return;
      this.ocrAnalyzer.submitStripPNG(data.pngBase64, data.captureTime);
    });

    ipcMain.on('anisub:telemetry', (_e, telemetry: WebVideoTelemetry) => {
      this.latestTelemetry = telemetry;
      if (this.mainWin && !this.mainWin.isDestroyed()) {
        this.mainWin.webContents.send('anisub:telemetry', telemetry);
      }
      // Browse-mode external .srt sync
      if (this.mode === 'browsing' && this.srtCues.length > 0 && telemetry.hasVideo) {
        const t = telemetry.currentTime;
        const hit = this.srtCues.find((c) => t >= c.startSec && t <= c.endSec) ?? null;
        this.pushSubtitleDisplay(hit?.line ?? null, null);
      }
    });

    ipcMain.on('anisub:metadata', (_e, meta: AnimePageMetadata) => {
      this.latestMetadata = meta;
      if (this.mainWin && !this.mainWin.isDestroyed()) {
        this.mainWin.webContents.send('anisub:metadata', meta);
      }
    });

    ipcMain.on('anisub:web-fs-changed', (_e, active: boolean) => {
      this.isWebFullscreen = active;
      this.layoutAnimeView();
      if (this.mainWin && !this.mainWin.isDestroyed()) {
        this.mainWin.webContents.send('anisub:web-fs', active);
      }
    });
  }
}

// Enforce deterministic per-user AppData path (%APPDATA%\AniSub) across dev and packaged builds
app.setName(APP_NAME);
app.setPath('userData', path.join(app.getPath('appData'), APP_NAME));

// Allow autoplay without user gesture & prevent GPU background throttling on Windows
app.commandLine.appendSwitch('autoplay-policy', 'no-user-gesture-required');
app.commandLine.appendSwitch('disable-renderer-backgrounding');
app.commandLine.appendSwitch('disable-background-timer-throttling');

// Single-instance lock: launching the shortcut again brings the existing window to front
const gotSingleInstanceLock = app.requestSingleInstanceLock();
if (!gotSingleInstanceLock) {
  app.quit();
} else {
  const controller = new AniSubWindowsController();

  app.on('second-instance', () => {
    controller.focusExistingMainWindow();
  });

  app.whenReady().then(() => {
    controller.createMainWindow();
  });

  app.on('before-quit', () => {
    controller.forceShutdownImmediately();
  });

  app.on('window-all-closed', () => {
    controller.forceShutdownImmediately();
    app.quit();
  });
}
