import { ChildProcessWithoutNullStreams, spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';
import { NormalizedRect, ScreenSubtitleEvent } from '../shared/types';

interface TimedBoxEntry {
  captureTime: number;
  normalizedBox: NormalizedRect | null;
}

interface RawOCRLine {
  text: string;
  x: number;
  y: number;
  w: number;
  h: number;
}

/**
 * Persistent Windows 10/11 Native WinRT OCR worker (`Windows.Media.Ocr.OcrEngine`, zh-Hant).
 * Receives pre-cropped bottom 21% strip PNG frames from the Theater canvas (~6Hz),
 * maps boxes cleanly back to full 16:9 normalized top-left coordinates, strictly caps height
 * (<= 13.5% of video so it NEVER covers half the screen), and debounces 3-hit disappearances!
 */
export class WindowsScreenSubtitleAnalyzer {
  private worker: ChildProcessWithoutNullStreams | null = null;
  private isBusy = false;
  private enabled = true;
  private lastScanTime = 0;
  private readonly minScanInterval = 0.16;

  // Strip geometry matches the renderer's exact crop: bottom 21%, centered 88% (top-left coords)
  private readonly stripNorm: NormalizedRect = { x: 0.06, y: 0.78, width: 0.88, height: 0.21 };

  private confirmedText = '';
  private confirmedBox: NormalizedRect | null = null;
  private pendingText: string | null = null;
  private pendingBox: NormalizedRect | null = null;
  private pendingStartTime = 0;
  private pendingHits = 0;

  private boxTimeline: TimedBoxEntry[] = [];
  private onEvent: (ev: ScreenSubtitleEvent) => void;
  private scriptPath: string;
  private pendingCaptureTime = 0;

  constructor(scriptPath: string, onEvent: (ev: ScreenSubtitleEvent) => void) {
    this.scriptPath = scriptPath;
    this.onEvent = onEvent;
  }

  public setEnabled(enabled: boolean): void {
    this.enabled = enabled;
    if (!enabled) {
      this.boxTimeline = [];
    }
  }

  public start(): void {
    this.reset();
    if (process.platform !== 'win32') return;
    if (!fs.existsSync(this.scriptPath)) return;
    if (this.worker) return;

    try {
      const child = spawn(
        'powershell.exe',
        ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', this.scriptPath],
        { windowsHide: true, stdio: ['pipe', 'pipe', 'pipe'] }
      );
      this.worker = child;

      const rl = readline.createInterface({ input: child.stdout });
      rl.on('line', (line) => {
        this.isBusy = false;
        try {
          const parsed = JSON.parse(line) as { ok?: boolean; lines?: RawOCRLine[] };
          if (parsed.ok && Array.isArray(parsed.lines)) {
            this.handleOCRResult(parsed.lines, this.pendingCaptureTime);
          }
        } catch {
          // Ignore non-JSON banner lines
        }
      });

      child.on('exit', () => {
        this.worker = null;
        this.isBusy = false;
      });
    } catch {
      this.worker = null;
    }
  }

  public stop(): void {
    this.reset();
    if (this.worker) {
      try {
        this.worker.stdin.end();
        this.worker.kill();
      } catch {
        // Ignore
      }
      this.worker = null;
    }
    this.isBusy = false;
  }

  public reset(): void {
    this.lastScanTime = 0;
    this.confirmedText = '';
    this.confirmedBox = null;
    this.pendingText = null;
    this.pendingBox = null;
    this.pendingHits = 0;
    this.pendingStartTime = 0;
    this.boxTimeline = [];
  }

  public shiftTimestamps(delta: number): void {
    if (Math.abs(delta) <= 0.001) return;
    for (const entry of this.boxTimeline) {
      entry.captureTime += delta;
    }
  }

  public activeNormalizedBox(displayTime: number): NormalizedRect | null {
    for (let i = this.boxTimeline.length - 1; i >= 0; i--) {
      const entry = this.boxTimeline[i];
      if (entry.captureTime <= displayTime) {
        return displayTime - entry.captureTime <= 1.4 ? entry.normalizedBox : null;
      }
    }
    return null;
  }

  public submitStripPNG(pngBase64: string, captureTime: number): void {
    if (!this.enabled || !this.worker || this.isBusy) return;
    if (captureTime - this.lastScanTime < this.minScanInterval) return;

    this.isBusy = true;
    this.lastScanTime = captureTime;
    this.pendingCaptureTime = captureTime;
    try {
      this.worker.stdin.write(pngBase64 + '\n');
    } catch {
      this.isBusy = false;
    }
  }

  private handleOCRResult(rawLines: RawOCRLine[], captureTime: number): void {
    const candidates: Array<{ text: string; box: NormalizedRect; score: number }> = [];

    for (const item of rawLines) {
      const cleaned = cleanChineseOCRText(item.text);
      if (!cleaned) continue;

      // Exact unconditional linear projection from bottom strip [0...1] -> full 16:9 frame top-left [0...1]
      const fullBox: NormalizedRect = {
        x: this.stripNorm.x + item.x * this.stripNorm.width,
        y: this.stripNorm.y + item.y * this.stripNorm.height,
        width: item.w * this.stripNorm.width,
        height: item.h * this.stripNorm.height
      };
      const midX = fullBox.x + fullBox.width / 2;
      const midY = fullBox.y + fullBox.height / 2;

      // Strict official-subtitle geometry filter (in top-left [0...1]): bottom 22% (y: 0.78..0.99), centered!
      if (
        fullBox.height < 0.018 ||
        fullBox.height > 0.105 ||
        fullBox.width < 0.022 ||
        fullBox.width > 0.84 ||
        Math.abs(midX - 0.5) > 0.22
      ) {
        continue;
      }

      const score = 1.0 - Math.abs(midX - 0.5) * 1.5 - Math.abs(midY - 0.915) * 2.0;
      candidates.push({ text: cleaned, box: fullBox, score });
    }

    // Cluster ONLY around the primary official subtitle line (max 2 closely stacked lines, <= 13.5% height!)
    let selected: Array<{ text: string; box: NormalizedRect }> = [];
    if (candidates.length > 0) {
      candidates.sort((a, b) => b.score - a.score);
      const anchor = candidates[0];
      selected = [{ text: anchor.text, box: anchor.box }];
      for (let i = 1; i < candidates.length; i++) {
        const other = candidates[i];
        const gap = Math.max(
          0,
          other.box.y - (anchor.box.y + anchor.box.height),
          anchor.box.y - (other.box.y + other.box.height)
        );
        const u = unionRect(anchor.box, other.box);
        const otherMidX = other.box.x + other.box.width / 2;
        if (gap <= 0.035 && Math.abs(otherMidX - 0.5) <= 0.18 && u.height <= 0.135 && u.width <= 0.82) {
          selected.push({ text: other.text, box: other.box });
        }
      }
      selected.sort((a, b) => a.box.y - b.box.y);
    }

    const detectedText = selected.map((s) => s.text).join(' ');
    let unionBox: NormalizedRect | null = selected.reduce<NormalizedRect | null>(
      (acc, cur) => (acc ? unionRect(acc, cur.box) : cur.box),
      null
    );

    if (unionBox) {
      const h = Math.min(0.135, Math.max(0.038, unionBox.height));
      const w = Math.min(0.82, Math.max(0.10, unionBox.width));
      const midX = unionBox.x + unionBox.width / 2;
      const midY = unionBox.y + unionBox.height / 2;
      unionBox = {
        x: Math.max(0.06, Math.min(0.94 - w, midX - w / 2)),
        y: Math.max(0.78, Math.min(0.985 - h, midY - h / 2)),
        width: w,
        height: h
      };
    }

    this.processTransition(detectedText, unionBox, captureTime);
  }

  private processTransition(detectedText: string, box: NormalizedRect | null, captureTime: number): void {
    if (areSimilarOCR(detectedText, this.confirmedText)) {
      this.pendingText = null;
      this.pendingBox = null;
      this.pendingHits = 0;
      if (detectedText.length > this.confirmedText.length && detectedText) {
        this.confirmedText = detectedText;
      }
      if (box) {
        this.confirmedBox = this.confirmedBox
          ? {
              x: this.confirmedBox.x * 0.65 + box.x * 0.35,
              y: this.confirmedBox.y * 0.65 + box.y * 0.35,
              width: this.confirmedBox.width * 0.65 + box.width * 0.35,
              height: this.confirmedBox.height * 0.65 + box.height * 0.35
            }
          : box;
      }
      this.recordBox(captureTime, this.confirmedBox);
      if (this.confirmedText) {
        this.onEvent({
          captureTime,
          text: this.confirmedText,
          normalizedBox: this.confirmedBox,
          changeKind: 'steady'
        });
      }
      return;
    }

    if (this.pendingText !== null && areSimilarOCR(detectedText, this.pendingText)) {
      this.pendingHits++;
      if (detectedText.length > this.pendingText.length) this.pendingText = detectedText;
      if (box) this.pendingBox = box;
    } else {
      this.pendingText = detectedText;
      this.pendingBox = box;
      this.pendingStartTime = captureTime;
      this.pendingHits = 1;
    }

    const requiredHits = detectedText === '' ? 3 : this.confirmedText === '' && detectedText.length >= 2 ? 1 : 2;
    if (this.pendingHits < requiredHits) {
      this.recordBox(captureTime, this.confirmedBox);
      return;
    }

    const prev = this.confirmedText;
    const next = this.pendingText ?? detectedText;
    const nextBox = next === '' ? null : this.pendingBox ?? box;
    const exactTime = this.pendingStartTime;

    this.confirmedText = next;
    this.confirmedBox = nextBox;
    this.pendingText = null;
    this.pendingBox = null;
    this.pendingHits = 0;
    this.recordBox(captureTime, this.confirmedBox);

    if (prev === '' && next !== '') {
      this.onEvent({ captureTime: exactTime, text: next, normalizedBox: this.confirmedBox, changeKind: 'appeared' });
    } else if (prev !== '' && next === '') {
      this.onEvent({
        captureTime: exactTime,
        text: '',
        normalizedBox: null,
        changeKind: 'disappeared',
        previousText: prev
      });
    } else {
      this.onEvent({
        captureTime: exactTime,
        text: next,
        normalizedBox: this.confirmedBox,
        changeKind: 'changed',
        previousText: prev
      });
    }
  }

  private recordBox(captureTime: number, box: NormalizedRect | null): void {
    this.boxTimeline.push({ captureTime, normalizedBox: box });
    if (this.boxTimeline.length > 380) {
      this.boxTimeline.splice(0, this.boxTimeline.length - 300);
    }
  }
}

function unionRect(a: NormalizedRect, b: NormalizedRect): NormalizedRect {
  const minX = Math.min(a.x, b.x);
  const minY = Math.min(a.y, b.y);
  const maxX = Math.max(a.x + a.width, b.x + b.width);
  const maxY = Math.max(a.y + a.height, b.y + b.height);
  return { x: minX, y: minY, width: maxX - minX, height: maxY - minY };
}

function cleanChineseOCRText(raw: string): string {
  const trimmed = raw.replace(/\s+/g, ' ').trim();
  return /[\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF]/.test(trimmed) ? trimmed : '';
}

function areSimilarOCR(a: string, b: string): boolean {
  if (a === b) return true;
  const na = a.replace(/[\s\p{P}]/gu, '');
  const nb = b.replace(/[\s\p{P}]/gu, '');
  if (na === nb) return true;
  if (!na || !nb) return false;
  if (na.includes(nb) || nb.includes(na)) {
    return Math.min(na.length, nb.length) / Math.max(na.length, nb.length) >= 0.6;
  }
  const setA = new Set(Array.from(na));
  const setB = new Set(Array.from(nb));
  let common = 0;
  for (const ch of setA) if (setB.has(ch)) common++;
  return common / Math.max(setA.size, setB.size) >= 0.58;
}

export function resolveOCRWorkerScriptPath(isPackaged: boolean, resourcesPath: string): string {
  if (isPackaged) {
    return path.join(resourcesPath, 'scripts', 'win_ocr_worker.ps1');
  }
  return path.resolve(__dirname, '..', '..', 'Scripts', 'win_ocr_worker.ps1');
}
