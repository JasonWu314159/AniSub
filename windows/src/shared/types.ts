export type AniSubMode = 'browsing' | 'delayedTheater';

export type FuriganaDisplayMode = 'rubyAbove' | 'fullLine' | 'both' | 'off';

export type ASREngineKind = 'localWhisper' | 'cloudAPI';

export type LocalWhisperMode = 'cli' | 'httpServer';

export type CloudProviderKind = 'gemini' | 'openAI';

export type SubtitleRefinementMode = 'auto' | 'cloudOrLocalLLM' | 'timingOnly';

export type ScreenContentStrategy = 'smartFusion' | 'screenGuidedStrict' | 'audioOnly';

export type OverlayTheme = 'cinemaGold' | 'sakuraInk' | 'frostWhite' | 'midnightCyan' | 'highContrast';

export interface RubySegment {
  surface: string;
  hiragana: string | null;
}

export interface SubtitleLine {
  id: string;
  timestampMs: number;
  originalText: string;
  rubySegments: RubySegment[];
  fullHiragana: string;
  fullRomaji: string;
  translatedText?: string;
  screenChineseHint?: string;
  isVisionRefined?: boolean;
  isScreenFallback?: boolean;
  isFinal: boolean;
}

export interface AnimeEpisodeItem {
  id: string;
  label: string;
  urlString: string;
  isCurrent: boolean;
}

export interface AnimePageMetadata {
  title: string;
  subtitleInfo: string;
  episodes: AnimeEpisodeItem[];
  danmakuEnabled: boolean;
}

export interface WebVideoTelemetry {
  hasVideo: boolean;
  isPlaying: boolean;
  currentTime: number;
  duration: number;
  bufferedAhead: number;
  playbackRate: number;
}

export interface NormalizedRect {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface ScreenSubtitleEvent {
  captureTime: number; // monotonic seconds (performance.now() / 1000)
  text: string;
  normalizedBox: NormalizedRect | null; // top-left normalized [0...1] inside the 16:9 video frame
  changeKind: 'appeared' | 'changed' | 'disappeared' | 'steady';
  previousText?: string;
}

export interface AniSubSettings {
  lookAheadDelaySeconds: number;
  subtitleSyncOffsetSeconds: number;
  theaterVolume: number;
  asrEngine: ASREngineKind;
  furiganaMode: FuriganaDisplayMode;
  showRomaji: boolean;
  annotateKatakana: boolean;
  bilingualEnabled: boolean;
  overlayTheme: OverlayTheme;
  overlayFontSize: number;
  overlayBackgroundOpacity: number;
  frostedCoverWidth: number;
  frostedCoverHeight: number;
  keepFrostedCoverAlwaysVisible: boolean;
  subOffsetX: number;
  subOffsetY: number;
  visionSyncEnabled: boolean;
  subtitleRefinementMode: SubtitleRefinementMode;
  screenContentStrategy: ScreenContentStrategy;
  autoTrackScreenSubtitleBlur: boolean;
  localWhisperMode: LocalWhisperMode;
  whisperCLIPath: string;
  whisperModelPath: string;
  whisperServerURL: string;
  cloudProvider: CloudProviderKind;
  geminiAPIKey: string;
  openAIAPIKey: string;
  geminiModel: string;
  openAIModel: string;
  cloudBaseURL: string;
}

export const DEFAULT_SETTINGS: AniSubSettings = {
  lookAheadDelaySeconds: 5.0,
  subtitleSyncOffsetSeconds: 0.0,
  theaterVolume: 1.0,
  asrEngine: 'localWhisper',
  furiganaMode: 'rubyAbove',
  showRomaji: false,
  annotateKatakana: false,
  bilingualEnabled: false,
  overlayTheme: 'cinemaGold',
  overlayFontSize: 24,
  overlayBackgroundOpacity: 0.25,
  frostedCoverWidth: 520,
  frostedCoverHeight: 52,
  keepFrostedCoverAlwaysVisible: true,
  subOffsetX: 0,
  subOffsetY: -44,
  visionSyncEnabled: true,
  subtitleRefinementMode: 'auto',
  screenContentStrategy: 'smartFusion',
  autoTrackScreenSubtitleBlur: false,
  localWhisperMode: 'cli',
  whisperCLIPath: '',
  whisperModelPath: '',
  whisperServerURL: 'http://127.0.0.1:8080/v1/audio/transcriptions',
  cloudProvider: 'gemini',
  geminiAPIKey: '',
  openAIAPIKey: '',
  geminiModel: 'gemini-2.5-flash',
  openAIModel: 'gpt-4o-mini-transcribe',
  cloudBaseURL: ''
};

export interface AppManagedPaths {
  installDir: string;
  execPath: string;
  uninstallerPath: string | null;
  roamingDataDir: string;
  localDataDir: string;
  whisperDir: string;
  updateStagingDir: string;
  userDocumentsDir: string;
}

export interface AppRuntimeInfo {
  appName: string;
  version: string;
  publisher: string;
  appId: string;
  uninstallGuid: string;
  arch: string;
  platform: string;
  isPackaged: boolean;
  isInstalledBuild: boolean;
  runningFromUnsafeLocation: boolean;
  launchAtLogin: boolean;
  canToggleLaunchAtLogin: boolean;
  canUninstall: boolean;
  officialReleasesUrl: string;
  paths: AppManagedPaths;
  settingsRecoveryNotice: string | null;
}

export interface UpdateCheckResult {
  ok: boolean;
  status: 'upToDate' | 'updateAvailable' | 'noRelease' | 'error';
  currentVersion: string;
  latestVersion?: string;
  releaseUrl: string;
  releaseNotes?: string;
  setupAssetName?: string;
  setupDownloadUrl?: string;
  expectedSha256?: string | null;
  message: string;
}

export interface UpdateDownloadResult {
  ok: boolean;
  verifiedSha256?: string;
  installerPath?: string;
  launched?: boolean;
  message: string;
}

export interface UninstallActionResult {
  ok: boolean;
  canceled?: boolean;
  message: string;
}
