import {
  AnimeEpisodeItem,
  AnimePageMetadata,
  AniSubSettings,
  AppRuntimeInfo,
  DEFAULT_SETTINGS,
  NormalizedRect,
  OverlayTheme,
  SubtitleLine,
  UpdateCheckResult,
  WebVideoTelemetry
} from '../shared/types.js';
import type { AniSubBridgeAPI } from '../preload/ui-preload.js';
import { VideoDelayCanvasEngine } from './video-delay-canvas.js';

declare global {
  interface Window {
    aniSubAPI: AniSubBridgeAPI;
  }
}

const THEME_COLORS: Record<OverlayTheme, { orig: string; furi: string; trans: string }> = {
  cinemaGold: { orig: 'rgba(255,255,255,0.97)', furi: '#adebff', trans: '#ffe580' },
  sakuraInk: { orig: 'rgba(255,255,255,0.97)', furi: '#ffc2d6', trans: '#ffedb8' },
  frostWhite: { orig: 'rgba(255,255,255,0.94)', furi: 'rgba(255,255,255,0.78)', trans: 'rgba(255,255,255,0.88)' },
  midnightCyan: { orig: '#d9f2ff', furi: '#7af5e6', trans: '#73edfa' },
  highContrast: { orig: '#ffffff', furi: '#8cffaa', trans: '#fff540' }
};

const $ = <T extends HTMLElement>(id: string): T => document.getElementById(id) as T;

class AniSubRendererApp {
  private settings: AniSubSettings = { ...DEFAULT_SETTINGS };
  private mode: 'browsing' | 'delayedTheater' = 'browsing';
  private isPaused = false;
  private isBuffering = false;
  private isPositioning = false;
  private isPeeking = false;
  private isScrubbing = false;
  private isHoveringBottom = false;
  private isHoveringTop = false;
  private bottomVisible = false;
  private topVisible = false;
  private drawerOpen = false;

  private peekTimer: number | null = null;
  private bottomHideTimer: number | null = null;
  private topHideTimer: number | null = null;

  private telemetry: WebVideoTelemetry = {
    hasVideo: false,
    isPlaying: false,
    currentTime: 0,
    duration: 0,
    bufferedAhead: 0,
    playbackRate: 1
  };
  private metadata: AnimePageMetadata = {
    title: '',
    subtitleInfo: '',
    episodes: [],
    danmakuEnabled: true
  };
  private currentLine: SubtitleLine | null = null;
  private autoTrackNormBox: NormalizedRect | null = null;
  private preloadedCount = 0;
  private refinedCount = 0;
  private fallbackCount = 0;
  private history: SubtitleLine[] = [];
  private appInfo: AppRuntimeInfo | null = null;
  private latestUpdateCheck: UpdateCheckResult | null = null;

  private dragStart: { x: number; y: number; origX: number; origY: number } | null = null;
  private videoEngine: VideoDelayCanvasEngine;

  constructor() {
    this.videoEngine = new VideoDelayCanvasEngine($<HTMLCanvasElement>('video-canvas'), {
      onBufferProgress: (progress, buffering) => this.updateBufferingUI(progress, buffering),
      onOCRStrip: (captureTime, pngBase64) => window.aniSubAPI.submitOCRStrip({ captureTime, pngBase64 })
    });
  }

  public async init(): Promise<void> {
    this.settings = await window.aniSubAPI.getSettings();
    this.appInfo = await window.aniSubAPI.getAppInfo();
    this.syncSettingsToUI();
    this.syncAppInfoToUI();
    this.bindDOMEvents();
    this.bindIPCEvents();
    this.applySubtitleStyle();
  }

  private bindDOMEvents(): void {
    // Browse toolbar
    $('btn-back').onclick = () => void window.aniSubAPI.goBack();
    $('btn-forward').onclick = () => void window.aniSubAPI.goForward();
    $('btn-reload').onclick = () => void window.aniSubAPI.reload();
    $('btn-home').onclick = () => void window.aniSubAPI.goHome();
    $('url-form').onsubmit = (e) => {
      e.preventDefault();
      void window.aniSubAPI.navigate($<HTMLInputElement>('url-input').value);
    };

    $<HTMLSelectElement>('delay-select').onchange = async (e) => {
      const val = Number((e.target as HTMLSelectElement).value);
      await this.patchSettings({ lookAheadDelaySeconds: val });
    };

    $('btn-enter-theater').onclick = () => void this.enterTheater();
    $('btn-web-fs-theater').onclick = () => void this.enterTheater();
    $('btn-web-fs-exit').onclick = () => void window.aniSubAPI.exitWebFullscreen();
    $('btn-fullscreen-browse').onclick = () => void window.aniSubAPI.toggleFullscreen();
    $('btn-open-settings').onclick = () => this.openSettingsModal();
    $('btn-dismiss-error').onclick = () => this.showError(null);

    $('btn-load-srt').onclick = async () => {
      const file = await window.aniSubAPI.pickFile('srt');
      if (file) {
        const res = await window.aniSubAPI.loadSRTFile(file);
        if (!res.ok && res.error) this.showError(res.error);
      }
    };

    // Drag-and-drop .srt/.vtt onto window
    window.addEventListener('dragover', (e) => e.preventDefault());
    window.addEventListener('drop', async (e) => {
      e.preventDefault();
      const file = e.dataTransfer?.files?.[0] as (File & { path?: string }) | undefined;
      if (file?.path && /\.(srt|vtt)$/i.test(file.path)) {
        const res = await window.aniSubAPI.loadSRTFile(file.path);
        if (!res.ok && res.error) this.showError(res.error);
      }
    });

    // Theater controls
    $('btn-exit-theater').onclick = () => void this.exitTheater();
    $('btn-theater-settings').onclick = () => this.openSettingsModal();
    $('btn-theater-fs').onclick = () => void window.aniSubAPI.toggleFullscreen();
    $('btn-toggle-episodes').onclick = () => this.setDrawerOpen(!this.drawerOpen);
    $('btn-close-drawer').onclick = () => this.setDrawerOpen(false);

    $<HTMLSelectElement>('quick-furigana').onchange = async (e) => {
      await this.patchSettings({ furiganaMode: (e.target as HTMLSelectElement).value as AniSubSettings['furiganaMode'] });
      this.renderSubtitleDOM();
    };

    $('btn-rew10').onclick = () => this.handleSeekDelta(-10);
    $('btn-fwd10').onclick = () => this.handleSeekDelta(10);
    $('btn-playpause').onclick = () => void this.togglePause();
    $('btn-danmaku').onclick = () => void window.aniSubAPI.toggleDanmaku();

    $<HTMLSelectElement>('rate-select').onchange = (e) => {
      void window.aniSubAPI.setPlaybackRate(Number((e.target as HTMLSelectElement).value));
    };

    const volSlider = $<HTMLInputElement>('volume-slider');
    volSlider.oninput = () => {
      const v = Number(volSlider.value);
      $('vol-icon').textContent = v < 0.01 ? '🔇' : '🔊';
      void window.aniSubAPI.setVolume(v);
    };

    const timeline = $<HTMLInputElement>('timeline-slider');
    timeline.oninput = () => {
      this.isScrubbing = true;
      $('time-current').textContent = formatClock(Number(timeline.value));
    };
    timeline.onchange = () => {
      const target = Number(timeline.value);
      this.isScrubbing = false;
      this.videoEngine.resetForSeek();
      void window.aniSubAPI.seekAbsolute(target);
    };

    $('btn-sub-later').onclick = async () => {
      const next = Math.round((this.settings.subtitleSyncOffsetSeconds - 0.2) * 10) / 10;
      await this.patchSettings({ subtitleSyncOffsetSeconds: next });
    };
    $('btn-sub-earlier').onclick = async () => {
      const next = Math.round((this.settings.subtitleSyncOffsetSeconds + 0.2) * 10) / 10;
      await this.patchSettings({ subtitleSyncOffsetSeconds: next });
    };

    // Subtitle positioning mode
    $('btn-pos-mode').onclick = () => this.setPositioningMode(true);
    $('btn-pos-done').onclick = () => this.setPositioningMode(false);
    $('btn-w-dec').onclick = () => void this.patchSettings({ frostedCoverWidth: Math.max(240, this.settings.frostedCoverWidth - 30) });
    $('btn-w-inc').onclick = () => void this.patchSettings({ frostedCoverWidth: Math.min(860, this.settings.frostedCoverWidth + 30) });
    $('btn-h-dec').onclick = () => void this.patchSettings({ frostedCoverHeight: Math.max(36, this.settings.frostedCoverHeight - 6) });
    $('btn-h-inc').onclick = () => void this.patchSettings({ frostedCoverHeight: Math.min(130, this.settings.frostedCoverHeight + 6) });
    $('btn-pos-reset').onclick = () =>
      void this.patchSettings({ subOffsetX: 0, subOffsetY: -44, frostedCoverWidth: 520, frostedCoverHeight: 52 });

    // Video canvas double-click fullscreen & single-click close drawer
    $('video-canvas').ondblclick = () => {
      if (!this.isPositioning) void window.aniSubAPI.toggleFullscreen();
    };
    $('video-canvas').onclick = () => {
      if (this.drawerOpen) this.setDrawerOpen(false);
    };

    // Region-triggered HUD hover: Bottom panel ONLY when cursor enters bottom panel region!
    const theaterRoot = $('theater-root');
    theaterRoot.addEventListener('mousemove', (e) => {
      if (this.mode !== 'delayedTheater' || this.isPositioning) return;
      const rect = theaterRoot.getBoundingClientRect();
      const x = e.clientX - rect.left;
      const y = e.clientY - rect.top;

      const panelHalfW = Math.min(rect.width - 48, 880) / 2 + 16;
      const inBottom = Math.abs(x - rect.width / 2) <= panelHalfW && y >= Math.max(0, rect.height - 122);
      if (inBottom) {
        if (this.bottomHideTimer) clearTimeout(this.bottomHideTimer);
        this.setBottomVisible(true);
      } else if (this.bottomVisible && !this.isHoveringBottom && !this.isScrubbing) {
        this.scheduleBottomHide(250);
      }

      const inTop = y <= 74;
      if (inTop) {
        if (this.topHideTimer) clearTimeout(this.topHideTimer);
        this.setTopVisible(true);
      } else if (this.topVisible && !this.isHoveringTop && !this.drawerOpen && !this.isBuffering) {
        this.scheduleTopHide(250);
      }
    });

    theaterRoot.addEventListener('mouseleave', () => {
      if (!this.isHoveringBottom && !this.isScrubbing) this.scheduleBottomHide(250);
      if (!this.isHoveringTop && !this.drawerOpen && !this.isBuffering) this.scheduleTopHide(250);
    });

    $('theater-bottom-bar').addEventListener('mouseenter', () => {
      this.isHoveringBottom = true;
      if (this.bottomHideTimer) clearTimeout(this.bottomHideTimer);
    });
    $('theater-bottom-bar').addEventListener('mouseleave', () => {
      this.isHoveringBottom = false;
      this.scheduleBottomHide(300);
    });

    $('theater-top-bar').addEventListener('mouseenter', () => {
      this.isHoveringTop = true;
      if (this.topHideTimer) clearTimeout(this.topHideTimer);
    });
    $('theater-top-bar').addEventListener('mouseleave', () => {
      this.isHoveringTop = false;
      this.scheduleTopHide(300);
    });

    // Direct Subtitle Drag + Double-Click 2.5s Peek!
    const subBox = $('subtitle-box');
    subBox.addEventListener('pointerdown', (e) => {
      if (e.button !== 0) return;
      subBox.setPointerCapture(e.pointerId);
      this.dragStart = {
        x: e.clientX,
        y: e.clientY,
        origX: this.settings.subOffsetX,
        origY: this.settings.subOffsetY
      };
    });
    subBox.addEventListener('pointermove', (e) => {
      if (!this.dragStart) return;
      const dx = e.clientX - this.dragStart.x;
      const dy = e.clientY - this.dragStart.y;
      this.settings.subOffsetX = Math.round(this.dragStart.origX + dx);
      this.settings.subOffsetY = Math.round(this.dragStart.origY + dy);
      this.applySubtitleStyle();
    });
    const endDrag = () => {
      if (!this.dragStart) return;
      this.dragStart = null;
      void this.patchSettings({
        subOffsetX: this.settings.subOffsetX,
        subOffsetY: this.settings.subOffsetY
      });
    };
    subBox.addEventListener('pointerup', endDrag);
    subBox.addEventListener('pointercancel', endDrag);
    subBox.addEventListener('dblclick', (e) => {
      e.stopPropagation();
      this.triggerPeek();
    });

    // Keyboard shortcuts in Theater Mode
    window.addEventListener('keydown', (e) => {
      if (this.mode !== 'delayedTheater') return;
      if ((e.target as HTMLElement)?.tagName === 'INPUT') return;
      if (e.code === 'Space') {
        e.preventDefault();
        void this.togglePause();
      } else if (e.key === 'Escape') {
        if (this.isPositioning) this.setPositioningMode(false);
        else if (this.drawerOpen) this.setDrawerOpen(false);
        else if (!$('settings-modal').classList.contains('hidden')) this.closeSettingsModal();
      } else if (e.key === 'ArrowLeft') {
        this.handleSeekDelta(-10);
      } else if (e.key === 'ArrowRight') {
        this.handleSeekDelta(10);
      }
    });

    window.addEventListener('resize', () => this.pushBlurRectToCanvas());
    this.bindSettingsModalEvents();
  }

  private bindSettingsModalEvents(): void {
    $('btn-close-settings').onclick = () => this.closeSettingsModal();
    $('settings-modal').onclick = (e) => {
      if (e.target === $('settings-modal')) this.closeSettingsModal();
    };

    document.querySelectorAll<HTMLButtonElement>('.tab-btn').forEach((btn) => {
      btn.onclick = () => {
        document.querySelectorAll('.tab-btn').forEach((b) => b.classList.remove('active'));
        document.querySelectorAll('.tab-pane').forEach((p) => p.classList.remove('active'));
        btn.classList.add('active');
        $(`tab-${btn.dataset.tab}`).classList.add('active');
      };
    });

    const bindRange = (id: string, key: keyof AniSubSettings, labelId: string, fmt: (v: number) => string) => {
      const el = $<HTMLInputElement>(id);
      el.oninput = () => {
        const v = Number(el.value);
        $(labelId).textContent = fmt(v);
        void this.patchSettings({ [key]: v } as Partial<AniSubSettings>);
      };
    };

    bindRange('set-delay', 'lookAheadDelaySeconds', 'lbl-delay', (v) => `${v.toFixed(1)} 秒`);
    bindRange('set-offset', 'subtitleSyncOffsetSeconds', 'lbl-offset', (v) => `${v >= 0 ? '+' : ''}${v.toFixed(1)} 秒`);
    bindRange('set-font', 'overlayFontSize', 'lbl-font', (v) => `${Math.round(v)} px`);
    bindRange('set-bg-op', 'overlayBackgroundOpacity', 'lbl-bg-op', (v) => `${Math.round(v * 100)}%`);
    bindRange('set-cover-w', 'frostedCoverWidth', 'lbl-cover-w', (v) => `${Math.round(v)} px`);
    bindRange('set-cover-h', 'frostedCoverHeight', 'lbl-cover-h', (v) => `${Math.round(v)} px`);

    const bindCheck = (id: string, key: keyof AniSubSettings) => {
      const el = $<HTMLInputElement>(id);
      el.onchange = () => void this.patchSettings({ [key]: el.checked } as Partial<AniSubSettings>);
    };
    bindCheck('set-vision', 'visionSyncEnabled');
    bindCheck('set-autotrack', 'autoTrackScreenSubtitleBlur');
    bindCheck('set-kata', 'annotateKatakana');
    bindCheck('set-romaji', 'showRomaji');
    bindCheck('set-bilingual', 'bilingualEnabled');
    bindCheck('set-keep-blur', 'keepFrostedCoverAlwaysVisible');

    const bindSelect = (id: string, key: keyof AniSubSettings) => {
      const el = $<HTMLSelectElement>(id);
      el.onchange = () => void this.patchSettings({ [key]: el.value } as Partial<AniSubSettings>);
    };
    bindSelect('set-strategy', 'screenContentStrategy');
    bindSelect('set-refine-mode', 'subtitleRefinementMode');
    bindSelect('set-asr', 'asrEngine');
    bindSelect('set-whisper-mode', 'localWhisperMode');
    bindSelect('set-cloud-provider', 'cloudProvider');
    bindSelect('set-furigana', 'furiganaMode');
    bindSelect('set-theme', 'overlayTheme');

    const bindText = (id: string, key: keyof AniSubSettings) => {
      const el = $<HTMLInputElement>(id);
      el.onchange = () => void this.patchSettings({ [key]: el.value } as Partial<AniSubSettings>);
    };
    bindText('set-whisper-cli', 'whisperCLIPath');
    bindText('set-whisper-model', 'whisperModelPath');
    bindText('set-whisper-url', 'whisperServerURL');
    bindText('set-gemini-key', 'geminiAPIKey');
    bindText('set-gemini-model', 'geminiModel');
    bindText('set-openai-key', 'openAIAPIKey');
    bindText('set-openai-model', 'openAIModel');
    bindText('set-base-url', 'cloudBaseURL');

    $('btn-pick-cli').onclick = async () => {
      const p = await window.aniSubAPI.pickFile('whisperCLI');
      if (p) await this.patchSettings({ whisperCLIPath: p });
    };
    $('btn-pick-model').onclick = async () => {
      const p = await window.aniSubAPI.pickFile('whisperModel');
      if (p) await this.patchSettings({ whisperModelPath: p });
    };
    $('btn-detect-whisper').onclick = async () => {
      const d = await window.aniSubAPI.detectWhisper();
      await this.patchSettings({
        whisperCLIPath: d.cliPath || this.settings.whisperCLIPath,
        whisperModelPath: d.modelPath || this.settings.whisperModelPath
      });
      $('whisper-install-status').textContent = d.cliPath ? `已偵測到：${d.cliPath}` : '尚未偵測到 whisper-cli.exe';
    };
    $('btn-install-whisper').onclick = async () => {
      $('whisper-install-status').textContent = '正在下載安裝 whisper.cpp 與模型，請稍候…';
      const res = await window.aniSubAPI.runWhisperInstaller();
      $('whisper-install-status').textContent = res.message;
      this.settings = await window.aniSubAPI.getSettings();
      this.syncSettingsToUI();
    };

    $<HTMLInputElement>('transcript-search').oninput = () => this.renderTranscriptList();
    $('btn-export-srt').onclick = () => void window.aniSubAPI.exportSRT(this.history);
    $('btn-clear-history').onclick = () => void window.aniSubAPI.clearHistory();

    // About & Management tab actions
    $('btn-open-releases').onclick = () => {
      void window.aniSubAPI.openOfficialReleases(this.latestUpdateCheck?.releaseUrl);
    };

    $('btn-check-updates').onclick = async () => {
      const checkBtn = $<HTMLButtonElement>('btn-check-updates');
      const dlBtn = $<HTMLButtonElement>('btn-download-update');
      const statusEl = $('update-status-text');
      const notesEl = $('update-release-notes');

      checkBtn.disabled = true;
      dlBtn.classList.add('hidden');
      notesEl.classList.add('hidden');
      statusEl.textContent = '正在透過 HTTPS 查詢官方 GitHub Releases…';
      try {
        const res = await window.aniSubAPI.checkForUpdates();
        this.latestUpdateCheck = res;
        statusEl.textContent = res.message;
        if (res.releaseNotes) {
          notesEl.textContent = res.releaseNotes;
          notesEl.classList.remove('hidden');
        }
        if (res.status === 'updateAvailable' && res.setupDownloadUrl && res.expectedSha256) {
          dlBtn.classList.remove('hidden');
        }
      } catch (err) {
        statusEl.textContent = `檢查更新失敗：${err instanceof Error ? err.message : String(err)}`;
      } finally {
        checkBtn.disabled = false;
      }
    };

    $('btn-download-update').onclick = async () => {
      const check = this.latestUpdateCheck;
      if (!check?.setupDownloadUrl) return;
      const dlBtn = $<HTMLButtonElement>('btn-download-update');
      const statusEl = $('update-status-text');
      dlBtn.disabled = true;
      statusEl.textContent = '正在下載官方安裝包並驗證 SHA-256 雜湊值，請稍候…';
      try {
        const res = await window.aniSubAPI.downloadAndApplyUpdate({
          downloadUrl: check.setupDownloadUrl,
          expectedSha256: check.expectedSha256 ?? null
        });
        statusEl.textContent = res.message;
      } catch (err) {
        statusEl.textContent = `下載更新失敗：${err instanceof Error ? err.message : String(err)}`;
      } finally {
        dlBtn.disabled = false;
      }
    };

    $<HTMLInputElement>('set-launch-at-login').onchange = async (e) => {
      const checkbox = e.target as HTMLInputElement;
      const res = await window.aniSubAPI.setLaunchAtLogin(checkbox.checked);
      checkbox.checked = res.launchAtLogin;
      if (!res.ok && res.message) {
        $('launch-at-login-status').textContent = res.message;
      } else {
        $('launch-at-login-status').textContent = res.launchAtLogin
          ? '已開啟「登入 Windows 時自動啟動 AniSub」。'
          : '已關閉開機自動啟動。';
      }
    };

    $('btn-quit-app').onclick = () => {
      void window.aniSubAPI.requestAppExit();
    };

    $('btn-uninstall-normal').onclick = async () => {
      const res = await window.aniSubAPI.requestUninstall(false);
      $('uninstall-status-text').textContent = res.message;
    };

    $('btn-uninstall-full').onclick = async () => {
      const res = await window.aniSubAPI.requestUninstall(true);
      $('uninstall-status-text').textContent = res.message;
    };
  }

  private bindIPCEvents(): void {
    window.aniSubAPI.onNavigationUpdate((nav) => {
      $<HTMLInputElement>('url-input').value = nav.url;
      $<HTMLButtonElement>('btn-back').disabled = !nav.canGoBack;
      $<HTMLButtonElement>('btn-forward').disabled = !nav.canGoForward;
      $('btn-reload').textContent = nav.isLoading ? '✕' : '↻';
    });

    window.aniSubAPI.onTelemetry((raw) => {
      const t = raw as WebVideoTelemetry;
      this.telemetry = t;
      $('video-dot').classList.toggle('ready', t.hasVideo);
      const badge = $('video-badge');
      if (t.hasVideo) {
        badge.classList.remove('hidden');
        badge.textContent = t.isPlaying ? '播放中' : '已就緒';
      } else {
        badge.classList.add('hidden');
      }

      if (this.mode === 'delayedTheater' && !this.isScrubbing) {
        const delayedSec = Math.max(0, t.currentTime - this.settings.lookAheadDelaySeconds);
        const total = Math.max(1, t.duration);
        const slider = $<HTMLInputElement>('timeline-slider');
        slider.max = String(total);
        slider.value = String(Math.min(total, delayedSec));
        $('time-current').textContent = formatClock(delayedSec);
        $('time-total').textContent = formatClock(t.duration);
      }
    });

    window.aniSubAPI.onMetadata((raw) => {
      this.metadata = raw as AnimePageMetadata;
      $('theater-title').textContent = this.metadata.title || '巴哈姆特動畫瘋・原生劇院模式';
      $('drawer-sub').textContent = this.metadata.subtitleInfo || '';
      const epBtn = $('btn-toggle-episodes');
      if (this.metadata.episodes.length > 0) {
        epBtn.classList.remove('hidden');
        epBtn.textContent = `集數 (${this.metadata.episodes.length})`;
      } else {
        epBtn.classList.add('hidden');
      }
      $('btn-danmaku').style.color = this.metadata.danmakuEnabled ? '#2dd4bf' : 'rgba(255,255,255,0.55)';
      this.renderEpisodes(this.metadata.episodes);
    });

    window.aniSubAPI.onWebFullscreen((active) => {
      $('browse-toolbar').classList.toggle('hidden', active || this.mode === 'delayedTheater');
      $('web-fs-pill').classList.toggle('hidden', !active || this.mode === 'delayedTheater');
    });

    window.aniSubAPI.onSubtitleDisplay((payload) => {
      this.currentLine = payload.line;
      this.autoTrackNormBox = (payload.autoBox as NormalizedRect | null) ?? null;
      this.preloadedCount = payload.preloadedCount;
      this.refinedCount = payload.refinedCount;
      this.fallbackCount = payload.fallbackCount;
      this.updateTheaterMeta();
      this.renderSubtitleDOM();
      this.pushBlurRectToCanvas();
    });

    window.aniSubAPI.onHistoryUpdate((hist) => {
      this.history = hist;
      this.renderTranscriptList();
    });

    window.aniSubAPI.onToastError((msg) => this.showError(msg));
    window.aniSubAPI.onToggleTheaterShortcut(() => {
      if (this.mode === 'browsing') void this.enterTheater();
      else void this.exitTheater();
    });
    window.aniSubAPI.onOpenSettingsShortcut(() => this.openSettingsModal());
    window.aniSubAPI.onOpenManagementTab(() => this.openSettingsModal('about'));
  }

  private async enterTheater(): Promise<void> {
    if (this.mode === 'delayedTheater') return;
    this.showError(null);
    const res = await window.aniSubAPI.enterTheater();
    if (!res.ok || !res.mediaSourceId) {
      this.showError(res.error || '無法啟動超前同步影院。');
      return;
    }

    this.mode = 'delayedTheater';
    this.isPaused = false;
    this.isBuffering = true;
    $('browse-toolbar').classList.add('hidden');
    $('web-fs-pill').classList.add('hidden');
    $('theater-root').classList.remove('hidden');
    $('buffering-overlay').classList.remove('hidden');
    $('buffering-title').textContent = `背景超前預讀中（${this.settings.lookAheadDelaySeconds.toFixed(1)} 秒・原畫無損）`;
    this.setTopVisible(true);
    this.setBottomVisible(false);

    try {
      await this.videoEngine.start(
        res.mediaSourceId,
        this.settings.lookAheadDelaySeconds,
        this.settings.visionSyncEnabled
      );
      this.renderSubtitleDOM();
      this.pushBlurRectToCanvas();
    } catch (err) {
      await this.exitTheater();
      this.showError(err instanceof Error ? err.message : String(err));
    }
  }

  private async exitTheater(): Promise<void> {
    await this.videoEngine.stop();
    await window.aniSubAPI.exitTheater();
    this.mode = 'browsing';
    this.isPaused = false;
    this.isBuffering = false;
    this.isPositioning = false;
    this.drawerOpen = false;
    this.currentLine = null;
    $('theater-root').classList.add('hidden');
    $('browse-toolbar').classList.remove('hidden');
    $('episode-drawer').classList.add('hidden');
    $('pos-banner').classList.add('hidden');
    this.renderSubtitleDOM();
  }

  private async togglePause(): Promise<void> {
    this.isPaused = await window.aniSubAPI.togglePause();
    this.videoEngine.setPaused(this.isPaused);
    $('btn-playpause').textContent = this.isPaused ? '▶' : '❚❚';
  }

  private handleSeekDelta(delta: number): void {
    this.videoEngine.resetForSeek();
    void window.aniSubAPI.seekDelta(delta);
  }

  private updateBufferingUI(progress: number, buffering: boolean): void {
    this.isBuffering = buffering;
    const overlay = $('buffering-overlay');
    if (buffering) {
      overlay.classList.remove('hidden');
      const pct = Math.round(progress * 100);
      $('ring-pct').textContent = `${pct}%`;
      const circumference = 213.6;
      $('ring-fg').style.strokeDashoffset = String(circumference * (1 - progress));
      $('buffering-preloaded').textContent =
        this.preloadedCount > 0 ? `已超前預載 ${this.preloadedCount} 句日文字幕待命` : '';
    } else {
      overlay.classList.add('hidden');
      if (!this.isHoveringTop && !this.drawerOpen) this.setTopVisible(false);
      this.renderSubtitleDOM();
      this.pushBlurRectToCanvas();
    }
  }

  private updateTheaterMeta(): void {
    const parts = [
      `原畫無損 · 超前 ${this.settings.lookAheadDelaySeconds.toFixed(1)}s`,
      `預載 ${this.preloadedCount} 句`
    ];
    if (this.settings.visionSyncEnabled) {
      parts.push(
        this.refinedCount > 0 || this.fallbackCount > 0
          ? `中字輔助 校對${this.refinedCount}·補漏${this.fallbackCount}`
          : '中字視覺輔助'
      );
    }
    if (this.videoEngine.renderedFrames > 0) {
      parts.push(`影格 ${this.videoEngine.renderedFrames}`);
    }
    $('theater-meta').textContent = parts.join(' · ');
  }

  private setPositioningMode(active: boolean): void {
    this.isPositioning = active;
    $('pos-banner').classList.toggle('hidden', !active);
    $('subtitle-box').classList.toggle('positioning', active);
    if (active) {
      this.setBottomVisible(false);
      this.setTopVisible(false);
    }
    this.renderSubtitleDOM();
    this.pushBlurRectToCanvas();
  }

  private triggerPeek(): void {
    if (this.peekTimer) clearTimeout(this.peekTimer);
    if (this.isPeeking) {
      this.isPeeking = false;
      this.pushBlurRectToCanvas();
      return;
    }
    this.isPeeking = true;
    this.pushBlurRectToCanvas();
    this.peekTimer = window.setTimeout(() => {
      this.isPeeking = false;
      this.pushBlurRectToCanvas();
    }, 2500);
  }

  private setBottomVisible(show: boolean): void {
    this.bottomVisible = show;
    $('theater-bottom-wrap').classList.toggle('hidden-bar', !show || this.isPositioning || this.isBuffering);
  }

  private setTopVisible(show: boolean): void {
    this.topVisible = show;
    $('theater-top-bar').classList.toggle('hidden-bar', !show || this.isPositioning);
  }

  private scheduleBottomHide(ms: number): void {
    if (this.bottomHideTimer) clearTimeout(this.bottomHideTimer);
    this.bottomHideTimer = window.setTimeout(() => {
      if (!this.isHoveringBottom && !this.isScrubbing) this.setBottomVisible(false);
    }, ms);
  }

  private scheduleTopHide(ms: number): void {
    if (this.topHideTimer) clearTimeout(this.topHideTimer);
    this.topHideTimer = window.setTimeout(() => {
      if (!this.isHoveringTop && !this.drawerOpen && !this.isBuffering) this.setTopVisible(false);
    }, ms);
  }

  private setDrawerOpen(open: boolean): void {
    this.drawerOpen = open;
    $('episode-drawer').classList.toggle('hidden', !open);
    if (open) this.setTopVisible(true);
  }

  private renderSubtitleDOM(): void {
    const box = $('subtitle-box');
    const line = this.currentLine;
    const shouldShow =
      Boolean(line) ||
      this.isPositioning ||
      (this.mode === 'delayedTheater' && !this.isBuffering && this.settings.keepFrostedCoverAlwaysVisible);

    box.classList.toggle('hidden', !shouldShow);
    if (!shouldShow) return;

    const colors = THEME_COLORS[this.settings.overlayTheme] ?? THEME_COLORS.cinemaGold;
    const rubyEl = $('subtitle-ruby');
    const hiraEl = $('subtitle-full-hira');
    const romajiEl = $('subtitle-romaji');
    const transEl = $('subtitle-translation');
    const hintEl = $('subtitle-pos-hint');

    rubyEl.innerHTML = '';
    if (line) {
      hintEl.classList.add('hidden');
      const showRuby = this.settings.furiganaMode === 'rubyAbove' || this.settings.furiganaMode === 'both';
      const showFull = this.settings.furiganaMode === 'fullLine' || this.settings.furiganaMode === 'both';

      rubyEl.style.fontSize = `${this.settings.overlayFontSize}px`;
      const segs = line.rubySegments.length > 0 ? line.rubySegments : [{ surface: line.originalText, hiragana: null }];
      for (const seg of segs) {
        const tok = document.createElement('span');
        tok.className = 'ruby-token';
        if (showRuby) {
          const rt = document.createElement('span');
          rt.className = seg.hiragana ? 'ruby-rt' : 'ruby-rt empty';
          rt.textContent = seg.hiragana || 'あ';
          rt.style.color = colors.furi;
          tok.appendChild(rt);
        }
        const rb = document.createElement('span');
        rb.className = 'ruby-rb';
        rb.textContent = seg.surface;
        rb.style.color = colors.orig;
        tok.appendChild(rb);
        rubyEl.appendChild(tok);
      }

      if (showFull && line.fullHiragana && line.fullHiragana !== line.originalText) {
        hiraEl.classList.remove('hidden');
        hiraEl.textContent = line.fullHiragana;
        hiraEl.style.color = colors.furi;
      } else {
        hiraEl.classList.add('hidden');
      }

      if (this.settings.showRomaji && line.fullRomaji) {
        romajiEl.classList.remove('hidden');
        romajiEl.textContent = line.fullRomaji;
      } else {
        romajiEl.classList.add('hidden');
      }

      if (this.settings.bilingualEnabled && line.translatedText) {
        transEl.classList.remove('hidden');
        transEl.textContent = line.translatedText;
        transEl.style.color = colors.trans;
      } else {
        transEl.classList.add('hidden');
      }
    } else {
      hiraEl.classList.add('hidden');
      romajiEl.classList.add('hidden');
      transEl.classList.add('hidden');
      hintEl.classList.toggle('hidden', !this.isPositioning);
    }

    this.applySubtitleStyle();
  }

  private applySubtitleStyle(): void {
    const box = $('subtitle-box');
    box.style.minWidth = `${this.settings.frostedCoverWidth}px`;
    box.style.minHeight = `${this.settings.frostedCoverHeight}px`;
    box.style.transform = `translate(${this.settings.subOffsetX}px, ${this.settings.subOffsetY}px)`;
    this.pushBlurRectToCanvas();
  }

  private pushBlurRectToCanvas(): void {
    if (this.mode !== 'delayedTheater') return;
    const usingAuto = this.settings.visionSyncEnabled && this.settings.autoTrackScreenSubtitleBlur && !this.isPositioning;

    const canvasRect = $('video-canvas').getBoundingClientRect();
    const boxRect = $('subtitle-box').getBoundingClientRect();
    const manualRect: NormalizedRect = {
      x: boxRect.left - canvasRect.left,
      y: boxRect.top - canvasRect.top,
      width: boxRect.width,
      height: boxRect.height
    };

    let targetRect: NormalizedRect = manualRect;
    let active = false;

    if (!this.isBuffering && !this.isPeeking) {
      if (usingAuto) {
        const autoPixel = this.computeAutoTrackRect();
        if (autoPixel) {
          targetRect = autoPixel;
          active = true;
        } else if (this.currentLine) {
          targetRect = manualRect;
          active = true;
        }
      } else {
        active = Boolean(this.currentLine) || this.settings.keepFrostedCoverAlwaysVisible || this.isPositioning;
      }
    }

    this.videoEngine.updateBlurConfig(targetRect, active, this.settings.overlayBackgroundOpacity * 0.55);
  }

  private computeAutoTrackRect(): NormalizedRect | null {
    if (!this.autoTrackNormBox) return null;
    const disp = this.videoEngine.getVideoDisplayRect();
    const nb = this.autoTrackNormBox;
    const rawX = disp.x + nb.x * disp.width;
    const rawY = disp.y + nb.y * disp.height;
    const rawW = nb.width * disp.width;
    const rawH = nb.height * disp.height;

    const safeW = Math.min(Math.min(disp.width * 0.84, 780), Math.max(200, rawW + 32));
    const safeH = Math.min(Math.min(disp.height * 0.14, 108), Math.max(40, rawH + 14));
    const safeX = Math.max(disp.x + 16, Math.min(disp.x + disp.width - 16 - safeW, rawX + rawW / 2 - safeW / 2));
    const safeY = Math.max(disp.y + disp.height * 0.74, Math.min(disp.y + disp.height - 12 - safeH, rawY + rawH / 2 - safeH / 2));
    return { x: safeX, y: safeY, width: safeW, height: safeH };
  }

  private renderEpisodes(episodes: AnimeEpisodeItem[]): void {
    const grid = $('episode-grid');
    grid.innerHTML = '';
    for (const ep of episodes) {
      const b = document.createElement('button');
      b.className = ep.isCurrent ? 'ep-btn current' : 'ep-btn';
      b.textContent = ep.label;
      b.onclick = () => {
        this.setDrawerOpen(false);
        void window.aniSubAPI.selectEpisode(ep);
      };
      grid.appendChild(b);
    }
  }

  private renderTranscriptList(): void {
    const list = $('transcript-list');
    const q = $<HTMLInputElement>('transcript-search').value.trim().toLowerCase();
    const items = this.history
      .slice()
      .reverse()
      .filter(
        (l) =>
          !q ||
          l.originalText.toLowerCase().includes(q) ||
          l.fullHiragana.toLowerCase().includes(q) ||
          (l.screenChineseHint ?? '').toLowerCase().includes(q)
      );

    list.innerHTML = '';
    if (items.length === 0) {
      list.innerHTML = '<div class="empty-note">尚無符合條件的台詞紀錄。</div>';
      return;
    }

    for (const line of items) {
      const div = document.createElement('div');
      div.className = 'transcript-item';
      const ja = document.createElement('div');
      ja.className = 'transcript-ja';
      ja.textContent = line.originalText;
      if (line.isScreenFallback) {
        const badge = document.createElement('span');
        badge.className = 'badge-fallback';
        badge.textContent = '中字補全';
        ja.appendChild(badge);
      } else if (line.isVisionRefined) {
        const badge = document.createElement('span');
        badge.className = 'badge-fallback';
        badge.textContent = '✨ 校對';
        ja.appendChild(badge);
      }
      div.appendChild(ja);

      if (line.fullHiragana && line.fullHiragana !== line.originalText) {
        const hira = document.createElement('div');
        hira.className = 'transcript-hira';
        hira.textContent = line.fullHiragana;
        div.appendChild(hira);
      }
      if (line.screenChineseHint) {
        const zh = document.createElement('div');
        zh.className = 'transcript-zh';
        zh.textContent = `畫面中字：${line.screenChineseHint}`;
        div.appendChild(zh);
      }
      if (line.translatedText) {
        const tr = document.createElement('div');
        tr.className = 'transcript-zh';
        tr.textContent = line.translatedText;
        div.appendChild(tr);
      }
      list.appendChild(div);
    }
  }

  private async patchSettings(patch: Partial<AniSubSettings>): Promise<void> {
    this.settings = await window.aniSubAPI.updateSettings(patch);
    this.videoEngine.setDelaySeconds(this.settings.lookAheadDelaySeconds);
    this.videoEngine.setOCREnabled(this.settings.visionSyncEnabled);
    this.syncSettingsToUI();
    this.renderSubtitleDOM();
    this.pushBlurRectToCanvas();
  }

  private syncSettingsToUI(): void {
    const s = this.settings;
    $<HTMLSelectElement>('delay-select').value = String(s.lookAheadDelaySeconds);
    $<HTMLSelectElement>('quick-furigana').value = s.furiganaMode;
    $<HTMLInputElement>('volume-slider').value = String(s.theaterVolume);
    $('sync-offset-label').textContent = `${s.subtitleSyncOffsetSeconds >= 0 ? '+' : ''}${s.subtitleSyncOffsetSeconds.toFixed(1)}s`;

    $<HTMLInputElement>('set-delay').value = String(s.lookAheadDelaySeconds);
    $('lbl-delay').textContent = `${s.lookAheadDelaySeconds.toFixed(1)} 秒`;
    $<HTMLInputElement>('set-offset').value = String(s.subtitleSyncOffsetSeconds);
    $('lbl-offset').textContent = `${s.subtitleSyncOffsetSeconds >= 0 ? '+' : ''}${s.subtitleSyncOffsetSeconds.toFixed(1)} 秒`;

    $<HTMLInputElement>('set-vision').checked = s.visionSyncEnabled;
    $<HTMLSelectElement>('set-strategy').value = s.screenContentStrategy;
    $<HTMLSelectElement>('set-refine-mode').value = s.subtitleRefinementMode;
    $<HTMLInputElement>('set-autotrack').checked = s.autoTrackScreenSubtitleBlur;

    $<HTMLSelectElement>('set-asr').value = s.asrEngine;
    $<HTMLSelectElement>('set-whisper-mode').value = s.localWhisperMode;
    $<HTMLInputElement>('set-whisper-cli').value = s.whisperCLIPath;
    $<HTMLInputElement>('set-whisper-model').value = s.whisperModelPath;
    $<HTMLInputElement>('set-whisper-url').value = s.whisperServerURL;
    $<HTMLSelectElement>('set-cloud-provider').value = s.cloudProvider;
    $<HTMLInputElement>('set-gemini-key').value = s.geminiAPIKey;
    $<HTMLInputElement>('set-gemini-model').value = s.geminiModel;
    $<HTMLInputElement>('set-openai-key').value = s.openAIAPIKey;
    $<HTMLInputElement>('set-openai-model').value = s.openAIModel;
    $<HTMLInputElement>('set-base-url').value = s.cloudBaseURL;

    $<HTMLSelectElement>('set-furigana').value = s.furiganaMode;
    $<HTMLInputElement>('set-kata').checked = s.annotateKatakana;
    $<HTMLInputElement>('set-romaji').checked = s.showRomaji;
    $<HTMLInputElement>('set-bilingual').checked = s.bilingualEnabled;
    $<HTMLSelectElement>('set-theme').value = s.overlayTheme;
    $<HTMLInputElement>('set-font').value = String(s.overlayFontSize);
    $('lbl-font').textContent = `${Math.round(s.overlayFontSize)} px`;
    $<HTMLInputElement>('set-keep-blur').checked = s.keepFrostedCoverAlwaysVisible;
    $<HTMLInputElement>('set-bg-op').value = String(s.overlayBackgroundOpacity);
    $('lbl-bg-op').textContent = `${Math.round(s.overlayBackgroundOpacity * 100)}%`;
    $<HTMLInputElement>('set-cover-w').value = String(s.frostedCoverWidth);
    $('lbl-cover-w').textContent = `${Math.round(s.frostedCoverWidth)} px`;
    $<HTMLInputElement>('set-cover-h').value = String(s.frostedCoverHeight);
    $('lbl-cover-h').textContent = `${Math.round(s.frostedCoverHeight)} px`;
  }

  private syncAppInfoToUI(): void {
    const info = this.appInfo;
    if (!info) return;
    $('about-app-name').textContent = `${info.appName}（發行者：${info.publisher}）`;
    $('about-app-version').textContent = `v${info.version}`;
    $('about-app-env').textContent = `${info.platform} / ${info.arch} · ${info.isInstalledBuild ? '正式安裝版' : '開發／未安裝模式'}`;
    $('about-install-dir').textContent = info.paths.installDir;
    $('about-roaming-dir').textContent = info.paths.roamingDataDir;
    $('about-local-dir').textContent = info.paths.localDataDir;
    $('about-unsafe-warning').classList.toggle('hidden', !info.runningFromUnsafeLocation);

    const autoStartEl = $<HTMLInputElement>('set-launch-at-login');
    autoStartEl.checked = info.launchAtLogin;
    autoStartEl.disabled = !info.canToggleLaunchAtLogin;

    const btnUnNormal = $<HTMLButtonElement>('btn-uninstall-normal');
    const btnUnFull = $<HTMLButtonElement>('btn-uninstall-full');
    btnUnNormal.disabled = !info.canUninstall;
    btnUnFull.disabled = !info.canUninstall;
    if (!info.canUninstall) {
      $('uninstall-status-text').textContent =
        '目前為開發模式或尚未透過正式安裝包安裝；使用 AniSub-Setup-x64.exe 安裝後即可從此處或 Windows 系統設定解除安裝。';
    }
  }

  private selectSettingsTab(tabName: string): void {
    document.querySelectorAll('.tab-btn').forEach((b) => {
      b.classList.toggle('active', (b as HTMLButtonElement).dataset.tab === tabName);
    });
    document.querySelectorAll('.tab-pane').forEach((p) => {
      p.classList.toggle('active', p.id === `tab-${tabName}`);
    });
  }

  private openSettingsModal(initialTab?: string): void {
    this.syncSettingsToUI();
    this.renderTranscriptList();
    if (initialTab) {
      this.selectSettingsTab(initialTab);
    }
    void window.aniSubAPI.getAppInfo().then((info) => {
      this.appInfo = info;
      this.syncAppInfoToUI();
    });
    $('settings-modal').classList.remove('hidden');
  }

  private closeSettingsModal(): void {
    $('settings-modal').classList.add('hidden');
  }

  private showError(msg: string | null): void {
    const banner = $('error-banner');
    if (!msg) {
      banner.classList.add('hidden');
      return;
    }
    $('error-text').textContent = msg;
    banner.classList.remove('hidden');
  }
}

function formatClock(seconds: number): string {
  if (!Number.isFinite(seconds) || seconds < 0) return '00:00';
  const total = Math.floor(seconds);
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  if (h > 0) {
    return `${h}:${String(m).padStart(2, '0')}:${String(s).padStart(2, '0')}`;
  }
  return `${String(m).padStart(2, '0')}:${String(s).padStart(2, '0')}`;
}

const appUI = new AniSubRendererApp();
void appUI.init();
