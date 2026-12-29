import { execFile, spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { AppManagedPaths, UpdateCheckResult } from '../shared/types';

// Canonical Windows packaging & release identifiers (kept in sync with package.json & Scripts/installer.nsh)
export const APP_NAME = 'AniSub';
export const APP_PUBLISHER = 'Jason';
export const APP_ID = 'com.jason.AniSub.Windows';
export const APP_UNINSTALL_GUID = '8b5d2b3c-6d7a-4f3b-9e6c-1f2a4c7d8e90';
export const UNINSTALLER_FILENAME = 'Uninstall AniSub.exe';
export const SETUP_FILENAME_X64 = 'AniSub-Setup-x64.exe';
export const SETUP_SHA256_FILENAME_X64 = 'AniSub-Setup-x64.exe.sha256';
export const UNINSTALL_FULL_CLEAN_ARG = '/FULLCLEAN';

export const OFFICIAL_RELEASES_URL = 'https://github.com/JasonWu314159/AniSub/releases';
export const OFFICIAL_LATEST_RELEASE_API_URL = 'https://api.github.com/repos/JasonWu314159/AniSub/releases/latest';
export const ALLOWED_RELEASE_DOWNLOAD_PREFIX = 'https://github.com/JasonWu314159/AniSub/releases/download/';

export const OFFICIAL_WHISPER_RELEASES_URL = 'https://github.com/ggml-org/whisper.cpp/releases';
export const OFFICIAL_WHISPER_MODEL_URL =
  'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin';

export interface GitHubReleaseAsset {
  name?: string;
  browser_download_url?: string;
  digest?: string;
  size?: number;
}

export interface GitHubLatestReleasePayload {
  tag_name?: string;
  name?: string;
  html_url?: string;
  body?: string;
  draft?: boolean;
  prerelease?: boolean;
  assets?: GitHubReleaseAsset[];
}

export interface PathResolverEnv {
  execPath: string;
  isPackaged: boolean;
  appDataDir: string;
  localAppDataDir: string;
  documentsDir: string;
  uninstallerOverride?: string | null;
}

/**
 * Resolves all AniSub-owned installation and private data directories.
 * User documents (`userDocumentsDir`) are kept strictly separate from App private data.
 */
export function resolveAppManagedPaths(env: PathResolverEnv): AppManagedPaths {
  const installDir = path.dirname(env.execPath);
  const roamingDataDir = path.join(env.appDataDir, APP_NAME);
  const localDataDir = path.join(env.localAppDataDir, APP_NAME);
  const whisperDir = path.join(localDataDir, 'whisper');
  const updateStagingDir = path.join(localDataDir, 'updates');

  let uninstallerPath: string | null = null;
  if (env.uninstallerOverride) {
    uninstallerPath = env.uninstallerOverride;
  } else if (env.isPackaged) {
    const candidate = path.join(installDir, UNINSTALLER_FILENAME);
    if (fs.existsSync(candidate)) {
      uninstallerPath = candidate;
    }
  }

  return {
    installDir,
    execPath: env.execPath,
    uninstallerPath,
    roamingDataDir,
    localDataDir,
    whisperDir,
    updateStagingDir,
    userDocumentsDir: env.documentsDir
  };
}

/**
 * Detects if a packaged binary is being executed directly out of Downloads or a Temp directory,
 * which violates the installed-app deployment rule.
 */
export function isRunningFromTempOrDownloads(execPath: string, isPackaged: boolean): boolean {
  if (!isPackaged) return false;
  const normalized = execPath.replace(/\//g, '\\').toLowerCase();
  const tempRoot = os.tmpdir().replace(/\//g, '\\').toLowerCase();
  if (tempRoot && normalized.startsWith(tempRoot)) {
    return true;
  }
  return (
    normalized.includes('\\downloads\\') ||
    normalized.includes('\\appdata\\local\\temp\\') ||
    normalized.includes('\\windows\\temp\\')
  );
}

/**
 * Parses and compares semantic version numbers (e.g. "1.0.0" vs "v1.1.0").
 * Returns -1 if a < b, 0 if equal, 1 if a > b.
 */
export function compareSemver(a: string, b: string): number {
  const parse = (raw: string): [number, number, number] => {
    const cleaned = raw.trim().replace(/^v/i, '').split(/[-+]/)[0] ?? '0.0.0';
    const parts = cleaned.split('.').map((p) => {
      const n = Number.parseInt(p, 10);
      return Number.isFinite(n) && n >= 0 ? n : 0;
    });
    return [parts[0] ?? 0, parts[1] ?? 0, parts[2] ?? 0];
  };

  const [aMaj, aMin, aPat] = parse(a);
  const [bMaj, bMin, bPat] = parse(b);
  if (aMaj !== bMaj) return aMaj < bMaj ? -1 : 1;
  if (aMin !== bMin) return aMin < bMin ? -1 : 1;
  if (aPat !== bPat) return aPat < bPat ? -1 : 1;
  return 0;
}

/**
 * Strictly restricts automatic update downloads to HTTPS URLs under the official AniSub GitHub Releases path.
 */
export function isApprovedReleaseDownloadURL(rawUrl: string): boolean {
  const trimmed = rawUrl.trim();
  if (!trimmed.startsWith(ALLOWED_RELEASE_DOWNLOAD_PREFIX)) return false;
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol !== 'https:') return false;
    if (parsed.hostname.toLowerCase() !== 'github.com') return false;
    if (parsed.pathname.includes('..')) return false;
    const expectedPathPrefix = '/JasonWu314159/AniSub/releases/download/';
    if (!parsed.pathname.startsWith(expectedPathPrefix)) return false;
    return parsed.pathname.endsWith(`/${SETUP_FILENAME_X64}`) || parsed.pathname.endsWith(`/${SETUP_SHA256_FILENAME_X64}`);
  } catch {
    return false;
  }
}

/**
 * Strictly validates that an external URL is an approved HTTPS official GitHub Releases page.
 */
export function isApprovedReleasesPageURL(rawUrl: string): boolean {
  try {
    const parsed = new URL(rawUrl.trim());
    return (
      parsed.protocol === 'https:' &&
      parsed.hostname.toLowerCase() === 'github.com' &&
      parsed.pathname.startsWith('/JasonWu314159/AniSub/releases')
    );
  } catch {
    return false;
  }
}

/**
 * Parses standard sha256sum / PowerShell Get-FileHash output into a normalized 64-char lowercase hex digest.
 */
export function parseSha256Text(rawText: string, expectedFilename = SETUP_FILENAME_X64): string | null {
  const lines = rawText
    .split(/\r?\n/)
    .map((l) => l.trim())
    .filter(Boolean);

  for (const line of lines) {
    const matchWithFile = line.match(/^([0-9a-fA-F]{64})\s+\*?(.+)$/);
    if (matchWithFile) {
      const hash = matchWithFile[1].toLowerCase();
      const filePart = matchWithFile[2].trim();
      if (path.basename(filePart).toLowerCase() === expectedFilename.toLowerCase()) {
        return hash;
      }
    }
  }

  for (const line of lines) {
    const bareMatch = line.match(/^([0-9a-fA-F]{64})$/);
    if (bareMatch) {
      return bareMatch[1].toLowerCase();
    }
  }
  return null;
}

/**
 * Extracts a verified 64-char SHA-256 hex digest from either GitHub's `asset.digest` field
 * (`sha256:<hex>`) or a companion `.sha256` release asset file.
 */
export function extractAssetSha256(asset: GitHubReleaseAsset | undefined, companionSha256Text?: string | null): string | null {
  if (asset?.digest) {
    const m = asset.digest.trim().match(/^sha256:([0-9a-fA-F]{64})$/i);
    if (m) return m[1].toLowerCase();
  }
  if (companionSha256Text) {
    return parseSha256Text(companionSha256Text, asset?.name ?? SETUP_FILENAME_X64);
  }
  return null;
}

export async function computeFileSha256(filePath: string): Promise<string> {
  return new Promise<string>((resolve, reject) => {
    const hash = crypto.createHash('sha256');
    const stream = fs.createReadStream(filePath);
    stream.on('data', (chunk) => hash.update(chunk));
    stream.on('error', reject);
    stream.on('end', () => resolve(hash.digest('hex').toLowerCase()));
  });
}

export function buildUninstallArgs(fullClean: boolean): string[] {
  return fullClean ? [UNINSTALL_FULL_CLEAN_ARG] : [];
}

/**
 * Resolves the official NSIS uninstaller registered in Windows HKCU Uninstall registry,
 * falling back to `<installDir>\Uninstall AniSub.exe`. Never returns an unverified path.
 */
export async function resolveRegisteredUninstaller(installDir: string, isPackaged: boolean): Promise<string | null> {
  if (process.platform !== 'win32' || !isPackaged) return null;

  const direct = path.join(installDir, UNINSTALLER_FILENAME);
  if (fs.existsSync(direct)) {
    return direct;
  }

  const candidateKeys = [
    `HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\${APP_UNINSTALL_GUID}`,
    `HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\{${APP_UNINSTALL_GUID}}`
  ];

  for (const regKey of candidateKeys) {
    const regValue = await new Promise<string | null>((resolve) => {
      execFile(
        'reg.exe',
        ['query', regKey, '/v', 'UninstallString'],
        { windowsHide: true, timeout: 4000 },
        (err, stdout) => {
          if (err || !stdout) {
            resolve(null);
            return;
          }
          const match = stdout.match(/UninstallString\s+REG_\w+\s+(.+)/i);
          if (!match) {
            resolve(null);
            return;
          }
          const raw = match[1].trim();
          const quoted = raw.match(/^"([^"]+)"/);
          const exePath = quoted ? quoted[1] : raw.split(/\s+/)[0];
          resolve(exePath || null);
        }
      );
    });

    if (regValue && path.basename(regValue).toLowerCase() === UNINSTALLER_FILENAME.toLowerCase() && fs.existsSync(regValue)) {
      return regValue;
    }
  }
  return null;
}

/**
 * Checks the official GitHub Releases API over HTTPS for a newer x64 Windows Setup release.
 * Never claims an update is ready unless an approved `AniSub-Setup-x64.exe` asset is present.
 */
export async function checkForOfficialUpdate(
  currentVersion: string,
  signal?: AbortSignal
): Promise<UpdateCheckResult> {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 10_000);
  const onExternalAbort = () => controller.abort();
  signal?.addEventListener('abort', onExternalAbort, { once: true });

  try {
    const resp = await fetch(OFFICIAL_LATEST_RELEASE_API_URL, {
      method: 'GET',
      signal: controller.signal,
      headers: {
        Accept: 'application/vnd.github+json',
        'User-Agent': `${APP_NAME}-Windows/${currentVersion}`
      }
    });

    if (resp.status === 404) {
      return {
        ok: true,
        status: 'noRelease',
        currentVersion,
        releaseUrl: OFFICIAL_RELEASES_URL,
        message: '目前尚未有已發布的官方正式版 Release，可點擊下方按鈕開啟 GitHub Releases 頁面查看。'
      };
    }

    if (!resp.ok) {
      return {
        ok: false,
        status: 'error',
        currentVersion,
        releaseUrl: OFFICIAL_RELEASES_URL,
        message: `查詢官方版本失敗（HTTP ${resp.status}），請稍後再試或直接前往 GitHub Releases 頁面確認。`
      };
    }

    const release = (await resp.json()) as GitHubLatestReleasePayload;
    const latestRaw = (release.tag_name ?? release.name ?? '').trim();
    const latestVersion = latestRaw.replace(/^v/i, '');
    const releaseUrl =
      release.html_url && isApprovedReleasesPageURL(release.html_url) ? release.html_url : OFFICIAL_RELEASES_URL;

    if (!latestVersion) {
      return {
        ok: false,
        status: 'error',
        currentVersion,
        releaseUrl,
        message: '無法解析官方 Release 版本資訊，請改以瀏覽器開啟 GitHub Releases 頁面。'
      };
    }

    if (compareSemver(currentVersion, latestVersion) >= 0) {
      return {
        ok: true,
        status: 'upToDate',
        currentVersion,
        latestVersion,
        releaseUrl,
        message: `目前已是最新版本（v${currentVersion}）。`
      };
    }

    const assets = Array.isArray(release.assets) ? release.assets : [];
    const setupAsset = assets.find((a) => a.name?.toLowerCase() === SETUP_FILENAME_X64.toLowerCase());
    const shaAsset = assets.find((a) => a.name?.toLowerCase() === SETUP_SHA256_FILENAME_X64.toLowerCase());

    if (!setupAsset?.browser_download_url || !isApprovedReleaseDownloadURL(setupAsset.browser_download_url)) {
      return {
        ok: true,
        status: 'updateAvailable',
        currentVersion,
        latestVersion,
        releaseUrl,
        releaseNotes: (release.body ?? '').trim().slice(0, 600),
        message: `發現新版本 v${latestVersion}，但尚未找到核准的 ${SETUP_FILENAME_X64} 安裝包，請前往官方 Releases 頁面確認。`
      };
    }

    let companionShaText: string | null = null;
    if (shaAsset?.browser_download_url && isApprovedReleaseDownloadURL(shaAsset.browser_download_url)) {
      try {
        const shaResp = await fetch(shaAsset.browser_download_url, {
          signal: controller.signal,
          headers: { 'User-Agent': `${APP_NAME}-Windows/${currentVersion}` }
        });
        if (shaResp.ok) {
          companionShaText = await shaResp.text();
        }
      } catch {
        companionShaText = null;
      }
    }

    const expectedSha256 = extractAssetSha256(setupAsset, companionShaText);
    return {
      ok: true,
      status: 'updateAvailable',
      currentVersion,
      latestVersion,
      releaseUrl,
      releaseNotes: (release.body ?? '').trim().slice(0, 600),
      setupAssetName: setupAsset.name ?? SETUP_FILENAME_X64,
      setupDownloadUrl: setupAsset.browser_download_url,
      expectedSha256,
      message: expectedSha256
        ? `發現新版本 v${latestVersion}（已取得官方 SHA-256 校驗值，可安全下載升級）。`
        : `發現新版本 v${latestVersion}（此版本未附帶 SHA-256 校驗值，請前往官方 Releases 頁面手動檢查下載）。`
    };
  } catch (err) {
    const aborted = controller.signal.aborted;
    return {
      ok: false,
      status: 'error',
      currentVersion,
      releaseUrl: OFFICIAL_RELEASES_URL,
      message: aborted
        ? '檢查更新逾時或已取消，請檢查網路連線後重試。'
        : `檢查更新失敗：${err instanceof Error ? err.message : String(err)}`
    };
  } finally {
    clearTimeout(timeout);
    signal?.removeEventListener('abort', onExternalAbort);
  }
}

/**
 * Downloads `AniSub-Setup-x64.exe` strictly from an approved official Release URL,
 * verifies its exact SHA-256 checksum, and removes temporary files cleanly on any failure.
 */
export async function downloadVerifiedSetupInstaller(params: {
  downloadUrl: string;
  expectedSha256: string | null | undefined;
  stagingDir: string;
  currentVersion: string;
  signal?: AbortSignal;
}): Promise<{ ok: boolean; installerPath?: string; verifiedSha256?: string; message: string }> {
  if (!isApprovedReleaseDownloadURL(params.downloadUrl)) {
    return {
      ok: false,
      message: '拒絕下載：更新來源不在官方核准的 GitHub Releases 網域內。原有版本未受影響。'
    };
  }

  const expected = params.expectedSha256?.trim().toLowerCase() ?? '';
  if (!/^[0-9a-f]{64}$/.test(expected)) {
    return {
      ok: false,
      message: '拒絕自動執行：缺少有效的官方 SHA-256 校驗值。請開啟官方 GitHub Releases 頁面手動確認下載。'
    };
  }

  fs.mkdirSync(params.stagingDir, { recursive: true });
  const tempPath = path.join(params.stagingDir, `${SETUP_FILENAME_X64}.download`);
  const finalPath = path.join(params.stagingDir, SETUP_FILENAME_X64);

  const safeCleanup = (target: string) => {
    try {
      if (fs.existsSync(target)) fs.unlinkSync(target);
    } catch {
      // Ignore cleanup failure
    }
  };

  safeCleanup(tempPath);

  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 180_000);
  const onExternalAbort = () => controller.abort();
  params.signal?.addEventListener('abort', onExternalAbort, { once: true });

  try {
    const resp = await fetch(params.downloadUrl, {
      method: 'GET',
      redirect: 'follow',
      signal: controller.signal,
      headers: { 'User-Agent': `${APP_NAME}-Windows/${params.currentVersion}` }
    });

    if (!resp.ok || !resp.body) {
      return {
        ok: false,
        message: `下載安裝包失敗（HTTP ${resp.status}）。已保留現有版本，請稍後再試或前往官方 Releases 下載。`
      };
    }

    const arrayBuf = await resp.arrayBuffer();
    const buf = Buffer.from(arrayBuf);
    // Validate Windows PE executable header ("MZ") before writing final file
    if (buf.length < 1024 || buf[0] !== 0x4d || buf[1] !== 0x5a) {
      return {
        ok: false,
        message: '下載檔案格式異常（非有效 Windows 安裝程式），已中止更新並保留原版本。'
      };
    }

    fs.writeFileSync(tempPath, buf);
    const actualSha256 = await computeFileSha256(tempPath);
    if (actualSha256 !== expected) {
      safeCleanup(tempPath);
      return {
        ok: false,
        message: `安裝包 SHA-256 校驗失敗（檔案可能受損或不相符），已刪除暫存檔並保留原版本。`
      };
    }

    safeCleanup(finalPath);
    fs.renameSync(tempPath, finalPath);
    return {
      ok: true,
      installerPath: finalPath,
      verifiedSha256: actualSha256,
      message: '已驗證官方安裝包 SHA-256，即將啟動安裝程式進行原地升級。'
    };
  } catch (err) {
    safeCleanup(tempPath);
    return {
      ok: false,
      message: controller.signal.aborted
        ? '下載更新已取消或逾時，已清理暫存檔並保留現有版本。'
        : `下載更新發生錯誤：${err instanceof Error ? err.message : String(err)}。已保留現有版本。`
    };
  } finally {
    clearTimeout(timeout);
    params.signal?.removeEventListener('abort', onExternalAbort);
  }
}

/**
 * Launches the verified Windows Setup executable detached so the current app can exit cleanly
 * before NSIS upgrades files in place.
 */
export function launchDetachedWindowsExecutable(exePath: string, args: string[] = []): void {
  const child = spawn(exePath, args, {
    detached: true,
    stdio: 'ignore',
    windowsHide: false
  });
  child.unref();
}
