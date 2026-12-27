import { ipcRenderer } from 'electron';

/**
 * Injected cleanly into the real https://ani.gamer.com.tw page (main frame only).
 * Responsibilities (100% standard DOM + WebAudio APIs, ZERO token scraping or DRM bypass):
 * 1. Intercept webpage HTML5 fullscreen (`[ ]` button) so it fills the current window smoothly.
 * 2. Report `<video>` telemetry (time, duration, playing state) & HTML metadata (title, episodes, danmaku).
 * 3. In Theater Mode: hook `<video>` via WebAudio `MediaElementAudioSourceNode`:
 *    - Branch 1 -> `DelayNode(D seconds)` -> `GainNode(volume)` -> speakers (ZERO echo, sample-accurate sync!)
 *    - Branch 2 -> immediate 16kHz Mono Float32 PCM chunks sent via IPC for look-ahead Japanese ASR!
 */
(() => {
  if (!window.top || window !== window.top) return;

  // 1. In-Window Fullscreen Polyfill & Clean Theater CSS
  const injectStyles = () => {
    if (document.getElementById('anisub-win-style')) return;
    const style = document.createElement('style');
    style.id = 'anisub-win-style';
    style.textContent = `
      .anisub-inwindow-fs {
        position: fixed !important;
        inset: 0 !important;
        width: 100vw !important;
        height: 100vh !important;
        max-width: none !important;
        max-height: none !important;
        margin: 0 !important;
        padding: 0 !important;
        z-index: 2147483640 !important;
        background: #000 !important;
      }
      .anisub-inwindow-fs video {
        width: 100% !important;
        height: 100% !important;
        object-fit: contain !important;
      }
      .anisub-theater-clean .vjs-control-bar,
      .anisub-theater-clean .vjs-big-play-button,
      .anisub-theater-clean .vjs-loading-spinner {
        opacity: 0 !important;
        pointer-events: none !important;
      }
      html.anisub-fs-lock, body.anisub-fs-lock {
        overflow: hidden !important;
      }
    `;
    (document.head || document.documentElement).appendChild(style);
  };

  let fsElement: Element | null = null;

  const fireFSChange = (target: Element | null) => {
    const ev1 = new Event('fullscreenchange', { bubbles: true });
    const ev2 = new Event('webkitfullscreenchange', { bubbles: true });
    (target || document).dispatchEvent(ev1);
    (target || document).dispatchEvent(ev2);
    document.dispatchEvent(new Event('fullscreenchange'));
    window.dispatchEvent(new Event('resize'));
  };

  const enterFS = (el: Element | null): Promise<void> => {
    if (!el) return Promise.resolve();
    injectStyles();
    if (fsElement && fsElement !== el) {
      fsElement.classList.remove('anisub-inwindow-fs');
    }
    const target = el.closest?.('.video-js, #ani_video') || el;
    fsElement = target;
    fsElement.classList.add('anisub-inwindow-fs');
    document.documentElement.classList.add('anisub-fs-lock');
    document.body?.classList.add('anisub-fs-lock');
    ipcRenderer.send('anisub:web-fs-changed', true);
    fireFSChange(fsElement);
    return Promise.resolve();
  };

  const exitFS = (): Promise<void> => {
    if (!fsElement) return Promise.resolve();
    const prev = fsElement;
    fsElement.classList.remove('anisub-inwindow-fs');
    fsElement = null;
    document.documentElement.classList.remove('anisub-fs-lock');
    document.body?.classList.remove('anisub-fs-lock');
    ipcRenderer.send('anisub:web-fs-changed', false);
    fireFSChange(prev);
    return Promise.resolve();
  };

  const defineProp = (obj: object, prop: string, getter: () => unknown) => {
    try {
      Object.defineProperty(obj, prop, { configurable: true, get: getter });
    } catch {
      // Ignore non-configurable
    }
  };

  defineProp(Document.prototype, 'fullscreenEnabled', () => true);
  defineProp(Document.prototype, 'webkitFullscreenEnabled', () => true);
  defineProp(Document.prototype, 'fullscreenElement', () => fsElement);
  defineProp(Document.prototype, 'webkitFullscreenElement', () => fsElement);
  (Element.prototype as unknown as Record<string, unknown>).requestFullscreen = function (this: Element) {
    return enterFS(this);
  };
  (Element.prototype as unknown as Record<string, unknown>).webkitRequestFullscreen = function (this: Element) {
    return enterFS(this);
  };
  (Document.prototype as unknown as Record<string, unknown>).exitFullscreen = exitFS;
  (Document.prototype as unknown as Record<string, unknown>).webkitExitFullscreen = exitFS;

  window.addEventListener('DOMContentLoaded', injectStyles);
  window.addEventListener(
    'keydown',
    (e) => {
      if (e.key === 'Escape' && fsElement) {
        void exitFS();
      }
    },
    true
  );

  // 2. Video Element Helper & WebAudio Sample-Accurate Delay Engine
  const pickVideo = (): HTMLVideoElement | null => {
    const vids = Array.from(document.querySelectorAll('video'));
    if (!vids.length) return null;
    return vids.find((v) => !v.paused && v.readyState >= 2) || vids.find((v) => v.duration > 30) || vids[0];
  };

  let audioCtx: AudioContext | null = null;
  let hookedVideo: HTMLVideoElement | null = null;
  let mediaSource: MediaElementAudioSourceNode | null = null;
  let delayNode: DelayNode | null = null;
  let delayedGain: GainNode | null = null;
  let directGain: GainNode | null = null;
  let pcmProcessor: ScriptProcessorNode | null = null;
  let silentSink: GainNode | null = null;
  let theaterActive = false;
  let currentDelaySec = 5.0;
  let currentVolume = 1.0;

  // Linear resampler buffer for 48kHz/44.1kHz -> 16kHz mono Float32 PCM
  let pcmAccum: number[] = [];
  const TARGET_SR = 16000;
  const CHUNK_SAMPLES = 3200; // 200ms per IPC chunk

  const ensureAudioGraph = (video: HTMLVideoElement) => {
    if (audioCtx && hookedVideo === video && mediaSource) {
      if (audioCtx.state === 'suspended') {
        void audioCtx.resume();
      }
      return;
    }

    try {
      if (audioCtx && hookedVideo !== video) {
        try {
          mediaSource?.disconnect();
          pcmProcessor?.disconnect();
        } catch {
          // Ignore
        }
        mediaSource = null;
        hookedVideo = null;
      }

      if (!audioCtx) {
        audioCtx = new AudioContext({ latencyHint: 'playback' });
      }
      if (!mediaSource) {
        mediaSource = audioCtx.createMediaElementSource(video);
        hookedVideo = video;
      }

      if (!delayNode) {
        delayNode = audioCtx.createDelay(10.0);
      }
      if (!delayedGain) {
        delayedGain = audioCtx.createGain();
      }
      if (!directGain) {
        directGain = audioCtx.createGain();
      }
      if (!silentSink) {
        silentSink = audioCtx.createGain();
        silentSink.gain.value = 0;
      }

      // Direct path (active in Browse Mode, muted in Theater Mode)
      mediaSource.connect(directGain);
      directGain.connect(audioCtx.destination);

      // Delayed path (muted in Browse Mode, active in Theater Mode at exact D-second delay!)
      mediaSource.connect(delayNode);
      delayNode.connect(delayedGain);
      delayedGain.connect(audioCtx.destination);

      // Immediate Look-Ahead ASR Tap (0-second delay -> 16kHz mono PCM -> Main Process!)
      if (!pcmProcessor) {
        pcmProcessor = audioCtx.createScriptProcessor(4096, 2, 1);
        pcmProcessor.onaudioprocess = (ev) => {
          if (!theaterActive || !audioCtx) return;
          const inBuf = ev.inputBuffer;
          const ch0 = inBuf.getChannelData(0);
          const ch1 = inBuf.numberOfChannels > 1 ? inBuf.getChannelData(1) : ch0;
          const srcRate = inBuf.sampleRate;
          const ratio = srcRate / TARGET_SR;

          let sumSq = 0;
          const outCount = Math.floor(ch0.length / ratio);
          for (let i = 0; i < outCount; i++) {
            const srcIdx = Math.min(ch0.length - 1, Math.floor(i * ratio));
            const mono = 0.5 * (ch0[srcIdx] + ch1[srcIdx]);
            sumSq += mono * mono;
            pcmAccum.push(mono);
          }

          if (pcmAccum.length >= CHUNK_SAMPLES) {
            const rms = Math.sqrt(sumSq / Math.max(1, outCount));
            const payload = Float32Array.from(pcmAccum);
            pcmAccum = [];
            ipcRenderer.send('anisub:audio-pcm', {
              samples: payload,
              rms,
              captureTime: performance.now() / 1000
            });
          }
        };
      }
      mediaSource.connect(pcmProcessor);
      pcmProcessor.connect(silentSink);
      silentSink.connect(audioCtx.destination);

      applyRouting();
    } catch (err) {
      console.error('[AniSub Preload] WebAudio hook failed:', err);
    }
  };

  const applyRouting = () => {
    if (!audioCtx || !delayNode || !delayedGain || !directGain) return;
    const now = audioCtx.currentTime;
    if (theaterActive) {
      delayNode.delayTime.setValueAtTime(Math.max(0.1, Math.min(9.5, currentDelaySec)), now);
      directGain.gain.setValueAtTime(0.0, now);
      delayedGain.gain.setValueAtTime(currentVolume, now);
    } else {
      directGain.gain.setValueAtTime(1.0, now);
      delayedGain.gain.setValueAtTime(0.0, now);
    }
  };

  // 3. IPC Commands from Main Process
  ipcRenderer.on('anisub:cmd-theater-mode', (_e, cfg: { enabled: boolean; delaySeconds: number; volume: number }) => {
    injectStyles();
    theaterActive = cfg.enabled;
    currentDelaySec = cfg.delaySeconds;
    currentVolume = cfg.volume;
    pcmAccum = [];

    const v = pickVideo();
    const container = v ? v.closest('.video-js, #ani_video') || v : document.querySelector('.video-js, #ani_video');

    if (cfg.enabled) {
      if (container) {
        container.classList.add('anisub-inwindow-fs', 'anisub-theater-clean');
      }
      document.documentElement.classList.add('anisub-fs-lock');
      document.body?.classList.add('anisub-fs-lock');
      if (v) {
        ensureAudioGraph(v);
        if (v.paused) {
          void v.play().catch(() => {});
        }
      }
      applyRouting();
    } else {
      document.querySelectorAll('.anisub-theater-clean').forEach((el) => {
        el.classList.remove('anisub-inwindow-fs', 'anisub-theater-clean');
      });
      document.documentElement.classList.remove('anisub-fs-lock');
      document.body?.classList.remove('anisub-fs-lock');
      if (audioCtx && audioCtx.state === 'suspended') {
        void audioCtx.resume();
      }
      applyRouting();
    }
    window.dispatchEvent(new Event('resize'));
  });

  ipcRenderer.on('anisub:cmd-set-delay', (_e, delaySec: number) => {
    currentDelaySec = delaySec;
    applyRouting();
  });

  ipcRenderer.on('anisub:cmd-set-volume', (_e, vol: number) => {
    currentVolume = Math.max(0, Math.min(1, vol));
    if (audioCtx && delayedGain && theaterActive) {
      delayedGain.gain.setTargetAtTime(currentVolume, audioCtx.currentTime, 0.02);
    }
  });

  ipcRenderer.on('anisub:cmd-pause', (_e, paused: boolean) => {
    const v = pickVideo();
    if (!v) return;
    if (paused) {
      v.pause();
      if (audioCtx && audioCtx.state === 'running') {
        void audioCtx.suspend();
      }
    } else {
      if (audioCtx && audioCtx.state === 'suspended') {
        void audioCtx.resume();
      }
      void v.play().catch(() => {});
    }
  });

  ipcRenderer.on('anisub:cmd-seek-delta', (_e, delta: number) => {
    const v = pickVideo();
    if (!v || !Number.isFinite(v.currentTime)) return;
    v.currentTime = Math.max(0, Math.min(v.duration || 99999, v.currentTime + delta));
    // Briefly silence delayed tail during re-buffering so old audio doesn't bleed
    if (audioCtx && delayedGain && theaterActive) {
      delayedGain.gain.setValueAtTime(0, audioCtx.currentTime);
      delayedGain.gain.setValueAtTime(currentVolume, audioCtx.currentTime + Math.max(0.5, currentDelaySec));
    }
  });

  ipcRenderer.on('anisub:cmd-seek-abs', (_e, target: number) => {
    const v = pickVideo();
    if (!v) return;
    v.currentTime = Math.max(0, Math.min(v.duration || 99999, target));
    if (audioCtx && delayedGain && theaterActive) {
      delayedGain.gain.setValueAtTime(0, audioCtx.currentTime);
      delayedGain.gain.setValueAtTime(currentVolume, audioCtx.currentTime + Math.max(0.5, currentDelaySec));
    }
  });

  ipcRenderer.on('anisub:cmd-rate', (_e, rate: number) => {
    const v = pickVideo();
    if (v) v.playbackRate = rate;
  });

  ipcRenderer.on('anisub:cmd-danmaku', () => {
    const btn = document.querySelector<HTMLElement>(
      '.vjs-danmu-button, .danmu-switch, [title*="彈幕"], button[aria-label*="彈幕"]'
    );
    btn?.click();
  });

  ipcRenderer.on('anisub:cmd-exit-web-fs', () => {
    void exitFS();
  });

  // 4. Periodic Telemetry & HTML Metadata Reporter (Main Frame Only!)
  const reportTelemetry = () => {
    try {
      const v = pickVideo();
      if (!v) {
        ipcRenderer.send('anisub:telemetry', {
          hasVideo: false,
          isPlaying: false,
          currentTime: 0,
          duration: 0,
          bufferedAhead: 0,
          playbackRate: 1.0
        });
        return;
      }
      const ct = Number.isFinite(v.currentTime) ? v.currentTime : 0;
      const dur = Number.isFinite(v.duration) ? v.duration : 0;
      let buf = 0;
      if (v.buffered && v.buffered.length > 0) {
        for (let i = 0; i < v.buffered.length; i++) {
          const s = v.buffered.start(i);
          const e = v.buffered.end(i);
          if (ct >= s - 0.5 && ct <= e + 0.5) {
            buf = Math.max(0, e - ct);
            break;
          }
        }
      }
      ipcRenderer.send('anisub:telemetry', {
        hasVideo: true,
        isPlaying: !v.paused && !v.ended && v.readyState >= 2,
        currentTime: ct,
        duration: dur,
        bufferedAhead: buf,
        playbackRate: v.playbackRate || 1.0
      });
    } catch {
      // Ignore transient DOM states
    }
  };

  const reportMetadata = () => {
    try {
      const titleEl = document.querySelector('.anime_name h1, h1');
      const title = titleEl?.textContent?.trim() || document.title || '';
      const infoEl = document.querySelector('.anime_info_detail p, .uploadtime');
      const subtitleInfo = infoEl?.textContent?.trim() || '';
      const epLinks = Array.from(document.querySelectorAll<HTMLAnchorElement>('section.season ul li a, .season ul li a'));
      const episodes = epLinks
        .map((a) => {
          const li = a.closest('li');
          const isCurrent = Boolean(
            li?.classList.contains('playing') || a.classList.contains('playing') || a.href === window.location.href
          );
          return {
            id: a.href || '',
            label: (a.textContent || '').trim(),
            urlString: a.href || '',
            isCurrent
          };
        })
        .filter((x) => x.label && x.urlString);
      const danmuBtn = document.querySelector('.vjs-danmu-button');
      const danmakuEnabled = danmuBtn ? !danmuBtn.classList.contains('vjs-danmu-off') : true;

      ipcRenderer.send('anisub:metadata', {
        title,
        subtitleInfo,
        episodes,
        danmakuEnabled
      });
    } catch {
      // Ignore
    }
  };

  setInterval(reportTelemetry, 180);
  setInterval(reportMetadata, 1200);
  setTimeout(reportMetadata, 500);
})();
