import { ChildProcess, execFile } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { AniSubSettings } from '../shared/types';

export interface TimedSpeechChunk {
  samples: Float32Array;
  startTime: number;
  endTime: number;
}

export interface ASRResultEvent {
  text: string;
  translatedText?: string;
  speechStartTime: number;
  speechEndTime: number;
  isFinal: boolean;
}

/**
 * Timestamp-preserving 16kHz VAD Speech Segmenter (exact port of macOS SpeechChunkSegmenter)
 * so Local Whisper and Cloud AI results map back to the exact millisecond the character spoke!
 */
export class SpeechChunkSegmenter {
  private readonly sampleRate = 16000;
  private readonly speechThreshold = 0.012;
  private readonly minUtteranceSec = 0.85;
  private readonly maxUtteranceSec = 3.6;
  private readonly silenceTriggerSec = 0.45;
  private readonly preRollCount = 3200; // 0.2s

  private preRoll: number[] = [];
  private active: number[] = [];
  private isCollecting = false;
  private trailingSilence = 0;
  private utteranceStart = 0;

  public reset(): void {
    this.preRoll = [];
    this.active = [];
    this.isCollecting = false;
    this.trailingSilence = 0;
    this.utteranceStart = 0;
  }

  public append(samples: Float32Array, captureTime: number): TimedSpeechChunk | null {
    if (samples.length === 0) return null;
    let sumSq = 0;
    for (let i = 0; i < samples.length; i++) sumSq += samples[i] * samples[i];
    const rms = Math.sqrt(sumSq / samples.length);
    const isSpeech = rms >= this.speechThreshold;

    if (!this.isCollecting) {
      if (isSpeech) {
        this.isCollecting = true;
        this.trailingSilence = 0;
        const preRollSec = this.preRoll.length / this.sampleRate;
        this.utteranceStart = captureTime - preRollSec;
        this.active = this.preRoll.concat(Array.from(samples));
        this.preRoll = [];
      } else {
        for (let i = 0; i < samples.length; i++) this.preRoll.push(samples[i]);
        if (this.preRoll.length > this.preRollCount) {
          this.preRoll.splice(0, this.preRoll.length - this.preRollCount);
        }
      }
      return null;
    }

    for (let i = 0; i < samples.length; i++) this.active.push(samples[i]);
    if (isSpeech) {
      this.trailingSilence = 0;
    } else {
      this.trailingSilence += samples.length;
    }

    const activeSec = this.active.length / this.sampleRate;
    const silenceSec = this.trailingSilence / this.sampleRate;
    const flushSilence = silenceSec >= this.silenceTriggerSec && activeSec >= this.minUtteranceSec;
    const flushMax = activeSec >= this.maxUtteranceSec;

    if (flushSilence || flushMax) {
      const emitted = Float32Array.from(this.active);
      const startT = this.utteranceStart;
      const endT = captureTime - (flushSilence ? silenceSec * 0.5 : 0);

      if (flushMax && !flushSilence) {
        const overlap = Math.min(4800, this.active.length); // 0.3s overlap
        this.active = this.active.slice(this.active.length - overlap);
        this.utteranceStart = captureTime - overlap / this.sampleRate;
        this.trailingSilence = 0;
      } else {
        this.active = [];
        this.isCollecting = false;
        this.trailingSilence = 0;
      }

      return {
        samples: emitted,
        startTime: startT,
        endTime: Math.max(startT + 0.5, endT)
      };
    }

    return null;
  }
}

export function encodeWav16kMono(samples: Float32Array, sampleRate = 16000): Buffer {
  const dataSize = samples.length * 2;
  const buf = Buffer.alloc(44 + dataSize);
  buf.write('RIFF', 0);
  buf.writeUInt32LE(36 + dataSize, 4);
  buf.write('WAVE', 8);
  buf.write('fmt ', 12);
  buf.writeUInt32LE(16, 16);
  buf.writeUInt16LE(1, 20); // PCM
  buf.writeUInt16LE(1, 22); // mono
  buf.writeUInt32LE(sampleRate, 24);
  buf.writeUInt32LE(sampleRate * 2, 28);
  buf.writeUInt16LE(2, 32);
  buf.writeUInt16LE(16, 34);
  buf.write('data', 36);
  buf.writeUInt32LE(dataSize, 40);

  for (let i = 0; i < samples.length; i++) {
    const clamped = Math.max(-1, Math.min(1, samples[i]));
    buf.writeInt16LE(Math.round(clamped * 32767), 44 + i * 2);
  }
  return buf;
}

/**
 * Auto-detects `whisper-cli.exe` / `main.exe` and `ggml-*.bin` models on Windows.
 */
export function detectWindowsWhisper(): { cliPath: string; modelPath: string } {
  const localAppData = process.env.LOCALAPPDATA ?? path.join(os.homedir(), 'AppData', 'Local');
  const candidateDirs = [
    path.join(localAppData, 'AniSub', 'whisper'),
    'C:\\whisper',
    'C:\\Program Files\\whisper.cpp',
    path.join(os.homedir(), 'whisper.cpp'),
    process.cwd()
  ];

  let cliPath = '';
  let modelPath = '';

  const exeNames = process.platform === 'win32'
    ? ['whisper-cli.exe', 'main.exe', 'whisper.exe']
    : ['whisper-cli', 'whisper-cpp'];

  for (const dir of candidateDirs) {
    if (!fs.existsSync(dir)) continue;
    for (const exe of exeNames) {
      const p = path.join(dir, exe);
      if (!cliPath && fs.existsSync(p)) cliPath = p;
    }
    const modelSubdirs = [dir, path.join(dir, 'models')];
    for (const mdir of modelSubdirs) {
      if (!fs.existsSync(mdir)) continue;
      try {
        const files = fs.readdirSync(mdir).filter((f) => f.endsWith('.bin') && f.startsWith('ggml-'));
        // Prefer large-v3-turbo > medium > small > base
        const preferred =
          files.find((f) => f.includes('large-v3-turbo')) ||
          files.find((f) => f.includes('medium')) ||
          files.find((f) => f.includes('small')) ||
          files[0];
        if (!modelPath && preferred) modelPath = path.join(mdir, preferred);
      } catch {
        // Ignore
      }
    }
  }
  return { cliPath, modelPath };
}

/**
 * Windows Look-Ahead Japanese ASR Engine supporting:
 * 1. Local Whisper (`whisper-cli.exe` / `whisper.cpp` HTTP server / `faster-whisper-server`) — 100% free & offline!
 * 2. Cloud AI API (Google Gemini 2.5 Flash single-shot audio / OpenAI Whisper / gpt-4o-mini-transcribe / Groq)!
 */
export class WindowsASREngine {
  private readonly segmenter = new SpeechChunkSegmenter();
  private running = false;
  private queue: TimedSpeechChunk[] = [];
  private processing = false;
  private activeChildProcess: ChildProcess | null = null;
  private activeFetchController: AbortController | null = null;
  private settingsGetter: () => AniSubSettings;
  private onResult: (ev: ASRResultEvent) => void;
  private onError: (msg: string) => void;

  constructor(
    settingsGetter: () => AniSubSettings,
    onResult: (ev: ASRResultEvent) => void,
    onError: (msg: string) => void
  ) {
    this.settingsGetter = settingsGetter;
    this.onResult = onResult;
    this.onError = onError;
  }

  public start(): void {
    this.segmenter.reset();
    this.queue = [];
    this.running = true;
  }

  public stop(): void {
    this.running = false;
    this.abortActiveWork();
    this.segmenter.reset();
    this.queue = [];
  }

  public resetForSeek(): void {
    this.abortActiveWork();
    this.segmenter.reset();
    this.queue = [];
  }

  private abortActiveWork(): void {
    if (this.activeFetchController) {
      try {
        this.activeFetchController.abort();
      } catch {
        // Ignore
      }
      this.activeFetchController = null;
    }
    if (this.activeChildProcess) {
      try {
        this.activeChildProcess.kill();
      } catch {
        // Ignore
      }
      this.activeChildProcess = null;
    }
  }

  public appendPCM(samples: Float32Array, captureTime: number): void {
    if (!this.running) return;
    const chunk = this.segmenter.append(samples, captureTime);
    if (!chunk) return;
    this.queue.push(chunk);
    if (this.queue.length > 6) {
      this.queue.shift();
    }
    void this.drainQueue();
  }

  private async drainQueue(): Promise<void> {
    if (this.processing || !this.running) return;
    this.processing = true;
    try {
      while (this.running && this.queue.length > 0) {
        const chunk = this.queue.shift()!;
        const cfg = this.settingsGetter();
        try {
          const res = await this.transcribeChunk(chunk, cfg);
          if (res && res.text.trim() && this.running) {
            this.onResult({
              text: res.text.trim(),
              translatedText: res.translatedText,
              speechStartTime: chunk.startTime,
              speechEndTime: chunk.endTime,
              isFinal: true
            });
          }
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err);
          this.onError(msg);
        }
      }
    } finally {
      this.processing = false;
    }
  }

  private async transcribeChunk(
    chunk: TimedSpeechChunk,
    cfg: AniSubSettings
  ): Promise<{ text: string; translatedText?: string } | null> {
    const wav = encodeWav16kMono(chunk.samples);
    if (cfg.asrEngine === 'localWhisper') {
      if (cfg.localWhisperMode === 'httpServer') {
        return this.transcribeWhisperHTTP(wav, cfg.whisperServerURL);
      }
      return this.transcribeWhisperCLI(wav, cfg.whisperCLIPath, cfg.whisperModelPath);
    } else {
      return this.transcribeCloudAPI(wav, cfg);
    }
  }

  private async transcribeWhisperCLI(
    wav: Buffer,
    cliPath: string,
    modelPath: string
  ): Promise<{ text: string } | null> {
    let exe = cliPath.trim();
    let model = modelPath.trim();
    if (!exe || !model) {
      const detected = detectWindowsWhisper();
      if (!exe) exe = detected.cliPath;
      if (!model) model = detected.modelPath;
    }
    if (!exe || !fs.existsSync(exe)) {
      throw new Error('找不到本機 whisper-cli.exe：請在「設定 → 超前同步與引擎」點「一鍵安裝本機 Whisper」或改選雲端 Gemini / OpenAI API。');
    }
    if (!model || !fs.existsSync(model)) {
      throw new Error('找不到 Whisper 模型檔（ggml-*.bin）：請先下載模型或在設定頁指定路徑。');
    }

    const tmpWav = path.join(os.tmpdir(), `anisub_${Date.now()}_${Math.random().toString(36).slice(2)}.wav`);
    fs.writeFileSync(tmpWav, wav);
    try {
      const stdout = await new Promise<string>((resolve, reject) => {
        const child = execFile(
          exe,
          ['-m', model, '-f', tmpWav, '-l', 'ja', '-nt', '-np', '--no-fallback'],
          { timeout: 12000, windowsHide: true },
          (err, out) => {
            if (this.activeChildProcess === child) {
              this.activeChildProcess = null;
            }
            if (err) reject(err);
            else resolve(out);
          }
        );
        this.activeChildProcess = child;
      });
      const text = cleanWhisperHallucinations(stdout);
      return text ? { text } : null;
    } finally {
      try {
        fs.unlinkSync(tmpWav);
      } catch {
        // Ignore
      }
    }
  }

  private async transcribeWhisperHTTP(wav: Buffer, serverURL: string): Promise<{ text: string } | null> {
    const url = serverURL.trim() || 'http://127.0.0.1:8080/v1/audio/transcriptions';
    const form = new FormData();
    form.append('file', new Blob([new Uint8Array(wav)], { type: 'audio/wav' }), 'chunk.wav');
    form.append('language', 'ja');
    form.append('response_format', 'json');

    const controller = new AbortController();
    this.activeFetchController = controller;
    const timeout = setTimeout(() => controller.abort(), 15_000);
    try {
      const resp = await fetch(url, { method: 'POST', body: form, signal: controller.signal });
      if (!resp.ok) {
        throw new Error(`本機 Whisper HTTP Server 錯誤 (${resp.status})`);
      }
      const json = (await resp.json()) as { text?: string };
      const text = cleanWhisperHallucinations(json.text ?? '');
      return text ? { text } : null;
    } finally {
      clearTimeout(timeout);
      if (this.activeFetchController === controller) {
        this.activeFetchController = null;
      }
    }
  }

  private async transcribeCloudAPI(
    wav: Buffer,
    cfg: AniSubSettings
  ): Promise<{ text: string; translatedText?: string } | null> {
    if (cfg.cloudProvider === 'gemini') {
      const key = cfg.geminiAPIKey.trim();
      if (!key) throw new Error('請先於「設定 → 超前同步與引擎」填寫 Gemini API Key。');
      const model = cfg.geminiModel.trim() || 'gemini-2.5-flash';
      const root = (cfg.cloudBaseURL.trim() || 'https://generativelanguage.googleapis.com').replace(/\/+$/, '');
      const url = `${root}/v1beta/models/${model}:generateContent`;

      const prompt = cfg.bilingualEnabled
        ? '請精準聽寫這段日本動畫語音的原始日文台詞，並提供自然台灣繁體中文翻譯。若只有純音樂或無聲請回傳空字串。嚴格輸出 JSON：{"ja":"...","zh":"..."}'
        : '請精準聽寫這段日本動畫語音的原始日文台詞，只輸出純日文（不加引號或解釋）。若只有純音樂或無聲請回傳空字串。';

      const genConfig: Record<string, unknown> = { temperature: 0.1 };
      if (model.includes('2.5')) genConfig.thinkingConfig = { thinkingBudget: 0 };

      const controller = new AbortController();
      this.activeFetchController = controller;
      const timeout = setTimeout(() => controller.abort(), 15_000);
      try {
        const resp = await fetch(url, {
          method: 'POST',
          signal: controller.signal,
          headers: {
            'Content-Type': 'application/json',
            'x-goog-api-key': key
          },
          body: JSON.stringify({
            contents: [
              {
                parts: [
                  { text: prompt },
                  { inlineData: { mimeType: 'audio/wav', data: wav.toString('base64') } }
                ]
              }
            ],
            generationConfig: genConfig
          })
        });
        if (!resp.ok) throw new Error(`Gemini 語音辨識錯誤 (${resp.status})`);
        const json = (await resp.json()) as {
          candidates?: Array<{ content?: { parts?: Array<{ text?: string }> } }>;
        };
        const raw = json.candidates?.[0]?.content?.parts?.map((p) => p.text ?? '').join('').trim() ?? '';
        if (!raw) return null;

        if (cfg.bilingualEnabled) {
          const cleaned = raw.replace(/^```json\s*|\s*```$/g, '').trim();
          try {
            const parsed = JSON.parse(cleaned) as { ja?: string; zh?: string };
            const ja = cleanWhisperHallucinations(parsed.ja ?? '');
            return ja ? { text: ja, translatedText: parsed.zh?.trim() || undefined } : null;
          } catch {
            const ja = cleanWhisperHallucinations(raw);
            return ja ? { text: ja } : null;
          }
        }
        const ja = cleanWhisperHallucinations(raw);
        return ja ? { text: ja } : null;
      } finally {
        clearTimeout(timeout);
        if (this.activeFetchController === controller) {
          this.activeFetchController = null;
        }
      }
    } else {
      const key = cfg.openAIAPIKey.trim();
      const root = (cfg.cloudBaseURL.trim() || 'https://api.openai.com/v1').replace(/\/+$/, '');
      if (!key && root.includes('openai.com')) {
        throw new Error('請先於「設定 → 超前同步與引擎」填寫 OpenAI API Key。');
      }
      const url = root.endsWith('/audio/transcriptions') ? root : `${root}/audio/transcriptions`;
      const form = new FormData();
      form.append('file', new Blob([new Uint8Array(wav)], { type: 'audio/wav' }), 'chunk.wav');
      form.append('model', cfg.openAIModel.trim() || 'gpt-4o-mini-transcribe');
      form.append('language', 'ja');
      form.append('response_format', 'json');

      const headers: Record<string, string> = {};
      if (key) headers.Authorization = `Bearer ${key}`;
      const controller = new AbortController();
      this.activeFetchController = controller;
      const timeout = setTimeout(() => controller.abort(), 15_000);
      try {
        const resp = await fetch(url, { method: 'POST', headers, body: form, signal: controller.signal });
        if (!resp.ok) throw new Error(`OpenAI 語音辨識錯誤 (${resp.status})`);
        const json = (await resp.json()) as { text?: string };
        const ja = cleanWhisperHallucinations(json.text ?? '');
        return ja ? { text: ja } : null;
      } finally {
        clearTimeout(timeout);
        if (this.activeFetchController === controller) {
          this.activeFetchController = null;
        }
      }
    }
  }
}

export function cleanWhisperHallucinations(raw: string): string {
  const s = raw
    .replace(/\[[^\]]*\]/g, '')
    .replace(/\([^)]*\)/g, '')
    .replace(/\s+/g, ' ')
    .trim();
  const junk = new Set([
    'ご視聴ありがとうございました',
    'ご視聴ありがとうございました。',
    'チャンネル登録お願いします',
    'お疲れ様でした',
    '字幕作成',
    'MBC',
    'Thank you.',
    'Thank you for watching.'
  ]);
  if (!s || junk.has(s)) return '';
  return s;
}
