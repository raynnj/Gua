type SinkCapableMediaElement = HTMLMediaElement & {
  setSinkId?: (sinkId: string) => Promise<void>;
};

let installed = false;
let currentSinkId = '';
const managedAudioElements = new Set<HTMLAudioElement>();
const managedMediaElements = new Set<HTMLMediaElement>();

function ensureHiddenHost(): HTMLDivElement | null {
  if (typeof document === 'undefined' || !document.body) return null;
  let host = document.getElementById('gua-audio-sink-host') as HTMLDivElement | null;
  if (!host) {
    host = document.createElement('div');
    host.id = 'gua-audio-sink-host';
    host.style.display = 'none';
    host.setAttribute('aria-hidden', 'true');
    document.body.appendChild(host);
  }
  return host;
}

async function applySinkIdSafe(el: HTMLMediaElement, sinkId: string): Promise<boolean> {
  const media = el as SinkCapableMediaElement;
  if (typeof media.setSinkId !== 'function') return false;
  try {
    await media.setSinkId(sinkId);
    return true;
  } catch (err) {
    // 若用户上次保存的外设已拔出，自动回退到系统默认输出，避免无声
    if (sinkId) {
      try {
        await media.setSinkId('');
      } catch {
        // ignore fallback error
      }
    }
    console.warn('[GuaAudio] setSinkId failed for', sinkId || 'default', err);
    return false;
  }
}

function pruneStaleAudioElements(): void {
  for (const el of managedAudioElements) {
    const stream = el.srcObject as MediaStream | null;
    const hasLiveTrack = Boolean(
      stream?.getAudioTracks().some((track) => track.readyState === 'live'),
    );
    if (!hasLiveTrack && el.paused && !el.src) {
      el.remove();
      managedAudioElements.delete(el);
    }
  }
}

/**
 * 拦截文档中动态创建的 <audio> 元素（特别是 aliyun-rtc-sdk 内部创建的游离远端语音 <audio>）：
 * 1. 挂载到隐藏 DOM 容器中，防止 Chromium 后台节流或回收游离音频节点
 * 2. 自动应用当前选中的输出设备（setSinkId）
 * 3. 支持用户实时切换扬声器/耳机时同步路由所有远端语音与直播画面音频
 */
export function installAudioOutputRouter(initialSinkId = ''): void {
  if (initialSinkId) {
    currentSinkId = initialSinkId;
  }
  if (installed || typeof document === 'undefined') return;
  installed = true;

  const originalCreateElement = document.createElement.bind(document);
  document.createElement = function patchedCreateElement(
    tagName: string,
    options?: ElementCreationOptions,
  ): HTMLElement {
    const el = originalCreateElement(tagName, options);
    if (typeof tagName === 'string' && tagName.toLowerCase() === 'audio') {
      const audioEl = el as HTMLAudioElement;
      managedAudioElements.add(audioEl);

      // 延迟一帧挂载：若调用方未将 <audio> 挂载到 DOM（如 ARTC SDK），将其挂入隐藏容器
      queueMicrotask(() => {
        if (!audioEl.isConnected) {
          const host = ensureHiddenHost();
          host?.appendChild(audioEl);
        }
        if (currentSinkId) {
          void applySinkIdSafe(audioEl, currentSinkId);
        }
      });
    }
    return el;
  } as typeof document.createElement;
}

export function registerManagedMediaElement(el: HTMLMediaElement | null): void {
  if (!el) return;
  managedMediaElements.add(el);
  if (currentSinkId) {
    void applySinkIdSafe(el, currentSinkId);
  }
}

export function unregisterManagedMediaElement(el: HTMLMediaElement | null): void {
  if (!el) return;
  managedMediaElements.delete(el);
}

export function getAudioOutputDevice(): string {
  return currentSinkId;
}

export async function setAudioOutputDevice(sinkId: string): Promise<void> {
  currentSinkId = sinkId || '';
  pruneStaleAudioElements();
  const targets: HTMLMediaElement[] = [
    ...managedAudioElements,
    ...managedMediaElements,
  ];
  await Promise.all(targets.map((el) => applySinkIdSafe(el, currentSinkId)));
}

export async function resumeAllManagedAudio(): Promise<void> {
  pruneStaleAudioElements();
  const tasks: Promise<void>[] = [];
  for (const el of managedAudioElements) {
    const stream = el.srcObject as MediaStream | null;
    const hasLiveTrack = Boolean(
      stream?.getAudioTracks().some((track) => track.readyState === 'live'),
    );
    if (hasLiveTrack && el.paused) {
      tasks.push(
        el.play().catch((err) => {
          console.warn('[GuaAudio] resume audio play failed:', err);
        }),
      );
    }
  }
  await Promise.all(tasks);
}

export function clearStaleManagedAudio(): void {
  pruneStaleAudioElements();
}

/**
 * 生成短促柔和的双音提示 WAV 并通过目标输出设备播放，用于验证扬声器/耳机输出是否正常。
 */
export async function playSpeakerTestTone(sinkId?: string): Promise<void> {
  if (typeof window === 'undefined' || typeof document === 'undefined') return;
  const sampleRate = 22050;
  const durationSec = 0.36;
  const numSamples = Math.floor(sampleRate * durationSec);
  const buffer = new ArrayBuffer(44 + numSamples * 2);
  const view = new DataView(buffer);

  const writeStr = (offset: number, str: string) => {
    for (let i = 0; i < str.length; i++) {
      view.setUint8(offset + i, str.charCodeAt(i));
    }
  };
  writeStr(0, 'RIFF');
  view.setUint32(4, 36 + numSamples * 2, true);
  writeStr(8, 'WAVE');
  writeStr(12, 'fmt ');
  view.setUint32(16, 16, true);
  view.setUint16(20, 1, true);
  view.setUint16(22, 1, true);
  view.setUint32(24, sampleRate, true);
  view.setUint32(28, sampleRate * 2, true);
  view.setUint16(32, 2, true);
  view.setUint16(34, 16, true);
  writeStr(36, 'data');
  view.setUint32(40, numSamples * 2, true);

  for (let i = 0; i < numSamples; i++) {
    const t = i / sampleRate;
    const freq = t < 0.16 ? 523.25 : 659.25; // C5 -> E5
    const localT = t < 0.16 ? t : t - 0.16;
    const segLen = t < 0.16 ? 0.16 : 0.2;
    const env = Math.min(1, localT / 0.015) * Math.max(0, 1 - localT / segLen);
    const sample = Math.sin(2 * Math.PI * freq * t) * 0.28 * env;
    view.setInt16(44 + i * 2, Math.max(-1, Math.min(1, sample)) * 0x7fff, true);
  }

  const blob = new Blob([buffer], { type: 'audio/wav' });
  const url = URL.createObjectURL(blob);
  const audio = new Audio(url);
  audio.volume = 0.85;

  const targetSink = sinkId !== undefined ? sinkId : currentSinkId;
  if (targetSink) {
    await applySinkIdSafe(audio, targetSink);
  }

  try {
    await audio.play();
    await new Promise<void>((resolve) => {
      const done = () => {
        audio.onended = null;
        audio.onerror = null;
        resolve();
      };
      audio.onended = done;
      audio.onerror = done;
      setTimeout(done, 700);
    });
  } finally {
    URL.revokeObjectURL(url);
  }
}
