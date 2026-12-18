import AliRtcEngine, {
  AliRtcDataChannelMsg,
  AliRtcDataMsgType,
  AliRtcSdkChannelProfile,
  AliRtcSdkClientRole,
} from 'aliyun-rtc-sdk';

export interface RtcVoiceListener {
  onJoinResult(success: boolean, message?: string): void;
  onRemoteUserOffline(uid: string): void;
  onDataChannelMessage(uid: string, bytes: Uint8Array): void;
  onSpeakingUsersChanged(speakingUids: Set<string>, localSpeaking: boolean): void;
}

export interface RtcVoiceEngine {
  joinRoom(params: {
    base64Token: string;
    displayName: string;
    initialMicEnabled: boolean;
    initialVoiceVolume: number; // 0..100
    listener: RtcVoiceListener;
  }): Promise<void>;
  leaveRoom(): Promise<void>;
  setMicMuted(muted: boolean): void;
  setDeafened(deafened: boolean): void;
  setPlayoutVolume(volume: number): void;
  sendDataChannelMessage(bytes: Uint8Array): boolean;
  release(): Promise<void>;
}

/**
 * 阿里云 ARTC Web SDK 封装：
 * - 纯语音模式 + 互动角色，确保 DataChannel 双向收发与 Android 100% 互通
 * - 闭麦始终使用 muteLocalMic(true) 推静音帧，禁止停止推流导致 DataChannel 断链
 */
export class AliRtcWebVoiceEngine implements RtcVoiceEngine {
  private engine: AliRtcEngine | null = null;
  private listener: RtcVoiceListener | null = null;
  private savedVoiceVolume = 100;
  private deafened = false;
  private joined = false;
  private joinSeq = 0;

  private readonly onRemoteOffline = (userId: string) => {
    this.listener?.onRemoteUserOffline(userId);
  };

  private readonly onDataChannelMsg = (uid: string, message: AliRtcDataChannelMsg) => {
    if (!message?.data) return;
    const bytes = new Uint8Array(message.data);
    this.listener?.onDataChannelMessage(uid, bytes);
  };

  private readonly onAudioVolume = (speakers: Array<{ userId: string; volume: number }>) => {
    const speakingUids = new Set<string>();
    let localSpeaking = false;
    for (const s of speakers ?? []) {
      if (s.volume > 15) {
        if (!s.userId || s.userId === '0') {
          localSpeaking = true;
        } else {
          speakingUids.add(s.userId);
        }
      }
    }
    this.listener?.onSpeakingUsersChanged(speakingUids, localSpeaking);
  };

  async joinRoom(params: {
    base64Token: string;
    displayName: string;
    initialMicEnabled: boolean;
    initialVoiceVolume: number;
    listener: RtcVoiceListener;
  }): Promise<void> {
    const seq = ++this.joinSeq;
    this.listener = params.listener;
    this.savedVoiceVolume = Math.max(0, Math.min(100, Math.round(params.initialVoiceVolume)));
    this.deafened = false;

    // Gua ARTC 仅使用纯音频 (Opus) + DataChannel，不依赖 H.264 视频编解码；
    // 不能用 AliRtcEngine.isSupported().support 直接拦截（Electron 开源构建不含专有 H.264 会返回 support: false）
    if (typeof window === 'undefined' || typeof window.RTCPeerConnection !== 'function') {
      params.listener.onJoinResult(false, '当前环境不支持实时语音通话');
      return;
    }

    const rtc = this.ensureEngine();
    rtc.setChannelProfile(AliRtcSdkChannelProfile.AliRtcSdkInteractiveLive);
    await rtc.setClientRole(AliRtcSdkClientRole.AliRtcSdkInteractive);
    if (this.joinSeq !== seq) return;
    rtc.setAudioOnlyMode(true);

    // 必须在 joinChannel 前开启双向自定义消息通道（DataChannel）
    // 同时开启 enablePubSubDataWithoutMedia，确保无麦克风或静音状态下消息通道仍可正常建立
    rtc.setParameter(
      JSON.stringify({
        data: {
          enablePubDataChannel: true,
          enableSubDataChannel: true,
          enablePubSubDataWithoutMedia: true,
        },
      }),
    );

    rtc.enableAudioVolumeIndication(400);
    rtc.setPlayoutVolume(this.savedVoiceVolume);

    try {
      await rtc.joinChannel(params.base64Token, params.displayName);
      if (this.joinSeq !== seq) {
        try {
          await rtc.leaveChannel();
        } catch {
          // ignore stale leave errors
        }
        return;
      }
      this.joined = true;
      rtc.muteLocalMic(!params.initialMicEnabled);
      params.listener.onJoinResult(true);
    } catch (err) {
      if (this.joinSeq !== seq) return;
      this.joined = false;
      console.error('[GuaVoice] joinChannel failed:', err);
      const msg = err instanceof Error ? err.message : '连接房间失败，请检查网络或麦克风权限';
      params.listener.onJoinResult(false, msg);
    }
  }

  async leaveRoom(): Promise<void> {
    this.joinSeq++;
    this.joined = false;
    this.listener = null;
    const rtc = this.engine;
    if (rtc) {
      try {
        await rtc.leaveChannel();
      } catch {
        // ignore leave errors
      }
    }
  }

  setMicMuted(muted: boolean): void {
    if (!this.engine || !this.joined) return;
    this.engine.muteLocalMic(muted);
  }

  setDeafened(deafened: boolean): void {
    this.deafened = deafened;
    if (!this.engine) return;
    this.engine.setPlayoutVolume(deafened ? 0 : this.savedVoiceVolume);
  }

  setPlayoutVolume(volume: number): void {
    this.savedVoiceVolume = Math.max(0, Math.min(100, Math.round(volume)));
    if (!this.engine || this.deafened) return;
    this.engine.setPlayoutVolume(this.savedVoiceVolume);
  }

  sendDataChannelMessage(bytes: Uint8Array): boolean {
    if (!this.engine || !this.joined) return false;
    try {
      const copy = new Uint8Array(bytes.byteLength);
      copy.set(bytes);
      const msg = new AliRtcDataChannelMsg(copy.buffer, AliRtcDataMsgType.AliEngineDataMsgCustom);
      this.engine.sendDataChannelMessage(msg);
      return true;
    } catch {
      return false;
    }
  }

  async release(): Promise<void> {
    await this.leaveRoom();
    if (this.engine) {
      try {
        this.engine.off('remoteUserOffLineNotify', this.onRemoteOffline);
        this.engine.off('dataChannelMsg', this.onDataChannelMsg);
        this.engine.off('audioVolume', this.onAudioVolume);
      } catch {
        // ignore listener cleanup errors
      }
      try {
        this.engine.destroy();
      } catch {
        // ignore destroy errors
      }
      this.engine = null;
    }
  }

  private ensureEngine(): AliRtcEngine {
    if (this.engine) return this.engine;
    const rtc = AliRtcEngine.getInstance();

    rtc.on('remoteUserOffLineNotify', this.onRemoteOffline);
    rtc.on('dataChannelMsg', this.onDataChannelMsg);
    rtc.on('audioVolume', this.onAudioVolume);

    this.engine = rtc;
    return rtc;
  }
}

/**
 * 未配置云密钥时的本地空实现，用于纯界面体验与联调
 */
export class NoOpRtcVoiceEngine implements RtcVoiceEngine {
  async joinRoom(params: {
    base64Token: string;
    displayName: string;
    initialMicEnabled: boolean;
    initialVoiceVolume: number;
    listener: RtcVoiceListener;
  }): Promise<void> {
    params.listener.onJoinResult(true);
  }
  async leaveRoom(): Promise<void> {}
  setMicMuted(_muted: boolean): void {}
  setDeafened(_deafened: boolean): void {}
  setPlayoutVolume(_volume: number): void {}
  sendDataChannelMessage(_bytes: Uint8Array): boolean {
    return true;
  }
  async release(): Promise<void> {}
}
