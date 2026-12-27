import { execFile } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import {
  app,
  BrowserWindow,
  dialog,
  globalShortcut,
  ipcMain,
  Menu,
  WebContentsView
} from 'electron';
import {
  AnimeEpisodeItem,
  AnimePageMetadata,
  AniSubMode,
  AniSubSettings,
  NormalizedRect,
  ScreenSubtitleEvent,
  SubtitleLine,
  WebVideoTelemetry
} from '../shared/types';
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

  private readonly settingsStore = new SettingsStore();
  private readonly furigana = new JapaneseFuriganaService();
  private readonly subtitleQueue = new TimedSubtitleQueue();
  private readonly refiner: VisionGuidedSubtitleRefiner;
  private readonly asrEngine: WindowsASREngine;
  private readonly ocrAnalyzer: WindowsScreenSubtitleAnalyzer;

  private mode: AniSubMode = 'browsing';
  private isPaused = false;
  private isWebFullscreen = false;
  private isQuitting = false;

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

  public createMainWindow(): void {
    const iconPath = path.resolve(__dirname, '..', '..', 'Resources', 'icon.ico');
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

    // Pressing red X on the main window IMMEDIATELY cleans up bgWin, OCR, ASR and exits the entire app!
    this.mainWin.on('close', () => {
      this.forceShutdownImmediately();
    });

    this.mainWin.on('closed', () => {
      this.mainWin = null;
      if (!this.isQuitting) {
        this.isQuitting = true;
        app.quit();
      }
    });

    this.registerShortcuts();
    this.registerIPC();
  }

  public forceShutdownImmediately(): void {
    if (this.isQuitting) return;
    this.isQuitting = true;

    this.stopSubtitleLoop();
    this.clearPendingTimers();
    this.asrEngine.stop();
    this.ocrAnalyzer.stop();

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
      if (this.history.length > 500) this.history.splice(0, this.history.length - 500);
      this.pushHistory();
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
      const script = app.isPackaged
        ? path.join(process.resourcesPath, 'scripts', 'install_whisper.ps1')
        : path.resolve(__dirname, '..', '..', 'Scripts', 'install_whisper.ps1');
      if (!fs.existsSync(script)) {
        return { ok: false, message: '找不到 Scripts/install_whisper.ps1。' };
      }
      return new Promise<{ ok: boolean; message: string }>((resolve) => {
        execFile(
          'powershell.exe',
          ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script],
          { timeout: 300_000 },
          (err, stdout, stderr) => {
            if (err) {
              resolve({ ok: false, message: stderr || err.message });
            } else {
              const detected = detectWindowsWhisper();
              if (detected.cliPath || detected.modelPath) {
                this.settingsStore.update({
                  whisperCLIPath: detected.cliPath,
                  whisperModelPath: detected.modelPath
                });
              }
              resolve({ ok: true, message: stdout.trim() || '本機 Whisper 安裝完成！' });
            }
          }
        );
      });
    });

    ipcMain.handle('anisub:export-srt', async (_e, lines: SubtitleLine[]) => {
      if (!this.mainWin || lines.length === 0) return false;
      const cfg = this.settingsStore.get();
      const res = await dialog.showSaveDialog(this.mainWin, {
        defaultPath: 'AniSub_日文字幕.srt',
        filters: [{ name: 'SRT Subtitle', extensions: ['srt'] }]
      });
      if (res.canceled || !res.filePath) return false;
      const srt = exportLinesToSRT(lines, cfg.furiganaMode !== 'off', cfg.bilingualEnabled);
      fs.writeFileSync(res.filePath, srt, 'utf8');
      return true;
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
      this.pushHistory();
    });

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

// Allow autoplay without user gesture & prevent GPU background throttling on Windows
app.commandLine.appendSwitch('autoplay-policy', 'no-user-gesture-required');
app.commandLine.appendSwitch('disable-renderer-backgrounding');
app.commandLine.appendSwitch('disable-background-timer-throttling');

const controller = new AniSubWindowsController();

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
