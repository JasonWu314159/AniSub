import type { RubySegment } from '../shared/types';

export interface FuriganaResult {
  segments: RubySegment[];
  fullHiragana: string;
  fullRomaji: string;
}

const isKanjiChar = (ch: string): boolean => {
  const cp = ch.codePointAt(0) ?? 0;
  return (cp >= 0x4e00 && cp <= 0x9fff) || (cp >= 0x3400 && cp <= 0x4dbf) || cp === 0x3005;
};

const isKatakanaChar = (ch: string): boolean => {
  const cp = ch.codePointAt(0) ?? 0;
  return cp >= 0x30a1 && cp <= 0x30f6;
};

const isHiraganaChar = (ch: string): boolean => {
  const cp = ch.codePointAt(0) ?? 0;
  return cp >= 0x3041 && cp <= 0x3096;
};

export function katakanaToHiragana(input: string): string {
  let out = '';
  for (const ch of input) {
    const cp = ch.codePointAt(0) ?? 0;
    if (cp >= 0x30a1 && cp <= 0x30f6) {
      out += String.fromCodePoint(cp - 0x60);
    } else {
      out += ch;
    }
  }
  return out;
}

/**
 * Strips matching leading/trailing okurigana so ruby furigana sits ONLY over Kanji:
 * e.g. surface "食べる", reading "たべる" -> [ { surface: "食", hiragana: "た" }, { surface: "べる", hiragana: null } ]
 */
export function splitOkurigana(surface: string, reading: string, annotateKatakana = false): RubySegment[] {
  const chars = Array.from(surface);
  const hiraReading = katakanaToHiragana(reading);
  const hasKanji = chars.some(isKanjiChar);
  const hasKatakana = chars.some(isKatakanaChar);

  if (!hasKanji) {
    if (annotateKatakana && hasKatakana && hiraReading && hiraReading !== surface) {
      return [{ surface, hiragana: hiraReading }];
    }
    return [{ surface, hiragana: null }];
  }

  const readChars = Array.from(hiraReading);
  let sStart = 0;
  let sEnd = chars.length;
  let rStart = 0;
  let rEnd = readChars.length;

  // Trim matching leading kana (e.g. お帰り -> お + 帰[かえ] + り)
  while (
    sStart < sEnd &&
    rStart < rEnd &&
    !isKanjiChar(chars[sStart]) &&
    katakanaToHiragana(chars[sStart]) === readChars[rStart]
  ) {
    sStart++;
    rStart++;
  }

  // Trim matching trailing okurigana (e.g. 食べる -> 食[た] + べる)
  while (
    sEnd > sStart &&
    rEnd > rStart &&
    !isKanjiChar(chars[sEnd - 1]) &&
    katakanaToHiragana(chars[sEnd - 1]) === readChars[rEnd - 1]
  ) {
    sEnd--;
    rEnd--;
  }

  const segments: RubySegment[] = [];
  if (sStart > 0) {
    segments.push({ surface: chars.slice(0, sStart).join(''), hiragana: null });
  }
  const coreSurface = chars.slice(sStart, sEnd).join('');
  const coreReading = readChars.slice(rStart, rEnd).join('');
  if (coreSurface) {
    segments.push({
      surface: coreSurface,
      hiragana: coreReading && coreReading !== coreSurface ? coreReading : null
    });
  }
  if (sEnd < chars.length) {
    segments.push({ surface: chars.slice(sEnd).join(''), hiragana: null });
  }
  return segments;
}

const HEPBURN_DIGRAPHS: Record<string, string> = {
  きゃ: 'kya', きゅ: 'kyu', きょ: 'kyo',
  しゃ: 'sha', しゅ: 'shu', しょ: 'sho',
  ちゃ: 'cha', ちゅ: 'chu', ちょ: 'cho',
  にゃ: 'nya', にゅ: 'nyu', にょ: 'nyo',
  ひゃ: 'hya', ひゅ: 'hyu', ひょ: 'hyo',
  みゃ: 'mya', みゅ: 'myu', みょ: 'myo',
  りゃ: 'rya', りゅ: 'ryu', りょ: 'ryo',
  ぎゃ: 'gya', ぎゅ: 'gyu', ぎょ: 'gyo',
  じゃ: 'ja',  じゅ: 'ju',  じょ: 'jo',
  びゃ: 'bya', びゅ: 'byu', びょ: 'byo',
  ぴゃ: 'pya', ぴゅ: 'pyu', ぴょ: 'pyo'
};

const HEPBURN_SINGLE: Record<string, string> = {
  あ: 'a', い: 'i', う: 'u', え: 'e', お: 'o',
  か: 'ka', き: 'ki', く: 'ku', け: 'ke', こ: 'ko',
  さ: 'sa', し: 'shi', す: 'su', せ: 'se', そ: 'so',
  た: 'ta', ち: 'chi', つ: 'tsu', て: 'te', と: 'to',
  な: 'na', に: 'ni', ぬ: 'nu', ね: 'ne', の: 'no',
  は: 'ha', ひ: 'hi', ふ: 'fu', へ: 'he', ほ: 'ho',
  ま: 'ma', み: 'mi', む: 'mu', め: 'me', も: 'mo',
  や: 'ya', ゆ: 'yu', よ: 'yo',
  ら: 'ra', り: 'ri', る: 'ru', れ: 're', ろ: 'ro',
  わ: 'wa', を: 'wo', ん: 'n',
  が: 'ga', ぎ: 'gi', ぐ: 'gu', げ: 'ge', ご: 'go',
  ざ: 'za', じ: 'ji', ず: 'zu', ぜ: 'ze', ぞ: 'zo',
  だ: 'da', ぢ: 'ji', づ: 'zu', で: 'de', ど: 'do',
  ば: 'ba', び: 'bi', ぶ: 'bu', べ: 'be', ぼ: 'bo',
  ぱ: 'pa', ぴ: 'pi', ぷ: 'pu', ぺ: 'pe', ポ: 'po', ぽ: 'po',
  ぁ: 'a', ぃ: 'i', ぅ: 'u', ぇ: 'e', ぉ: 'o',
  ゃ: 'ya', ゅ: 'yu', ょ: 'yo', ー: '-'
};

export function hiraganaToRomaji(hira: string): string {
  const chars = Array.from(katakanaToHiragana(hira));
  let out = '';
  for (let i = 0; i < chars.length; i++) {
    const ch = chars[i];
    if (ch === 'っ' && i + 1 < chars.length) {
      const nextPair = chars[i + 1] + (chars[i + 2] ?? '');
      const nextRom = HEPBURN_DIGRAPHS[nextPair] ?? HEPBURN_SINGLE[chars[i + 1]] ?? '';
      if (nextRom.length > 0 && /^[a-z]/.test(nextRom)) {
        out += nextRom[0] === 'c' ? 't' : nextRom[0];
        continue;
      }
    }
    if (i + 1 < chars.length) {
      const pair = ch + chars[i + 1];
      if (HEPBURN_DIGRAPHS[pair]) {
        out += HEPBURN_DIGRAPHS[pair];
        i++;
        continue;
      }
    }
    out += HEPBURN_SINGLE[ch] ?? ch;
  }
  return out;
}

/**
 * Parses Kuroshiro `<ruby>漢字<rp>(</rp><rt>かんじ</rt><rp>)</rp></ruby>` HTML output into exact RubySegments.
 */
export function parseKuroshiroFuriganaHTML(html: string, annotateKatakana = false): RubySegment[] {
  const segments: RubySegment[] = [];
  const rubyRegex = /<ruby>([^<]+)<rp>\(<\/rp><rt>([^<]+)<\/rt><rp>\)<\/rp><\/ruby>/g;
  let lastIndex = 0;
  let match: RegExpExecArray | null;

  while ((match = rubyRegex.exec(html)) !== null) {
    if (match.index > lastIndex) {
      const plain = html.slice(lastIndex, match.index);
      if (plain) {
        segments.push(...splitOkurigana(plain, katakanaToHiragana(plain), annotateKatakana));
      }
    }
    const surface = match[1];
    const reading = match[2];
    segments.push(...splitOkurigana(surface, reading, annotateKatakana));
    lastIndex = match.index + match[0].length;
  }

  if (lastIndex < html.length) {
    const tail = html.slice(lastIndex);
    if (tail) {
      segments.push(...splitOkurigana(tail, katakanaToHiragana(tail), annotateKatakana));
    }
  }

  return segments.filter((s) => s.surface.length > 0);
}

interface KuroshiroLike {
  init(analyzer: unknown): Promise<void>;
  convert(str: string, options: { to: string; mode: string }): Promise<string>;
}

/**
 * Offline Japanese Morphological Furigana Engine powered by Kuroshiro + Kuromoji.
 * Produces authentic Ruby readings above Kanji (okurigana cleanly separated), full Hiragana, and Romaji!
 */
export class JapaneseFuriganaService {
  private kuroshiro: KuroshiroLike | null = null;
  private initPromise: Promise<void> | null = null;
  private cache = new Map<string, FuriganaResult>();

  public async ensureReady(): Promise<void> {
    if (this.kuroshiro) return;
    if (!this.initPromise) {
      this.initPromise = this.initialize();
    }
    await this.initPromise;
  }

  private async initialize(): Promise<void> {
    try {
      // Dynamic require so tests can run even before npm install completes
      // eslint-disable-next-line @typescript-eslint/no-var-requires
      const KuroshiroMod = require('kuroshiro');
      // eslint-disable-next-line @typescript-eslint/no-var-requires
      const KuromojiAnalyzer = require('kuroshiro-analyzer-kuromoji');
      const KuroshiroCtor = KuroshiroMod.default ?? KuroshiroMod;
      const AnalyzerCtor = KuromojiAnalyzer.default ?? KuromojiAnalyzer;
      const instance: KuroshiroLike = new KuroshiroCtor();
      await instance.init(new AnalyzerCtor());
      this.kuroshiro = instance;
    } catch (err) {
      console.warn('[FuriganaService] Kuroshiro unavailable, using kana fallback:', err);
    }
  }

  public async analyze(text: string, annotateKatakana = false): Promise<FuriganaResult> {
    const trimmed = text.trim();
    if (!trimmed) {
      return { segments: [], fullHiragana: '', fullRomaji: '' };
    }

    const cacheKey = `${annotateKatakana ? '1' : '0'}|${trimmed}`;
    const cached = this.cache.get(cacheKey);
    if (cached) return cached;

    await this.ensureReady();

    let result: FuriganaResult;
    if (this.kuroshiro) {
      try {
        const [furiganaHTML, fullHiraRaw] = await Promise.all([
          this.kuroshiro.convert(trimmed, { to: 'hiragana', mode: 'furigana' }),
          this.kuroshiro.convert(trimmed, { to: 'hiragana', mode: 'normal' })
        ]);
        const fullHiragana = katakanaToHiragana(fullHiraRaw);
        const segments = parseKuroshiroFuriganaHTML(furiganaHTML, annotateKatakana);
        result = {
          segments: segments.length > 0 ? segments : [{ surface: trimmed, hiragana: null }],
          fullHiragana,
          fullRomaji: hiraganaToRomaji(fullHiragana)
        };
      } catch {
        result = this.fallbackAnalyze(trimmed, annotateKatakana);
      }
    } else {
      result = this.fallbackAnalyze(trimmed, annotateKatakana);
    }

    if (this.cache.size > 400) {
      this.cache.clear();
    }
    this.cache.set(cacheKey, result);
    return result;
  }

  private fallbackAnalyze(text: string, annotateKatakana: boolean): FuriganaResult {
    const fullHiragana = katakanaToHiragana(text);
    const segments = splitOkurigana(text, fullHiragana, annotateKatakana);
    return {
      segments: segments.length > 0 ? segments : [{ surface: text, hiragana: null }],
      fullHiragana,
      fullRomaji: hiraganaToRomaji(fullHiragana)
    };
  }
}

export function extractKanaOnly(text: string): boolean {
  for (const ch of text) {
    if (isHiraganaChar(ch) || isKatakanaChar(ch)) return true;
  }
  return false;
}
