import type { NormalizedRect } from '../shared/types.js';

interface QueuedVideoFrame {
  captureTime: number;
  frame: VideoFrame;
}

interface MediaStreamTrackProcessorCtor {
  new (init: { track: MediaStreamTrack }): { readable: ReadableStream<VideoFrame> };
}

/**
 * Hardware-accelerated WebCodecs `VideoFrame` delay pipeline + seamless borderless
 * live-video Gaussian blur patch rendered in the EXACT same animation frame (zero scene-cut lag,
 * zero Liquid Glass rims, zero double slots!) + look-ahead bottom-21% strip OCR emitter.
 */
export class VideoDelayCanvasEngine {
  private readonly canvas: HTMLCanvasElement;
  private readonly ctx: CanvasRenderingContext2D;

  private readonly blurOffscreen: HTMLCanvasElement;
  private readonly blurCtx: CanvasRenderingContext2D;
  private readonly ocrOffscreen: HTMLCanvasElement;
  private readonly ocrCtx: CanvasRenderingContext2D;
  private cachedMaskCanvas: HTMLCanvasElement | null = null;
  private cachedMaskKey = '';

  private stream: MediaStream | null = null;
  private reader: ReadableStreamDefaultReader<VideoFrame> | null = null;
  private rafId: number | null = null;
  private running = false;
  private paused = false;

  private queue: QueuedVideoFrame[] = [];
  private currentFrame: VideoFrame | null = null;

  private delaySeconds = 5.0;
  private sessionStartSec = 0;
  private pauseStartSec: number | null = null;
  private accumulatedPauseSec = 0;
  private isBuffering = true;

  private lastOCREmitSec = 0;
  private ocrEnabled = true;

  // Live blur state (top-left coordinates in CSS pixels relative to canvas)
  private blurRect: NormalizedRect = { x: 0, y: 0, width: 0, height: 0 };
  private blurActive = false;
  private scrimOpacity = 0.14;

  private readonly featherX = 44;
  private readonly featherY = 28;

  public capturedFrames = 0;
  public renderedFrames = 0;

  private onBufferProgress?: (progress: number, buffering: boolean) => void;
  private onOCRStrip?: (captureTime: number, pngBase64: string) => void;

  constructor(
    canvas: HTMLCanvasElement,
    callbacks: {
      onBufferProgress?: (progress: number, buffering: boolean) => void;
      onOCRStrip?: (captureTime: number, pngBase64: string) => void;
    }
  ) {
    this.canvas = canvas;
    this.ctx = canvas.getContext('2d', { alpha: false })!;
    this.blurOffscreen = document.createElement('canvas');
    this.blurCtx = this.blurOffscreen.getContext('2d')!;
    this.ocrOffscreen = document.createElement('canvas');
    this.ocrOffscreen.width = 768;
    this.ocrOffscreen.height = 128;
    this.ocrCtx = this.ocrOffscreen.getContext('2d')!;
    this.onBufferProgress = callbacks.onBufferProgress;
    this.onOCRStrip = callbacks.onOCRStrip;
  }

  public async start(mediaSourceId: string, delaySeconds: number, ocrEnabled: boolean): Promise<void> {
    await this.stop();

    this.delaySeconds = Math.max(1.0, delaySeconds);
    this.ocrEnabled = ocrEnabled;
    this.sessionStartSec = performance.now() / 1000;
    this.pauseStartSec = null;
    this.accumulatedPauseSec = 0;
    this.isBuffering = true;
    this.capturedFrames = 0;
    this.renderedFrames = 0;
    this.lastOCREmitSec = 0;
    this.running = true;
    this.paused = false;

    const constraints: MediaStreamConstraints = {
      audio: false,
      video: {
        // Electron desktop capture constraint for our specific background window HWND
        mandatory: {
          chromeMediaSource: 'desktop',
          chromeMediaSourceId: mediaSourceId,
          maxWidth: 1920,
          maxHeight: 1080,
          maxFrameRate: 30
        }
      } as unknown as MediaTrackConstraints
    };

    const stream = await navigator.mediaDevices.getUserMedia(constraints);
    this.stream = stream;
    const track = stream.getVideoTracks()[0];
    if (!track) throw new Error('無法取得背景視窗影像串流。');

    const Processor = (window as unknown as { MediaStreamTrackProcessor?: MediaStreamTrackProcessorCtor })
      .MediaStreamTrackProcessor;
    if (!Processor) {
      throw new Error('目前 Chromium 環境不支援 WebCodecs MediaStreamTrackProcessor。');
    }

    const processor = new Processor({ track });
    this.reader = processor.readable.getReader();
    void this.pumpFrames();
    this.startRenderLoop();
  }

  public async stop(): Promise<void> {
    this.running = false;
    if (this.rafId !== null) {
      cancelAnimationFrame(this.rafId);
      this.rafId = null;
    }
    if (this.reader) {
      try {
        await this.reader.cancel();
      } catch {
        // Ignore
      }
      this.reader = null;
    }
    if (this.stream) {
      this.stream.getTracks().forEach((t) => t.stop());
      this.stream = null;
    }
    this.flushQueue();
    if (this.currentFrame) {
      this.currentFrame.close();
      this.currentFrame = null;
    }
    this.ctx.fillStyle = '#000000';
    this.ctx.fillRect(0, 0, this.canvas.width, this.canvas.height);
  }

  public setDelaySeconds(sec: number): void {
    this.delaySeconds = Math.max(1.0, sec);
  }

  public setOCREnabled(enabled: boolean): void {
    this.ocrEnabled = enabled;
  }

  public setPaused(paused: boolean): void {
    if (this.paused === paused) return;
    const now = performance.now() / 1000;
    if (paused) {
      this.paused = true;
      this.pauseStartSec = now;
    } else {
      if (this.pauseStartSec !== null) {
        const delta = now - this.pauseStartSec;
        this.accumulatedPauseSec += delta;
        for (const item of this.queue) {
          item.captureTime += delta;
        }
        this.pauseStartSec = null;
      }
      this.paused = false;
    }
  }

  public resetForSeek(): void {
    this.flushQueue();
    this.sessionStartSec = performance.now() / 1000;
    this.accumulatedPauseSec = 0;
    this.isBuffering = true;
    this.onBufferProgress?.(0, true);
  }

  public updateBlurConfig(rect: NormalizedRect, active: boolean, scrimOpacity: number): void {
    this.blurRect = rect;
    this.blurActive = active;
    this.scrimOpacity = Math.max(0, Math.min(0.45, scrimOpacity));
    if (this.paused && this.currentFrame) {
      this.drawFrameWithBlur(this.currentFrame);
    }
  }

  public getVideoDisplayRect(): NormalizedRect {
    const cw = this.canvas.clientWidth || 1280;
    const ch = this.canvas.clientHeight || 720;
    const fw = this.currentFrame?.displayWidth || 1280;
    const fh = this.currentFrame?.displayHeight || 720;
    const scale = Math.min(cw / fw, ch / fh);
    const dw = fw * scale;
    const dh = fh * scale;
    return {
      x: (cw - dw) / 2,
      y: (ch - dh) / 2,
      width: dw,
      height: dh
    };
  }

  private flushQueue(): void {
    for (const item of this.queue) {
      item.frame.close();
    }
    this.queue = [];
  }

  private async pumpFrames(): Promise<void> {
    const reader = this.reader;
    if (!reader) return;
    try {
      while (this.running) {
        const { value: frame, done } = await reader.read();
        if (done || !frame) break;
        if (!this.running) {
          frame.close();
          break;
        }
        if (this.paused) {
          frame.close();
          continue;
        }

        const now = performance.now() / 1000;
        this.capturedFrames++;

        // Periodically crop bottom-21% centered subtitle strip (~6Hz) for look-ahead Windows WinRT OCR!
        if (this.ocrEnabled && this.onOCRStrip && now - this.lastOCREmitSec >= 0.16) {
          this.lastOCREmitSec = now;
          this.emitBottomStripForOCR(frame, now);
        }

        this.queue.push({ captureTime: now, frame });
        const maxFrames = Math.min(300, Math.max(90, Math.ceil((this.delaySeconds + 2.2) * 32)));
        while (this.queue.length > maxFrames) {
          this.queue.shift()?.frame.close();
        }
      }
    } catch {
      // Stream cancelled on stop
    }
  }

  private emitBottomStripForOCR(frame: VideoFrame, captureTime: number): void {
    try {
      const fw = frame.displayWidth;
      const fh = frame.displayHeight;
      if (fw < 160 || fh < 90) return;
      // Exact bottom 21% centered 88% crop (matches WindowsScreenSubtitleAnalyzer.stripNorm!)
      const sx = Math.round(fw * 0.06);
      const sy = Math.round(fh * 0.78);
      const sw = Math.round(fw * 0.88);
      const sh = Math.round(fh * 0.21);

      this.ocrCtx.clearRect(0, 0, this.ocrOffscreen.width, this.ocrOffscreen.height);
      this.ocrCtx.drawImage(frame, sx, sy, sw, sh, 0, 0, this.ocrOffscreen.width, this.ocrOffscreen.height);
      const dataURL = this.ocrOffscreen.toDataURL('image/png');
      const base64 = dataURL.slice('data:image/png;base64,'.length);
      this.onOCRStrip?.(captureTime, base64);
    } catch {
      // Ignore transient canvas errors
    }
  }

  private startRenderLoop(): void {
    const tick = () => {
      if (!this.running) return;
      this.rafId = requestAnimationFrame(tick);

      this.syncCanvasSize();
      if (this.paused) {
        if (this.currentFrame) this.drawFrameWithBlur(this.currentFrame);
        return;
      }

      const now = performance.now() / 1000;
      const elapsed = Math.max(0, now - this.sessionStartSec - this.accumulatedPauseSec);

      if (this.isBuffering) {
        const videoBuf =
          this.queue.length >= 2 ? Math.max(0, this.queue[this.queue.length - 1].captureTime - this.queue[0].captureTime) : 0;
        const progress = Math.min(1, Math.max(elapsed / this.delaySeconds, videoBuf / this.delaySeconds));
        if (elapsed >= this.delaySeconds && videoBuf >= this.delaySeconds * 0.7) {
          this.isBuffering = false;
          this.onBufferProgress?.(1, false);
        } else {
          this.onBufferProgress?.(progress, true);
          return;
        }
      }

      const displayTime = now - this.delaySeconds;
      let latestDue: VideoFrame | null = null;
      while (this.queue.length > 0 && this.queue[0].captureTime <= displayTime) {
        const popped = this.queue.shift()!;
        if (latestDue) latestDue.close();
        latestDue = popped.frame;
      }

      if (latestDue) {
        if (this.currentFrame) this.currentFrame.close();
        this.currentFrame = latestDue;
        this.renderedFrames++;
      }

      if (this.currentFrame) {
        this.drawFrameWithBlur(this.currentFrame);
      }
    };
    this.rafId = requestAnimationFrame(tick);
  }

  private syncCanvasSize(): void {
    const dpr = window.devicePixelRatio || 1;
    const w = Math.max(1, Math.round(this.canvas.clientWidth * dpr));
    const h = Math.max(1, Math.round(this.canvas.clientHeight * dpr));
    if (this.canvas.width !== w || this.canvas.height !== h) {
      this.canvas.width = w;
      this.canvas.height = h;
    }
  }

  private drawFrameWithBlur(frame: VideoFrame): void {
    const dpr = window.devicePixelRatio || 1;
    const viewW = this.canvas.clientWidth || 1280;
    const viewH = this.canvas.clientHeight || 720;
    const fw = frame.displayWidth || 1280;
    const fh = frame.displayHeight || 720;

    const scale = Math.min(viewW / fw, viewH / fh);
    const dispW = fw * scale;
    const dispH = fh * scale;
    const dispX = (viewW - dispW) / 2;
    const dispY = (viewH - dispH) / 2;

    this.ctx.save();
    this.ctx.scale(dpr, dpr);
    this.ctx.fillStyle = '#000000';
    this.ctx.fillRect(0, 0, viewW, viewH);
    this.ctx.drawImage(frame, dispX, dispY, dispW, dispH);

    // Seamless borderless video-color Gaussian blur patch directly on the live frame!
    if (this.blurActive && this.blurRect.width >= 40 && this.blurRect.height >= 20) {
      this.compositeFeatheredBlur(frame, dispX, dispY, dispW, dispH, scale);
    }
    this.ctx.restore();
  }

  private compositeFeatheredBlur(
    frame: VideoFrame,
    dispX: number,
    dispY: number,
    dispW: number,
    dispH: number,
    scale: number
  ): void {
    const core = this.blurRect;
    const expX = core.x - this.featherX;
    const expY = core.y - this.featherY;
    const expW = core.width + this.featherX * 2;
    const expH = core.height + this.featherY * 2;

    // Intersect expanded patch cleanly with the 16:9 video rect
    const cx1 = Math.max(dispX, expX);
    const cy1 = Math.max(dispY, expY);
    const cx2 = Math.min(dispX + dispW, expX + expW);
    const cy2 = Math.min(dispY + dispH, expY + expH);
    const cw = Math.round(cx2 - cx1);
    const ch = Math.round(cy2 - cy1);
    if (cw < 16 || ch < 16) return;

    if (this.blurOffscreen.width !== cw || this.blurOffscreen.height !== ch) {
      this.blurOffscreen.width = cw;
      this.blurOffscreen.height = ch;
    }

    const bctx = this.blurCtx;
    bctx.save();
    bctx.clearRect(0, 0, cw, ch);

    // Sample extra margin around patch in source video pixels so CSS Gaussian blur never bleeds dark edges
    const marginView = 36;
    const sx = Math.max(0, (cx1 - marginView - dispX) / scale);
    const sy = Math.max(0, (cy1 - marginView - dispY) / scale);
    const sx2 = Math.min(frame.displayWidth, (cx2 + marginView - dispX) / scale);
    const sy2 = Math.min(frame.displayHeight, (cy2 + marginView - dispY) / scale);
    const sw = Math.max(1, sx2 - sx);
    const sh = Math.max(1, sy2 - sy);

    const drawX = dispX + sx * scale - cx1;
    const drawY = dispY + sy * scale - cy1;
    const drawW = sw * scale;
    const drawH = sh * scale;

    bctx.filter = 'blur(22px)';
    bctx.drawImage(frame, sx, sy, sw, sh, drawX, drawY, drawW, drawH);
    bctx.filter = 'none';

    if (this.scrimOpacity > 0.005) {
      bctx.fillStyle = `rgba(0, 0, 0, ${this.scrimOpacity.toFixed(3)})`;
      bctx.fillRect(0, 0, cw, ch);
    }

    // Apply ONE single smooth cached C-infinity Gaussian feathered alpha mask (ZERO glass rims / double slots!)
    const mask = this.getGaussianMask(Math.round(core.width), Math.round(core.height));
    bctx.globalCompositeOperation = 'destination-in';
    bctx.drawImage(mask, expX - cx1, expY - cy1, expW, expH);
    bctx.restore();

    this.ctx.drawImage(this.blurOffscreen, cx1, cy1, cw, ch);
  }

  private getGaussianMask(coreW: number, coreH: number): HTMLCanvasElement {
    const w = Math.max(60, coreW);
    const h = Math.max(24, coreH);
    const key = `${w}x${h}`;
    if (this.cachedMaskCanvas && this.cachedMaskKey === key) {
      return this.cachedMaskCanvas;
    }

    const totalW = w + this.featherX * 2;
    const totalH = h + this.featherY * 2;
    const c = document.createElement('canvas');
    c.width = totalW;
    c.height = totalH;
    const mctx = c.getContext('2d')!;
    mctx.clearRect(0, 0, totalW, totalH);

    // Draw ONE solid white pill slightly expanded inside the feather margin and blur smoothly with Gaussian filter
    const padX = 8;
    const padY = 4;
    const rx = this.featherX - padX;
    const ry = this.featherY - padY;
    const rw = w + padX * 2;
    const rh = h + padY * 2;
    const radius = Math.min(rh * 0.45, 28);

    mctx.filter = 'blur(12px)';
    mctx.fillStyle = '#ffffff';
    mctx.beginPath();
    mctx.roundRect(rx, ry, rw, rh, radius);
    mctx.fill();
    mctx.filter = 'none';

    this.cachedMaskCanvas = c;
    this.cachedMaskKey = key;
    return c;
  }
}
