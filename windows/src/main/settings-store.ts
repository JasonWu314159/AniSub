import fs from 'node:fs';
import path from 'node:path';
import { DEFAULT_SETTINGS, type AniSubSettings } from '../shared/types';

export const SETTINGS_SCHEMA_VERSION = 1;
export const SETTINGS_FILENAME = 'anisub-settings.json';
export const SETTINGS_BACKUP_FILENAME = 'anisub-settings.json.bak';

export interface StoredSettingsPayload {
  schemaVersion: number;
  settings: Partial<AniSubSettings>;
  encryptedKeys?: {
    gemini?: string;
    openAI?: string;
  };
}

export interface SecretCipher {
  isAvailable(): boolean;
  encrypt(plain: string): string;
  decrypt(stored: string): string;
}

export interface SettingsMigrationResult {
  payload: StoredSettingsPayload;
  migrated: boolean;
}

function clampNumber(value: unknown, min: number, max: number, fallback: number): number {
  if (typeof value !== 'number' || !Number.isFinite(value)) return fallback;
  return Math.max(min, Math.min(max, value));
}

/**
 * Backward-compatible settings payload migration & sanitization.
 * Preserves existing user settings across upgrades (including legacy v0 payloads without schemaVersion)
 * while clamping out-of-range numeric values cleanly.
 */
export function migrateSettingsPayload(raw: unknown): SettingsMigrationResult {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new Error('Settings payload must be a JSON object.');
  }

  const record = raw as Record<string, unknown>;
  const rawVersion = typeof record.schemaVersion === 'number' && Number.isInteger(record.schemaVersion)
    ? record.schemaVersion
    : 0;

  if (rawVersion < 0) {
    throw new Error(`Invalid settings schemaVersion: ${rawVersion}`);
  }

  const rawSettings =
    record.settings && typeof record.settings === 'object' && !Array.isArray(record.settings)
      ? (record.settings as Partial<AniSubSettings>)
      : {};

  const merged: AniSubSettings = {
    ...DEFAULT_SETTINGS,
    ...rawSettings
  };

  merged.lookAheadDelaySeconds = clampNumber(merged.lookAheadDelaySeconds, 2.0, 8.0, DEFAULT_SETTINGS.lookAheadDelaySeconds);
  merged.subtitleSyncOffsetSeconds = clampNumber(
    merged.subtitleSyncOffsetSeconds,
    -2.5,
    2.5,
    DEFAULT_SETTINGS.subtitleSyncOffsetSeconds
  );
  merged.theaterVolume = clampNumber(merged.theaterVolume, 0.0, 1.0, DEFAULT_SETTINGS.theaterVolume);
  merged.overlayFontSize = clampNumber(merged.overlayFontSize, 14, 48, DEFAULT_SETTINGS.overlayFontSize);
  merged.overlayBackgroundOpacity = clampNumber(
    merged.overlayBackgroundOpacity,
    0.0,
    1.0,
    DEFAULT_SETTINGS.overlayBackgroundOpacity
  );
  merged.frostedCoverWidth = clampNumber(merged.frostedCoverWidth, 200, 1000, DEFAULT_SETTINGS.frostedCoverWidth);
  merged.frostedCoverHeight = clampNumber(merged.frostedCoverHeight, 32, 160, DEFAULT_SETTINGS.frostedCoverHeight);

  const encryptedKeys =
    record.encryptedKeys && typeof record.encryptedKeys === 'object' && !Array.isArray(record.encryptedKeys)
      ? (record.encryptedKeys as { gemini?: string; openAI?: string })
      : undefined;

  return {
    payload: {
      schemaVersion: Math.max(SETTINGS_SCHEMA_VERSION, rawVersion),
      settings: merged,
      encryptedKeys
    },
    migrated: rawVersion < SETTINGS_SCHEMA_VERSION
  };
}

function createElectronSafeStorageCipher(): SecretCipher {
  return {
    isAvailable(): boolean {
      try {
        // Lazy require so pure Node unit tests can import SettingsStore without Electron runtime
        // eslint-disable-next-line @typescript-eslint/no-require-imports
        const electron = require('electron') as typeof import('electron');
        return Boolean(electron?.safeStorage?.isEncryptionAvailable?.());
      } catch {
        return false;
      }
    },
    encrypt(plain: string): string {
      try {
        // eslint-disable-next-line @typescript-eslint/no-require-imports
        const electron = require('electron') as typeof import('electron');
        if (electron?.safeStorage?.isEncryptionAvailable?.()) {
          return 'dpapi:' + electron.safeStorage.encryptString(plain).toString('base64');
        }
      } catch {
        // Fall through to base64 encoding only when OS keyring is unavailable
      }
      return 'plain:' + Buffer.from(plain, 'utf8').toString('base64');
    },
    decrypt(stored: string): string {
      try {
        if (stored.startsWith('dpapi:')) {
          // eslint-disable-next-line @typescript-eslint/no-require-imports
          const electron = require('electron') as typeof import('electron');
          if (electron?.safeStorage?.isEncryptionAvailable?.()) {
            const buf = Buffer.from(stored.slice('dpapi:'.length), 'base64');
            return electron.safeStorage.decryptString(buf);
          }
        }
        if (stored.startsWith('plain:')) {
          return Buffer.from(stored.slice('plain:'.length), 'base64').toString('utf8');
        }
      } catch {
        // Ignore corrupted secret
      }
      return '';
    }
  };
}

export class SettingsStore {
  private readonly filePath: string;
  private readonly backupPath: string;
  private readonly cipher: SecretCipher;
  private cached: AniSubSettings;
  private recoveryNotice: string | null = null;

  constructor(baseDir: string, cipher?: SecretCipher) {
    this.filePath = path.join(baseDir, SETTINGS_FILENAME);
    this.backupPath = path.join(baseDir, SETTINGS_BACKUP_FILENAME);
    this.cipher = cipher ?? createElectronSafeStorageCipher();
    this.cached = this.loadFromDisk();
  }

  public get(): AniSubSettings {
    return { ...this.cached };
  }

  public getRecoveryNotice(): string | null {
    return this.recoveryNotice;
  }

  public update(patch: Partial<AniSubSettings>): AniSubSettings {
    this.cached = { ...this.cached, ...patch };
    this.saveToDisk();
    return this.get();
  }

  private loadFromDisk(): AniSubSettings {
    const primary = this.tryReadAndMigrate(this.filePath);
    if (primary.ok) {
      if (primary.migrated) {
        this.cached = primary.settings;
        this.saveToDisk();
      }
      return primary.settings;
    }

    // If primary settings existed but were corrupted, preserve a copy and recover from .bak cleanly
    if (fs.existsSync(this.filePath)) {
      const corruptCopy = `${this.filePath}.corrupt-${Date.now()}`;
      try {
        fs.copyFileSync(this.filePath, corruptCopy);
      } catch {
        // Ignore backup copy failure
      }

      const backup = this.tryReadAndMigrate(this.backupPath);
      if (backup.ok) {
        this.recoveryNotice = '偵測到設定檔損毀，已自動從上一份有效備份還原您的設定。';
        this.cached = backup.settings;
        this.saveToDisk();
        return backup.settings;
      }

      this.recoveryNotice = '偵測到設定檔損毀且無可用備份，已安全重置為預設值（原檔已留存為 .corrupt 備份）。';
      return { ...DEFAULT_SETTINGS };
    }

    // Primary does not exist yet (fresh install), check if a backup exists
    const backup = this.tryReadAndMigrate(this.backupPath);
    if (backup.ok) {
      return backup.settings;
    }
    return { ...DEFAULT_SETTINGS };
  }

  private tryReadAndMigrate(
    targetPath: string
  ): { ok: true; settings: AniSubSettings; migrated: boolean } | { ok: false } {
    try {
      if (!fs.existsSync(targetPath)) return { ok: false };
      const raw = fs.readFileSync(targetPath, 'utf8');
      const parsed: unknown = JSON.parse(raw);
      const { payload, migrated } = migrateSettingsPayload(parsed);
      const merged: AniSubSettings = {
        ...DEFAULT_SETTINGS,
        ...payload.settings
      };

      if (payload.encryptedKeys) {
        if (payload.encryptedKeys.gemini) {
          merged.geminiAPIKey = this.cipher.decrypt(payload.encryptedKeys.gemini);
        }
        if (payload.encryptedKeys.openAI) {
          merged.openAIAPIKey = this.cipher.decrypt(payload.encryptedKeys.openAI);
        }
      }
      return { ok: true, settings: merged, migrated };
    } catch {
      return { ok: false };
    }
  }

  private saveToDisk(): void {
    try {
      const dir = path.dirname(this.filePath);
      fs.mkdirSync(dir, { recursive: true });

      const cleanSettings: Partial<AniSubSettings> = { ...this.cached };
      const geminiRaw = cleanSettings.geminiAPIKey ?? '';
      const openAIRaw = cleanSettings.openAIAPIKey ?? '';
      delete cleanSettings.geminiAPIKey;
      delete cleanSettings.openAIAPIKey;

      const payload: StoredSettingsPayload = {
        schemaVersion: SETTINGS_SCHEMA_VERSION,
        settings: cleanSettings,
        encryptedKeys: {
          gemini: geminiRaw ? this.cipher.encrypt(geminiRaw) : undefined,
          openAI: openAIRaw ? this.cipher.encrypt(openAIRaw) : undefined
        }
      };

      // Atomic save + rolling valid backup so a crash/power loss mid-write never corrupts user settings
      const tempPath = `${this.filePath}.tmp`;
      fs.writeFileSync(tempPath, JSON.stringify(payload, null, 2), 'utf8');
      if (fs.existsSync(this.filePath)) {
        try {
          fs.copyFileSync(this.filePath, this.backupPath);
        } catch {
          // Best-effort backup
        }
      }
      fs.renameSync(tempPath, this.filePath);
    } catch (err) {
      console.error('[SettingsStore] Failed to save settings:', err);
    }
  }
}
