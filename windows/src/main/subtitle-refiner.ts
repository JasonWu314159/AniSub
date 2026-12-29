import type { CloudProviderKind, SubtitleRefinementMode } from '../shared/types';
import { extractKanaOnly, type JapaneseFuriganaService } from './furigana-service';

export function quickOfflineNormalize(text: string): string {
  let s = text.replace(/\s+/g, ' ').trim();
  const fixes: Array<[string, string]> = [
    ['ンターネット', 'インターネット'],
    ['ンピュータ', 'コンピュータ'],
    ['ンスタ', 'インスタ'],
    ['ントロ', 'イントロ'],
    ['ンパクト', 'インパクト'],
    ['ンフォ', 'インフォ'],
    ['ンベントリ', 'インベントリ'],
    ['ンター', 'インター']
  ];
  for (const [broken, fixed] of fixes) {
    if (s.includes(broken) && !s.includes(fixed)) {
      s = s.split(broken).join(fixed);
    }
  }
  return s;
}

export function splitJapaneseClauses(text: string): string[] {
  const result: string[] = [];
  let buf = '';
  for (const ch of text) {
    buf += ch;
    if ('。！？!?、 '.includes(ch)) {
      const t = buf.trim();
      if (t) result.push(t);
      buf = '';
    }
  }
  const rem = buf.trim();
  if (rem) result.push(rem);
  return result;
}

/**
 * Audio-First stable single-line clause selector:
 * Keeps <= 26 chars untouched; splits ONLY on real Japanese punctuation boundaries so subtitles never jump!
 */
export function selectStableSingleLine(raw: string, maxChars = 26): string {
  const cleaned = quickOfflineNormalize(raw);
  if (cleaned.length <= maxChars && !/[。！？!?]/.test(cleaned)) {
    return cleaned;
  }
  const sentences: string[] = [];
  let buf = '';
  for (const ch of cleaned) {
    buf += ch;
    if ('。！？!?'.includes(ch)) {
      const s = buf.trim();
      if (s) sentences.push(s);
      buf = '';
    }
  }
  const rem = buf.trim();
  if (rem) sentences.push(rem);

  let display = sentences[sentences.length - 1] ?? cleaned;
  if (display.length <= 4 && sentences.length >= 2) {
    const prev = sentences[sentences.length - 2];
    if (prev.length + display.length <= maxChars + 2) {
      display = prev + ' ' + display;
    }
  }
  if (display.length > maxChars) {
    const clauses = display.split('、').filter(Boolean);
    if (clauses.length >= 2) {
      const last = clauses[clauses.length - 1];
      if (last.length >= 6 && last.length <= maxChars) {
        display = last;
      } else {
        const pair = clauses[clauses.length - 2] + '、' + last;
        display = pair.length <= maxChars + 4 ? pair : last;
      }
    }
    if (display.length > maxChars + 4) {
      display = display.slice(-maxChars);
    }
  }
  return display;
}

export function charBigrams(text: string): Set<string> {
  const clean = Array.from(text.replace(/[\s\p{P}]/gu, ''));
  if (clean.length === 0) return new Set();
  if (clean.length === 1) return new Set([clean[0]]);
  const out = new Set<string>();
  for (let i = 0; i < clean.length - 1; i++) {
    out.add(clean[i] + clean[i + 1]);
  }
  return out;
}

/**
 * Phonetic fidelity guardrail: verifies refined Hiragana still overlaps >= 35% with spoken ASR
 * so reversed Chinese subtitles NEVER overwrite what the voice actor actually pronounced!
 */
export function phoneticOverlapRatio(origHiragana: string, candHiragana: string): number {
  const a = charBigrams(origHiragana);
  const b = charBigrams(candHiragana);
  if (a.size === 0 || b.size === 0) return 1.0;
  let shared = 0;
  for (const bg of a) {
    if (b.has(bg)) shared++;
  }
  return shared / Math.max(1, Math.min(a.size, b.size));
}

export function cleanLLMOutput(original: string, candidate: string | null, allowEmptyOriginal: boolean): string | null {
  if (!candidate) return null;
  let raw =
    candidate
      .replace(/```/g, '')
      .split(/\r?\n/)
      .map((l) => l.trim())
      .find((l) => l.length > 0) ?? '';

  for (const prefix of ['修正後日文：', '對應日文：', '校對後日文：', '修正後：', '日文：', '輸出：']) {
    if (raw.startsWith(prefix)) raw = raw.slice(prefix.length);
  }
  raw = raw.replace(/^[「『"'\s]+|[」』"'\s]+$/g, '');
  raw = raw.replace(/[（(][ぁ-ゖァ-ヺー]+[）)]/g, '').trim();

  if (!raw) return null;
  if (raw.length > Math.max(32, original.length * 2 + 10)) return null;
  if (!allowEmptyOriginal && extractKanaOnly(original) && !extractKanaOnly(raw)) return null;
  return raw;
}

export class VisionGuidedSubtitleRefiner {
  private inFlight = new Set<string>();
  private activeControllers = new Set<AbortController>();
  private readonly furigana: JapaneseFuriganaService;

  constructor(furigana: JapaneseFuriganaService) {
    this.furigana = furigana;
  }

  public abortAll(): void {
    for (const c of this.activeControllers) {
      try {
        c.abort();
      } catch {
        // Ignore
      }
    }
    this.activeControllers.clear();
  }

  public async refine(params: {
    entryID: string;
    asrJapanese: string;
    screenChinese: string;
    previousChinese?: string;
    nextChinese?: string;
    mode: SubtitleRefinementMode;
    cloudProvider: CloudProviderKind;
    apiKey: string;
    model: string;
    baseURL: string;
  }): Promise<string | null> {
    if (this.inFlight.has(params.entryID)) return null;
    this.inFlight.add(params.entryID);
    try {
      const cleanedASR = quickOfflineNormalize(params.asrJapanese);
      const zh = params.screenChinese.trim();
      if (!cleanedASR) return null;
      if (params.mode === 'timingOnly' || !zh) {
        return cleanedASR !== params.asrJapanese ? cleanedASR : null;
      }

      const key = params.apiKey.trim();
      const base = params.baseURL.trim();
      if (!key && !base) {
        return cleanedASR !== params.asrJapanese ? cleanedASR : null;
      }

      const ctxLines: string[] = [];
      if (params.previousChinese && params.previousChinese !== zh) {
        ctxLines.push(`前句中字：${params.previousChinese}`);
      }
      ctxLines.push(`當句中字：${zh}`);
      if (params.nextChinese && params.nextChinese !== zh) {
        ctxLines.push(`後句中字（已超前緩衝預讀）：${params.nextChinese}`);
      }

      const systemPrompt = [
        '你是日文動漫字幕校對專家。我會給你「日文語音聽寫」，以及已透過超前緩衝預讀好的「前句＋當句＋後句」三句畫面官方繁中字幕脈絡。',
        '⚠️ 最重要原則：中文與日文經常倒裝（日文前半句對應中文後句、後半句對應中文前句），因此【必須以「日文語音聽寫」的實際發音、語序與口語為最高權重】，絕對不可把聲優實際說的日文調換語序或改寫成中文直譯！',
        '1. 結合三句中字脈絡理解整段意思，嚴格保留日文聽寫的原本發音與語序，只修正同音漢字誤判（例：魔道書→魔導書）、漏字（例：ンターネット→インターネット）與專有名詞。',
        '2. 若日文聽寫已經自然正確，直接原樣輸出。',
        '3. 嚴格只輸出單行純日文，不要加引號、解說、平假名括號或換行。'
      ].join('\n');

      const userPrompt = `日文語音聽寫（最高權重）：${cleanedASR}\n超前預讀的畫面中字脈絡：\n${ctxLines.join('\n')}`;

      const raw = await this.callLLM({
        systemPrompt,
        userPrompt,
        provider: params.cloudProvider,
        apiKey: key,
        model: params.model,
        baseURL: base
      });

      const candidate = cleanLLMOutput(cleanedASR, raw, false);
      if (!candidate) {
        return cleanedASR !== params.asrJapanese ? cleanedASR : null;
      }

      // Enforce Audio-First Phonetic Fidelity Guardrail (>= 35% Hiragana bigram overlap)
      if (cleanedASR.length >= 4) {
        const [origF, candF] = await Promise.all([
          this.furigana.analyze(cleanedASR),
          this.furigana.analyze(candidate)
        ]);
        const overlap = phoneticOverlapRatio(origF.fullHiragana, candF.fullHiragana);
        if (overlap < 0.35) {
          return cleanedASR !== params.asrJapanese ? cleanedASR : null;
        }
      }

      return candidate !== params.asrJapanese ? candidate : null;
    } finally {
      this.inFlight.delete(params.entryID);
    }
  }

  public async generateJapaneseFromScreenChinese(params: {
    cueID: string;
    screenChinese: string;
    mode: SubtitleRefinementMode;
    cloudProvider: CloudProviderKind;
    apiKey: string;
    model: string;
    baseURL: string;
  }): Promise<string | null> {
    const zh = params.screenChinese.trim();
    if (!zh || params.mode === 'timingOnly') return null;
    const key = params.apiKey.trim();
    const base = params.baseURL.trim();
    if (!key && !base) return null;
    if (this.inFlight.has(params.cueID)) return null;

    this.inFlight.add(params.cueID);
    try {
      const systemPrompt =
        '你是日文動漫字幕專家。以下是一句動畫畫面上的官方繁體中文字幕（語音辨識因為背景音太大漏聽了）。請還原成最自然簡潔、符合日本動畫角色口語的單行日文台詞。只輸出單行純日文，不要加引號、解釋、平假名括號或換行。';
      const raw = await this.callLLM({
        systemPrompt,
        userPrompt: `畫面中文字幕：${zh}`,
        provider: params.cloudProvider,
        apiKey: key,
        model: params.model,
        baseURL: base
      });
      return cleanLLMOutput(zh, raw, true);
    } finally {
      this.inFlight.delete(params.cueID);
    }
  }

  public async translateJaToZhHant(params: {
    japanese: string;
    cloudProvider: CloudProviderKind;
    apiKey: string;
    model: string;
    baseURL: string;
  }): Promise<string | null> {
    const key = params.apiKey.trim();
    const base = params.baseURL.trim();
    if (!key && !base) return null;

    const raw = await this.callLLM({
      systemPrompt: '你是專業動漫日文雙語字幕翻譯員。請將輸入的日文翻成自然流暢的台灣繁體中文，只輸出翻譯本身，不加引號或解釋。',
      userPrompt: params.japanese,
      provider: params.cloudProvider,
      apiKey: key,
      model: params.model,
      baseURL: base
    });
    return raw ? raw.trim().replace(/^["「『]|["」』]$/g, '') : null;
  }

  private async callLLM(opts: {
    systemPrompt: string;
    userPrompt: string;
    provider: CloudProviderKind;
    apiKey: string;
    model: string;
    baseURL: string;
  }): Promise<string | null> {
    const controller = new AbortController();
    this.activeControllers.add(controller);
    const timer = setTimeout(() => controller.abort(), 2400);
    try {
      if (opts.provider === 'gemini' && (!opts.baseURL || opts.baseURL.includes('googleapis.com')) && opts.apiKey) {
        const modelName = opts.model || 'gemini-2.5-flash';
        const root = (opts.baseURL || 'https://generativelanguage.googleapis.com').replace(/\/+$/, '');
        const url = `${root}/v1beta/models/${modelName}:generateContent`;
        const genConfig: Record<string, unknown> = {
          temperature: 0.1,
          maxOutputTokens: 96
        };
        if (modelName.includes('2.5')) {
          genConfig.thinkingConfig = { thinkingBudget: 0 };
        }
        const resp = await fetch(url, {
          method: 'POST',
          signal: controller.signal,
          headers: {
            'Content-Type': 'application/json',
            'x-goog-api-key': opts.apiKey
          },
          body: JSON.stringify({
            systemInstruction: { parts: [{ text: opts.systemPrompt }] },
            contents: [{ role: 'user', parts: [{ text: opts.userPrompt }] }],
            generationConfig: genConfig
          })
        });
        if (!resp.ok) return null;
        const json = (await resp.json()) as {
          candidates?: Array<{ content?: { parts?: Array<{ text?: string }> } }>;
        };
        return json.candidates?.[0]?.content?.parts?.map((p) => p.text ?? '').join('') ?? null;
      } else {
        const root = (opts.baseURL || 'https://api.openai.com/v1').replace(/\/+$/, '');
        const endpoint = root.endsWith('/chat/completions') ? root : `${root}/chat/completions`;
        const chatModel =
          !opts.model || opts.model.includes('transcribe') || opts.model.includes('whisper')
            ? 'gpt-4o-mini'
            : opts.model;
        const headers: Record<string, string> = { 'Content-Type': 'application/json' };
        if (opts.apiKey) headers.Authorization = `Bearer ${opts.apiKey}`;
        const resp = await fetch(endpoint, {
          method: 'POST',
          signal: controller.signal,
          headers,
          body: JSON.stringify({
            model: chatModel,
            temperature: 0.1,
            max_tokens: 96,
            messages: [
              { role: 'system', content: opts.systemPrompt },
              { role: 'user', content: opts.userPrompt }
            ]
          })
        });
        if (!resp.ok) return null;
        const json = (await resp.json()) as {
          choices?: Array<{ message?: { content?: string } }>;
        };
        return json.choices?.[0]?.message?.content ?? null;
      }
    } catch {
      return null;
    } finally {
      clearTimeout(timer);
      this.activeControllers.delete(controller);
    }
  }
}
