import { contextBridge, ipcRenderer } from 'electron';
import {
  AniSubSettings,
  AnimeEpisodeItem,
  AppRuntimeInfo,
  SubtitleLine,
  UninstallActionResult,
  UpdateCheckResult,
  UpdateDownloadResult
} from '../shared/types';

export interface AniSubBridgeAPI {
  // Navigation & Browser
  navigate(url: string): Promise<void>;
  goBack(): Promise<void>;
  goForward(): Promise<void>;
  reload(): Promise<void>;
  goHome(): Promise<void>;
  exitWebFullscreen(): Promise<void>;

  // Theater Mode lifecycle
  enterTheater(): Promise<{ ok: boolean; error?: string; mediaSourceId?: string }>;
  exitTheater(): Promise<void>;
  togglePause(): Promise<boolean>;
  seekDelta(deltaSeconds: number): Promise<void>;
  seekAbsolute(targetSeconds: number): Promise<void>;
  setPlaybackRate(rate: number): Promise<void>;
  setVolume(volume: number): Promise<void>;
  toggleDanmaku(): Promise<void>;
  selectEpisode(episode: AnimeEpisodeItem): Promise<void>;
  toggleFullscreen(): Promise<void>;

  // Settings & Whisper helpers
  getSettings(): Promise<AniSubSettings>;
  updateSettings(patch: Partial<AniSubSettings>): Promise<AniSubSettings>;
  detectWhisper(): Promise<{ cliPath: string; modelPath: string }>;
  pickFile(kind: 'whisperCLI' | 'whisperModel' | 'srt'): Promise<string | null>;
  runWhisperInstaller(): Promise<{ ok: boolean; message: string }>;
  exportSRT(lines: SubtitleLine[]): Promise<boolean>;
  loadSRTFile(filePath: string): Promise<{ ok: boolean; cueCount?: number; error?: string }>;
  clearHistory(): Promise<void>;

  // App Management, Updates & Uninstallation
  getAppInfo(): Promise<AppRuntimeInfo>;
  setLaunchAtLogin(enabled: boolean): Promise<{ ok: boolean; launchAtLogin: boolean; message?: string }>;
  openOfficialReleases(url?: string): Promise<void>;
  checkForUpdates(): Promise<UpdateCheckResult>;
  downloadAndApplyUpdate(payload: {
    downloadUrl: string;
    expectedSha256: string | null;
  }): Promise<UpdateDownloadResult>;
  requestAppExit(): Promise<{ canceled: boolean }>;
  requestUninstall(fullClean: boolean): Promise<UninstallActionResult>;

  // Look-ahead OCR frame submission from Theater Canvas (bottom 21% strip PNG base64)
  submitOCRStrip(payload: { captureTime: number; pngBase64: string }): void;

  // Subtitle queue queries & state push
  onStateSnapshot(cb: (snapshot: unknown) => void): () => void;
  onNavigationUpdate(cb: (nav: { url: string; canGoBack: boolean; canGoForward: boolean; isLoading: boolean }) => void): () => void;
  onTelemetry(cb: (telemetry: unknown) => void): () => void;
  onMetadata(cb: (meta: unknown) => void): () => void;
  onWebFullscreen(cb: (active: boolean) => void): () => void;
  onSubtitleDisplay(cb: (payload: { line: SubtitleLine | null; autoBox: unknown; preloadedCount: number; refinedCount: number; fallbackCount: number; ocrText: string }) => void): () => void;
  onHistoryUpdate(cb: (history: SubtitleLine[]) => void): () => void;
  onToastError(cb: (msg: string | null) => void): () => void;
  onToggleTheaterShortcut(cb: () => void): () => void;
  onOpenSettingsShortcut(cb: () => void): () => void;
  onOpenManagementTab(cb: () => void): () => void;
}

const api: AniSubBridgeAPI = {
  navigate: (url) => ipcRenderer.invoke('anisub:nav-load', url),
  goBack: () => ipcRenderer.invoke('anisub:nav-back'),
  goForward: () => ipcRenderer.invoke('anisub:nav-forward'),
  reload: () => ipcRenderer.invoke('anisub:nav-reload'),
  goHome: () => ipcRenderer.invoke('anisub:nav-home'),
  exitWebFullscreen: () => ipcRenderer.invoke('anisub:exit-web-fs'),

  enterTheater: () => ipcRenderer.invoke('anisub:enter-theater'),
  exitTheater: () => ipcRenderer.invoke('anisub:exit-theater'),
  togglePause: () => ipcRenderer.invoke('anisub:toggle-pause'),
  seekDelta: (delta) => ipcRenderer.invoke('anisub:seek-delta', delta),
  seekAbsolute: (target) => ipcRenderer.invoke('anisub:seek-absolute', target),
  setPlaybackRate: (rate) => ipcRenderer.invoke('anisub:set-rate', rate),
  setVolume: (volume) => ipcRenderer.invoke('anisub:set-volume', volume),
  toggleDanmaku: () => ipcRenderer.invoke('anisub:toggle-danmaku'),
  selectEpisode: (ep) => ipcRenderer.invoke('anisub:select-episode', ep),
  toggleFullscreen: () => ipcRenderer.invoke('anisub:toggle-fullscreen'),

  getSettings: () => ipcRenderer.invoke('anisub:get-settings'),
  updateSettings: (patch) => ipcRenderer.invoke('anisub:update-settings', patch),
  detectWhisper: () => ipcRenderer.invoke('anisub:detect-whisper'),
  pickFile: (kind) => ipcRenderer.invoke('anisub:pick-file', kind),
  runWhisperInstaller: () => ipcRenderer.invoke('anisub:install-whisper'),
  exportSRT: (lines) => ipcRenderer.invoke('anisub:export-srt', lines),
  loadSRTFile: (filePath) => ipcRenderer.invoke('anisub:load-srt', filePath),
  clearHistory: () => ipcRenderer.invoke('anisub:clear-history'),

  getAppInfo: () => ipcRenderer.invoke('anisub:get-app-info'),
  setLaunchAtLogin: (enabled) => ipcRenderer.invoke('anisub:set-launch-at-login', enabled),
  openOfficialReleases: (url) => ipcRenderer.invoke('anisub:open-releases', url),
  checkForUpdates: () => ipcRenderer.invoke('anisub:check-updates'),
  downloadAndApplyUpdate: (payload) => ipcRenderer.invoke('anisub:download-update', payload),
  requestAppExit: () => ipcRenderer.invoke('anisub:request-exit'),
  requestUninstall: (fullClean) => ipcRenderer.invoke('anisub:request-uninstall', fullClean),

  submitOCRStrip: (payload) => ipcRenderer.send('anisub:ocr-strip', payload),

  onStateSnapshot: (cb) => subscribe('anisub:state-snapshot', cb),
  onNavigationUpdate: (cb) => subscribe('anisub:nav-update', cb),
  onTelemetry: (cb) => subscribe('anisub:telemetry', cb),
  onMetadata: (cb) => subscribe('anisub:metadata', cb),
  onWebFullscreen: (cb) => subscribe('anisub:web-fs', cb),
  onSubtitleDisplay: (cb) => subscribe('anisub:subtitle-display', cb),
  onHistoryUpdate: (cb) => subscribe('anisub:history-update', cb),
  onToastError: (cb) => subscribe('anisub:toast-error', cb),
  onToggleTheaterShortcut: (cb) => subscribe('anisub:shortcut-toggle-theater', cb),
  onOpenSettingsShortcut: (cb) => subscribe('anisub:shortcut-open-settings', cb),
  onOpenManagementTab: (cb) => subscribe('anisub:open-management-tab', cb)
};

function subscribe<T>(channel: string, cb: (data: T) => void): () => void {
  const listener = (_event: Electron.IpcRendererEvent, data: T) => cb(data);
  ipcRenderer.on(channel, listener);
  return () => ipcRenderer.removeListener(channel, listener);
}

contextBridge.exposeInMainWorld('aniSubAPI', api);
