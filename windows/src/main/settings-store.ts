import fs from 'node:fs';
import path from 'node:path';
import { app, safeStorage } from 'electron';
import { AniSubSettings, DEFAULT_SETTINGS } from '../shared/types';

interface StoredPayload {
  settings: Partial<AniSubSettings>;
  encryptedKeys?: {
    gemini?: string;
    openAI?: string;
  };
}

export class SettingsStore {
  private readonly filePath: string;
  private cached: AniSubSettings;

  constructor() {
    this.filePath = path.join(app.getPath('userData'), 'anisub-settings.json');
    this.cached = this.loadFromDisk();
  }

  public get(): AniSubSettings {
    return { ...this.cached };
  }

  public update(patch: Partial<AniSubSettings>): AniSubSettings {
    this.cached = { ...this.cached, ...patch };
    this.saveToDisk();
    return this.get();
  }

  private loadFromDisk(): AniSubSettings {
    try {
      if (!fs.existsSync(this.filePath)) {
        return { ...DEFAULT_SETTINGS };
      }
      const raw = fs.readFileSync(this.filePath, 'utf8');
      const parsed = JSON.parse(raw) as StoredPayload;
      const merged: AniSubSettings = {
        ...DEFAULT_SETTINGS,
        ...(parsed.settings ?? {})
      };

      if (parsed.encryptedKeys) {
        if (parsed.encryptedKeys.gemini) {
          merged.geminiAPIKey = this.decryptSecret(parsed.encryptedKeys.gemini);
        }
        if (parsed.encryptedKeys.openAI) {
          merged.openAIAPIKey = this.decryptSecret(parsed.encryptedKeys.openAI);
        }
      }
      return merged;
    } catch {
      return { ...DEFAULT_SETTINGS };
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

      const payload: StoredPayload = {
        settings: cleanSettings,
        encryptedKeys: {
          gemini: geminiRaw ? this.encryptSecret(geminiRaw) : undefined,
          openAI: openAIRaw ? this.encryptSecret(openAIRaw) : undefined
        }
      };

      fs.writeFileSync(this.filePath, JSON.stringify(payload, null, 2), 'utf8');
    } catch (err) {
      console.error('[SettingsStore] Failed to save settings:', err);
    }
  }

  private encryptSecret(plain: string): string {
    try {
      if (safeStorage.isEncryptionAvailable()) {
        return 'dpapi:' + safeStorage.encryptString(plain).toString('base64');
      }
    } catch {
      // Fallback below if OS keyring is unavailable
    }
    return 'plain:' + Buffer.from(plain, 'utf8').toString('base64');
  }

  private decryptSecret(stored: string): string {
    try {
      if (stored.startsWith('dpapi:') && safeStorage.isEncryptionAvailable()) {
        const buf = Buffer.from(stored.slice('dpapi:'.length), 'base64');
        return safeStorage.decryptString(buf);
      }
      if (stored.startsWith('plain:')) {
        return Buffer.from(stored.slice('plain:'.length), 'base64').toString('utf8');
      }
    } catch {
      // Ignore corrupted secret
    }
    return '';
  }
}
