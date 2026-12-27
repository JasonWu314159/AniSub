import type { SubtitleLine } from '../shared/types';
import type { JapaneseFuriganaService } from './furigana-service';

export interface SRTCue {
  startSec: number;
  endSec: number;
  line: SubtitleLine;
}

function parseTimestamp(ts: string): number {
  const m = ts.trim().replace(',', '.').match(/^(?:(\d+):)?(\d{1,2}):(\d{1,2})(?:\.(\d{1,3}))?$/);
  if (!m) return 0;
  const h = Number(m[1] ?? 0);
  const min = Number(m[2] ?? 0);
  const sec = Number(m[3] ?? 0);
  const ms = Number((m[4] ?? '0').padEnd(3, '0'));
  return h * 3600 + min * 60 + sec + ms / 1000;
}

export async function parseSRTOrVTT(
  rawText: string,
  furigana: JapaneseFuriganaService,
  annotateKatakana: boolean
): Promise<SRTCue[]> {
  const cleaned = rawText.replace(/^\uFEFF/, '').replace(/\r\n/g, '\n');
  const blocks = cleaned.split(/\n{2,}/);
  const cues: SRTCue[] = [];

  for (const block of blocks) {
    const lines = block
      .split('\n')
      .map((l) => l.trim())
      .filter(Boolean);
    const timeIdx = lines.findIndex((l) => l.includes('-->'));
    if (timeIdx < 0) continue;

    const [startStr, endStrRaw] = lines[timeIdx].split('-->');
    const endStr = (endStrRaw ?? '').trim().split(/\s+/)[0];
    const startSec = parseTimestamp(startStr);
    const endSec = parseTimestamp(endStr);
    const body = lines
      .slice(timeIdx + 1)
      .join(' ')
      .replace(/<[^>]+>/g, '')
      .trim();
    if (!body) continue;

    const analyzed = await furigana.analyze(body, annotateKatakana);
    cues.push({
      startSec,
      endSec: Math.max(startSec + 0.5, endSec),
      line: {
        id: `srt_${cues.length}`,
        timestampMs: Date.now(),
        originalText: body,
        rubySegments: analyzed.segments,
        fullHiragana: analyzed.fullHiragana,
        fullRomaji: analyzed.fullRomaji,
        isFinal: true
      }
    });
  }
  return cues;
}

export function exportLinesToSRT(
  lines: SubtitleLine[],
  includeHiragana: boolean,
  includeTranslation: boolean
): string {
  if (lines.length === 0) return '';
  const base = lines[0].timestampMs;
  const blocks: string[] = [];

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const startSec = Math.max(0, (line.timestampMs - base) / 1000);
    const nextSec =
      i + 1 < lines.length ? Math.max(startSec + 1.0, (lines[i + 1].timestampMs - base) / 1000) : startSec + 3.2;
    const endSec = Math.min(startSec + 7.5, nextSec);

    const outLines = [line.originalText];
    if (includeHiragana && line.fullHiragana && line.fullHiragana !== line.originalText) {
      outLines.push(line.fullHiragana);
    }
    if (includeTranslation && line.translatedText) {
      outLines.push(line.translatedText);
    }
    blocks.push(`${i + 1}\n${formatSRTTime(startSec)} --> ${formatSRTTime(endSec)}\n${outLines.join('\n')}`);
  }
  return blocks.join('\n\n') + '\n';
}

function formatSRTTime(seconds: number): string {
  const totalMs = Math.round(seconds * 1000);
  const ms = totalMs % 1000;
  const totalSec = Math.floor(totalMs / 1000);
  const h = Math.floor(totalSec / 3600);
  const m = Math.floor((totalSec / 60) % 60);
  const s = totalSec % 60;
  return `${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}:${String(s).padStart(2, '0')},${String(ms).padStart(3, '0')}`;
}
