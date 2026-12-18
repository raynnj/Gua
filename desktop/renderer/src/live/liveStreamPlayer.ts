import { AliRTS } from 'aliyun-rts-sdk';
import type { RtsClient } from 'aliyun-rts-sdk/dist/rtsclient';
import {
  registerManagedMediaElement,
  unregisterManagedMediaElement,
} from '../rtc/audioOutputRouter';

export interface LiveStreamPlayer {
  play(url: string, videoElement: HTMLVideoElement): Promise<void>;
  stop(): void;
  setVolume(volume: number): void; // 0..1
  setMuted(muted: boolean): void;
  release(): void;
}

/**
 * 阿里云 RTS 2.0 Web 超低延时播放器封装：
 * - 拉取 artc:// 协议流并渲染至指定 <video> 元素
 * - 独立控制直播音量与静音（与 ARTC 语音音量构成双轨独立控制）
 */
export class AliRtsWebLivePlayer implements LiveStreamPlayer {
  private client: RtsClient | null = null;
  private videoEl: HTMLVideoElement | null = null;
  private volume = 0.7;
  private muted = false;
  private playSeq = 0;

  private disposeClient(client: RtsClient): void {
    try {
      client.unsubscribe();
    } catch {
      // ignore unsubscribe errors
    }
    try {
      client.dispose();
    } catch {
      // ignore dispose errors
    }
  }

  async play(url: string, videoElement: HTMLVideoElement): Promise<void> {
    this.stop();
    const seq = ++this.playSeq;
    this.videoEl = videoElement;
    registerManagedMediaElement(videoElement);
    videoElement.muted = this.muted;
    videoElement.volume = this.muted ? 0 : this.volume;

    const client = AliRTS.createClient();
    this.client = client;

    try {
      const remoteStream = await client.subscribe(url);
      if (this.playSeq !== seq || this.client !== client) {
        this.disposeClient(client);
        return;
      }
      remoteStream.play(videoElement);
      videoElement.muted = this.muted;
      videoElement.volume = this.muted ? 0 : this.volume;
    } catch (err) {
      if (this.playSeq === seq && this.client === client) {
        this.stop();
      } else {
        this.disposeClient(client);
      }
      throw err;
    }
  }

  stop(): void {
    this.playSeq++;
    if (this.client) {
      this.disposeClient(this.client);
      this.client = null;
    }
    if (this.videoEl) {
      unregisterManagedMediaElement(this.videoEl);
      this.videoEl.srcObject = null;
      this.videoEl = null;
    }
  }

  setVolume(volume: number): void {
    this.volume = Math.max(0, Math.min(1, volume));
    if (this.videoEl && !this.muted) {
      this.videoEl.volume = this.volume;
    }
  }

  setMuted(muted: boolean): void {
    this.muted = muted;
    if (this.videoEl) {
      this.videoEl.muted = muted;
      this.videoEl.volume = muted ? 0 : this.volume;
    }
  }

  release(): void {
    this.stop();
  }
}
