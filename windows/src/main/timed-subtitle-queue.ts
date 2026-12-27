import type { RubySegment, SubtitleLine } from '../shared/types';

export interface TimedSubtitleEntry {
  id: string;
  startTime: number;
  endTime: number;
  line: SubtitleLine;
}

/**
 * Non-overlapping, deduplicated look-ahead subtitle queue matching our verified macOS AniSub queue:
 * 1. Never spawns overlapping duplicate entries for substring/suffix-overlapping sentences within 3.0s;
 * 2. Enforces strictly non-overlapping time windows so subtitles NEVER jump or flip-flop;
 * 3. Supports atomic Vision refinement upgrades and missed-line Chinese fallbacks BEFORE display!
 */
export class TimedSubtitleQueue {
  private entries: TimedSubtitleEntry[] = [];

  public clear(): void {
    this.entries = [];
  }

  public get pendingCount(): number {
    return this.entries.length;
  }

  public entry(id: string): TimedSubtitleEntry | undefined {
    return this.entries.find((e) => e.id === id);
  }

  public upsertStreaming(
    id: string,
    startTime: number,
    endTime: number,
    line: SubtitleLine,
    nowSec: number = performance.now() / 1000
  ): string {
    const existingIdx = this.entries.findIndex((e) => e.id === id);
    if (existingIdx >= 0) {
      this.entries[existingIdx].endTime = Math.max(this.entries[existingIdx].endTime, endTime);
      const prevText = this.entries[existingIdx].line.originalText;
      const isDowngradeSub = line.originalText.length < prevText.length && prevText.includes(line.originalText);
      if (!isDowngradeSub || line.isFinal) {
        this.entries[existingIdx].line = line;
      }
      return id;
    }

    // Merge into recent overlapping non-fallback entry instead of creating alternating duplicates
    for (let i = this.entries.length - 1; i >= 0; i--) {
      const e = this.entries[i];
      if (
        !e.line.isScreenFallback &&
        Math.abs(e.startTime - startTime) <= 3.0 &&
        TimedSubtitleQueue.isRedundantOverlap(e.line.originalText, line.originalText)
      ) {
        e.endTime = Math.max(e.endTime, endTime);
        if (line.originalText.length >= e.line.originalText.length || line.isFinal) {
          e.line = {
            ...line,
            id: e.id,
            timestampMs: e.line.timestampMs,
            translatedText: line.translatedText ?? e.line.translatedText,
            screenChineseHint: line.screenChineseHint ?? e.line.screenChineseHint,
            isVisionRefined: e.line.isVisionRefined,
            isScreenFallback: false,
            isFinal: line.isFinal || e.line.isFinal
          };
        }
        return e.id;
      }
    }

    // Strictly non-overlapping boundary: cap prior entries before `startTime`
    for (const e of this.entries) {
      if (e.startTime < startTime && e.endTime > startTime - 0.02) {
        e.endTime = Math.max(e.startTime + 0.35, startTime - 0.02);
      }
    }

    let safeStart = startTime;
    const last = this.entries[this.entries.length - 1];
    if (last && safeStart <= last.startTime) {
      safeStart = last.startTime + 0.02;
    }

    this.entries.push({
      id,
      startTime: safeStart,
      endTime: Math.max(safeStart + 1.8, endTime),
      line
    });
    this.entries.sort((a, b) => a.startTime - b.startTime);
    this.pruneOld(nowSec - 35.0);
    return id;
  }

  public insertFinalChunk(
    startTime: number,
    endTime: number,
    line: SubtitleLine,
    nowSec: number = performance.now() / 1000
  ): string {
    return this.upsertStreaming(line.id, startTime, Math.max(startTime + 1.8, endTime + 0.65), line, nowSec);
  }

  public insertScreenFallback(
    startTime: number,
    endTime: number,
    line: SubtitleLine,
    nowSec: number = performance.now() / 1000
  ): void {
    this.entries.push({
      id: line.id,
      startTime,
      endTime: Math.max(startTime + 1.6, endTime),
      line: { ...line, isScreenFallback: true }
    });
    this.entries.sort((a, b) => a.startTime - b.startTime);
    this.pruneOld(nowSec - 35.0);
  }

  public hasAudioEntry(overlappingStart: number, overlappingEnd: number): boolean {
    return this.entries.some(
      (e) => !e.line.isScreenFallback && e.startTime <= overlappingEnd + 0.35 && e.endTime >= overlappingStart - 0.35
    );
  }

  public removeScreenFallback(overlappingTime: number): void {
    this.entries = this.entries.filter(
      (e) => !(e.line.isScreenFallback && overlappingTime >= e.startTime - 0.45 && overlappingTime <= e.endTime + 0.45)
    );
  }

  public sealEndTime(id: string, endTime: number): void {
    const entry = this.entries.find((e) => e.id === id);
    if (entry) {
      entry.endTime = Math.min(entry.endTime, Math.max(entry.startTime + 1.0, endTime));
    }
  }

  public sealEntriesStartedBefore(cutoff: number, capEndTime: number): void {
    for (const e of this.entries) {
      if (e.startTime < cutoff && e.endTime > capEndTime) {
        e.endTime = Math.max(e.startTime + 1.1, capEndTime);
      }
    }
  }

  public applyVisionRefinement(
    id: string,
    refinedText: string,
    rubySegments: RubySegment[],
    fullHiragana: string,
    fullRomaji: string,
    screenChineseHint?: string
  ): SubtitleLine | null {
    const entry = this.entries.find((e) => e.id === id);
    if (!entry) return null;
    entry.line = {
      ...entry.line,
      originalText: refinedText,
      rubySegments,
      fullHiragana,
      fullRomaji,
      screenChineseHint: screenChineseHint || entry.line.screenChineseHint,
      isVisionRefined: true
    };
    return entry.line;
  }

  public attachTranslation(id: string, translatedText: string): void {
    const entry = this.entries.find((e) => e.id === id);
    if (entry) {
      entry.line = { ...entry.line, translatedText };
    }
  }

  public activeLine(displayTime: number): SubtitleLine | null {
    for (let i = this.entries.length - 1; i >= 0; i--) {
      const e = this.entries[i];
      if (displayTime >= e.startTime && displayTime <= e.endTime) {
        return e.line;
      }
    }
    return null;
  }

  public shiftTimestamps(delta: number): void {
    if (Math.abs(delta) <= 0.001) return;
    for (const e of this.entries) {
      e.startTime += delta;
      e.endTime += delta;
    }
  }

  private pruneOld(cutoff: number): void {
    if (this.entries.length > 140) {
      this.entries = this.entries.filter((e) => e.endTime >= cutoff);
    }
  }

  public static isRedundantOverlap(existing: string, incoming: string): boolean {
    if (existing === incoming) return true;
    if (existing.length < 4 || incoming.length < 4) return false;
    if (existing.includes(incoming) || incoming.includes(existing)) return true;
    const checkLen = Math.min(6, Math.min(existing.length, incoming.length));
    if (checkLen >= 4) {
      if (existing.slice(-checkLen) === incoming.slice(-checkLen)) return true;
    }
    return false;
  }
}
