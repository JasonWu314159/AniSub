import assert from 'node:assert/strict';
import fs from 'node:fs';
import { registerHooks } from 'node:module';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

// Allow Node 24 native TS execution to resolve extensionless relative imports (matching tsconfig CommonJS)
registerHooks({
  resolve(specifier, context, nextResolve) {
    if ((specifier.startsWith('./') || specifier.startsWith('../')) && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + '.ts', context.parentURL);
      if (fs.existsSync(fileURLToPath(candidate))) {
        return { url: pathToFileURL(fileURLToPath(candidate)).href, shortCircuit: true };
      }
    }
    return nextResolve(specifier, context);
  }
});

// Node 24 executes TypeScript source modules directly via built-in type stripping!
const {
  hiraganaToRomaji,
  katakanaToHiragana,
  parseKuroshiroFuriganaHTML,
  splitOkurigana
} = await import('../src/main/furigana-service.ts');
const { TimedSubtitleQueue } = await import('../src/main/timed-subtitle-queue.ts');
const {
  cleanLLMOutput,
  phoneticOverlapRatio,
  quickOfflineNormalize,
  selectStableSingleLine
} = await import('../src/main/subtitle-refiner.ts');
const { cleanWhisperHallucinations, encodeWav16kMono, SpeechChunkSegmenter } = await import('../src/main/asr-engine.ts');
const { exportLinesToSRT, parseSRTOrVTT } = await import('../src/main/srt-utils.ts');

test('Furigana okurigana splitter matches macOS AniSub accuracy (5/5 cases)', () => {
  const fmt = (segs) => segs.map((s) => (s.hiragana ? `${s.surface}[${s.hiragana}]` : s.surface)).join('');

  assert.equal(fmt(splitOkurigana('食べる', 'たべる')), '食[た]べる');
  assert.equal(fmt(splitOkurigana('お帰りなさい', 'おかえりなさい')), 'お帰[かえ]りなさい');
  assert.equal(fmt(splitOkurigana('音楽', 'おんがく')), '音楽[おんがく]');
  assert.equal(fmt(splitOkurigana('ありがとう', 'ありがとう')), 'ありがとう');
  assert.equal(
    fmt(parseKuroshiroFuriganaHTML('<ruby>音楽<rp>(</rp><rt>おんがく</rt><rp>)</rp></ruby>を<ruby>聴<rp>(</rp><rt>き</rt><rp>)</rp></ruby>く')),
    '音楽[おんがく]を聴[き]く'
  );
  assert.equal(katakanaToHiragana('インターネット'), 'いんたーねっと');
  assert.equal(hiraganaToRomaji('きっさてん'), 'kissaten');
});

test('TimedSubtitleQueue eliminates rapid flip-flopping and keeps entries strictly non-overlapping', () => {
  const q = new TimedSubtitleQueue();
  const mk = (id, text, isFinal = false) => ({
    id,
    timestampMs: Date.now(),
    originalText: text,
    rubySegments: [],
    fullHiragana: '',
    fullRomaji: '',
    isFinal
  });

  // Exact scenario from user's Frieren recording: full sentence vs truncated tail
  const id1 = q.upsertStreaming('a', 100.0, 103.5, mk('a', '途中で挫折する魔法使いが大半だ'), 100.5);
  const id2 = q.upsertStreaming('b', 100.4, 104.0, mk('b', '魔法使いが大半だ'), 100.8);

  // Must merge into the existing fuller entry rather than spawning a competing duplicate!
  assert.equal(id2, id1);
  assert.equal(q.pendingCount, 1);
  assert.equal(q.activeLine(101.0)?.originalText, '途中で挫折する魔法使いが大半だ');

  // Adding a genuinely new sentence cleanly caps prior entry without overlap
  q.upsertStreaming('c', 102.5, 105.5, mk('c', '気長に取り組むことだね。', true), 102.6);
  assert.equal(q.pendingCount, 2);
  assert.equal(q.activeLine(102.0)?.originalText, '途中で挫折する魔法使いが大半だ');
  assert.equal(q.activeLine(103.0)?.originalText, '気長に取り組むことだね。');

  // Pause shifting moves all timestamps cleanly
  q.shiftTimestamps(5.0);
  assert.equal(q.activeLine(108.0)?.originalText, '気長に取り組むことだね。');
});

test('Audio-First phonetic guardrail accepts Kanji/katakana fixes and rejects reversed-CN overwrites', () => {
  assert.equal(quickOfflineNormalize('せめてンターネットの使い方がわかればな'), 'せめてインターネットの使い方がわかればな');

  // Homophone Kanji fix -> 100% phonetic overlap -> ACCEPTED
  assert.ok(phoneticOverlapRatio('ふりーれんがまどうしょをよんでいる', 'ふりーれんがまどうしょをよんでいる') >= 0.35);

  // Reversed Chinese overwrite -> 0% phonetic overlap -> REJECTED
  assert.ok(phoneticOverlapRatio('きみといっしょなら', 'どんなこんなんものりこえられる') < 0.35);

  // Clean LLM output strips markdown/quotes/parenthetical furigana
  assert.equal(cleanLLMOutput('まほう', '「魔法(まほう)を使う」', false), '魔法を使う');

  // Stable single-line splitter preserves <= 26 chars untouched and splits cleanly on punctuation
  assert.equal(selectStableSingleLine('何年もかけていかなければいけないから、途中で挫折する魔法使いが大半だ。', 26), '途中で挫折する魔法使いが大半だ。');
});

test('VAD SpeechChunkSegmenter, WAV encoder, hallucination filter, and SRT round-trip work cleanly', async () => {
  const seg = new SpeechChunkSegmenter();
  const loud = new Float32Array(3200).fill(0.2);
  const quiet = new Float32Array(3200).fill(0.0);

  // Feed 1.0s of speech + 0.6s of silence -> should emit 1 clean timestamped chunk
  let emitted = null;
  for (let i = 0; i < 5; i++) emitted = seg.append(loud, 10.0 + i * 0.2) ?? emitted;
  for (let i = 0; i < 3; i++) emitted = seg.append(quiet, 11.0 + i * 0.2) ?? emitted;
  assert.ok(emitted, 'Expected VAD to emit speech chunk');
  assert.ok(emitted.startTime <= 10.05 && emitted.endTime > emitted.startTime);

  const wav = encodeWav16kMono(emitted.samples);
  assert.equal(wav.subarray(0, 4).toString('ascii'), 'RIFF');
  assert.equal(wav.subarray(8, 12).toString('ascii'), 'WAVE');
  assert.equal(cleanWhisperHallucinations('[音楽] ご視聴ありがとうございました。'), '');

  // SRT parse & export
  const mockFurigana = {
    async analyze(text) {
      return { segments: [{ surface: text, hiragana: null }], fullHiragana: text, fullRomaji: '' };
    }
  };
  const cues = await parseSRTOrVTT('1\n00:00:01,000 --> 00:00:03,500\nおはよう！\n', mockFurigana, false);
  assert.equal(cues.length, 1);
  assert.equal(cues[0].startSec, 1.0);
  assert.equal(cues[0].line.originalText, 'おはよう！');

  const srtOut = exportLinesToSRT([cues[0].line], false, false);
  assert.ok(srtOut.includes('00:00:00,000 -->') && srtOut.includes('おはよう！'));
});
