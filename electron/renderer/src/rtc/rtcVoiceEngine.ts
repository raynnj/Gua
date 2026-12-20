import AliRtcEngine, {
  AliRtcConnectionStatus,
  AliRtcDataChannelMsg,
  AliRtcDataMsgType,
  AliRtcErrorCode,
  AliRtcPublishState,
  AliRtcSdkChannelProfile,
  AliRtcSdkClientRole,
  AliRtcSubscribeState,
} from 'aliyun-rtc-sdk';
import { clearStaleManagedAudio, resumeAllManagedAudio } from './audioOutputRouter';

export interface RtcVoiceListener {
  onJoinResult(success: boolean, message?: string): void;
  onRemoteUserOffline(uid: string): void;
  onDataChannelMessage(uid: string, bytes: Uint8Array): void;
  onSpeakingUsersChanged(speakingUids: Set<string>, localSpeaking: boolean): void;
  onConnectionStateChanged?: (state: 'reconnecting' | 'reconnected' | 'error', message?: string) => void;
  onMicStateChanged?: (ready: boolean, message?: string) => void;
}

export interface RtcJoinParams {
  base64Token: string;
  refreshToken?: () => Promise<string>;
  displayName: string;
  initialMicEnabled: boolean;
  initialVoiceVolume: number; // 0..100
  initialMicDeviceId?: string;
  listener: RtcVoiceListener;
}

export interface RtcVoiceEngine {
  joinRoom(params: RtcJoinParams): Promise<void>;
  leaveRoom(): Promise<void>;
  setMicMuted(muted: boolean): void;
  setDeafened(deafened: boolean): void;
  setPlayoutVolume(volume: number): void;
  switchMicrophone(deviceId: string): Promise<boolean>;
  retryMicCapture(): Promise<boolean>;
  getLocalAudioTrack(): Promise<MediaStreamTrack | null>;
  sendDataChannelMessage(bytes: Uint8Array): boolean;
  release(): Promise<void>;
}

const RECONNECT_BASE_DELAY_MS = 2000;
const RECONNECT_MAX_DELAY_MS = 15_000;

async function captureMicTrack(preferredDeviceId: string): Promise<{
  track: MediaStreamAudioTrack;
  resolvedDeviceId: string;
}> {
  if (typeof navigator === 'undefined' || !navigator.mediaDevices?.getUserMedia) {
    throw new Error('mediaDevices unavailable');
  }

  const attempts: MediaStreamConstraints[] = [];
  if (preferredDeviceId) {
    attempts.push({ audio: { deviceId: { exact: preferredDeviceId } } });
    attempts.push({ audio: { deviceId: { ideal: preferredDeviceId } } });
  }
  attempts.push({ audio: true });

  let lastError: unknown;
  for (const constraints of attempts) {
    try {
      const stream = await navigator.mediaDevices.getUserMedia(constraints);
      const track = stream.getAudioTracks()[0];
      if (track && track.readyState === 'live') {
        const settingsDeviceId = track.getSettings?.().deviceId || preferredDeviceId || 'default';
        return { track, resolvedDeviceId: settingsDeviceId };
      }
      stream.getTracks().forEach((t) => t.stop());
    } catch (err) {
      lastError = err;
    }
  }
  throw lastError ?? new Error('failed to capture microphone track');
}

/**
 * 阿里云 ARTC Web SDK 封装：
 * - 纯语音模式 + 互动角色，确保 DataChannel 双向收发与 Android 100% 互通
 * - 闭麦始终使用 muteLocalMic(true) 推静音帧，禁止停止推流导致 DataChannel 断链
 * - 入房后校验本地音轨是否真正采集并推流，若系统默认采集失败则自动回退重试
 * - 支持实时热切换麦克风输入设备与掉线自动退避重连
 */
export class AliRtcWebVoiceEngine implements RtcVoiceEngine {
  private engine: AliRtcEngine | null = null;
  private listener: RtcVoiceListener | null = null;
  private lastJoinParams: RtcJoinParams | null = null;
  private savedVoiceVolume = 100;
  private currentMicMuted = false;
  private preferredMicDeviceId = '';
  private deafened = false;
  private joined = false;
  private hasJoinedOnce = false;
  private manualLeaving = false;
  private reconnecting = false;
  private reconnectInFlight = false;
  private reconnectAttempts = 0;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private joinSeq = 0;
  private micErrorNotified = false;
  private micReady = false;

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

  private readonly onAudioPublishStateChanged = (
    _oldState: AliRtcPublishState,
    newState: AliRtcPublishState,
  ) => {
    console.info('[GuaVoice] audioPublishStateChanged ->', newState);
    if (newState === AliRtcPublishState.AliRtcStatePublished) {
      this.setMicReadyState(true);
    }
  };

  private readonly onAudioSubscribeStateChanged = (
    uid: string,
    _oldState: AliRtcSubscribeState,
    newState: AliRtcSubscribeState,
  ) => {
    console.info('[GuaVoice] audioSubscribeStateChanged:', uid, '->', newState);
    if (newState === AliRtcSubscribeState.AliRtcStateSubscribed) {
      void resumeAllManagedAudio();
    }
  };

  private readonly onConnectionStatusChange = (status: AliRtcConnectionStatus) => {
    if (this.manualLeaving || this.reconnectInFlight) return;
    if (status === AliRtcConnectionStatus.AliRtcConnectionStatusReconnecting) {
      if (!this.reconnecting) {
        this.reconnecting = true;
        this.listener?.onConnectionStateChanged?.('reconnecting', '网络波动，正在自动重连...');
      }
    } else if (status === AliRtcConnectionStatus.AliRtcConnectionStatusConnected) {
      if (this.reconnecting) {
        this.reconnecting = false;
        this.reconnectAttempts = 0;
        this.clearReconnectTimer();
        this.joined = true;
        this.applyAudioState();
        void this.ensureLocalMicPublished();
        void resumeAllManagedAudio();
        this.listener?.onConnectionStateChanged?.('reconnected', '已重新连接');
      }
    } else if (
      status === AliRtcConnectionStatus.AliRtcConnectionStatusFailed ||
      (status === AliRtcConnectionStatus.AliRtcConnectionStatusDisconnected && this.hasJoinedOnce)
    ) {
      this.joined = false;
      this.scheduleAutoReconnect('连接断开，正在自动重连...');
    }
  };

  private readonly onBye = (code: number) => {
    if (this.manualLeaving || this.reconnectInFlight) return;
    console.warn('[GuaVoice] received bye event, code =', code);
    this.joined = false;
    this.scheduleAutoReconnect('连接已中断，正在自动重连...');
  };

  private readonly onAuthExpired = () => {
    if (this.manualLeaving) return;
    this.joined = false;
    this.scheduleAutoReconnect('连接凭证已刷新，正在重连...');
  };

  private readonly onRemoteAudioAutoPlayFail = (uid: string) => {
    console.warn('[GuaVoice] remoteAudioAutoPlayFail for uid =', uid);
    const rtc = this.engine as (AliRtcEngine & { resumeAudio?: () => Promise<void> }) | null;
    if (rtc?.resumeAudio) {
      void rtc.resumeAudio().catch(() => {});
    }
    void resumeAllManagedAudio();
  };

  private readonly onOccurError = (error: { errorCode?: number; message?: string }) => {
    console.warn('[GuaVoice] occurError:', error?.errorCode, error?.message);
    const code = error?.errorCode;
    if (
      code === AliRtcErrorCode.ERR_MIC_OPEN_FAIL ||
      code === AliRtcErrorCode.ERR_MIC_AUTH_FAIL ||
      code === AliRtcErrorCode.ERR_MIC_NOT_AVAILABLE ||
      code === AliRtcErrorCode.ERR_SDK_PUBLISH_AUDIO_STREAM_FAILED
    ) {
      this.setMicReadyState(false, '无法打开麦克风，请在右上角检查权限或切换输入设备');
      if (!this.micErrorNotified) {
        this.micErrorNotified = true;
        this.listener?.onConnectionStateChanged?.('error', '无法打开麦克风，请检查系统麦克风权限或设备');
      }
    }
  };

  private readonly onWindowOnline = () => {
    if (this.manualLeaving || !this.lastJoinParams) return;
    if (!this.joined) {
      this.clearReconnectTimer();
      this.reconnectAttempts = 0;
      void this.executeReconnect();
    }
  };

  private setMicReadyState(ready: boolean, message?: string): void {
    if (this.micReady === ready && !message) return;
    this.micReady = ready;
    this.listener?.onMicStateChanged?.(ready, message);
  }

  async joinRoom(params: RtcJoinParams): Promise<void> {
    const seq = ++this.joinSeq;
    this.clearReconnectTimer();
    this.manualLeaving = false;
    this.reconnecting = false;
    this.reconnectAttempts = 0;
    this.hasJoinedOnce = false;
    this.micErrorNotified = false;
    this.micReady = false;
    this.listener = params.listener;
    this.lastJoinParams = params;
    this.currentMicMuted = !params.initialMicEnabled;
    this.savedVoiceVolume = Math.max(0, Math.min(100, Math.round(params.initialVoiceVolume)));
    this.preferredMicDeviceId = params.initialMicDeviceId || '';
    this.deafened = false;

    if (typeof window !== 'undefined') {
      window.removeEventListener('online', this.onWindowOnline);
      window.addEventListener('online', this.onWindowOnline);

      // macOS 首次进房时提前触发系统麦克风授权弹窗，避免 WebRTC 静默采空
      try {
        const micPerm = await window.guaDesktop?.getMicPermissionStatus();
        if (micPerm === 'not-determined') {
          await window.guaDesktop?.requestMicPermission();
        }
      } catch {
        // ignore IPC errors in non-desktop browser
      }
      if (this.joinSeq !== seq || this.manualLeaving) return;
    }

    // Gua ARTC 仅使用纯音频 (Opus) + DataChannel，不依赖 H.264 视频编解码
    if (typeof window === 'undefined' || typeof window.RTCPeerConnection !== 'function') {
      params.listener.onJoinResult(false, '当前环境不支持实时语音通话');
      return;
    }

    const ok = await this.connectChannel(seq, params.base64Token, params.displayName, false);
    if (this.joinSeq !== seq) return;
    if (ok) {
      this.hasJoinedOnce = true;
      params.listener.onJoinResult(true);
    } else {
      params.listener.onJoinResult(false, '连接房间失败，正在自动重试...');
      this.scheduleAutoReconnect();
    }
  }

  private async resolvePreferredMicBeforeJoin(): Promise<string> {
    if (!this.preferredMicDeviceId) return '';
    if (typeof navigator === 'undefined' || !navigator.mediaDevices?.enumerateDevices) {
      return '';
    }
    try {
      const devices = await navigator.mediaDevices.enumerateDevices();
      const exists = devices.some(
        (d) => d.kind === 'audioinput' && d.deviceId === this.preferredMicDeviceId,
      );
      return exists ? this.preferredMicDeviceId : '';
    } catch {
      return '';
    }
  }

  private async connectChannel(
    seq: number,
    base64Token: string,
    displayName: string,
    isReconnect: boolean,
  ): Promise<boolean> {
    const rtc = this.ensureEngine();
    if (isReconnect) {
      try {
        await rtc.leaveChannel();
      } catch {
        // ignore cleanup error before rejoin
      }
      if (this.joinSeq !== seq || this.manualLeaving) return false;
    }

    rtc.setChannelProfile(AliRtcSdkChannelProfile.AliRtcSdkInteractiveLive);
    await rtc.setClientRole(AliRtcSdkClientRole.AliRtcSdkInteractive);
    if (this.joinSeq !== seq || this.manualLeaving) return false;
    rtc.setAudioOnlyMode(true);

    // 显式确保开启本地音频推送与远端音频自动订阅
    try {
      await rtc.publishLocalAudioStream(true);
    } catch {
      // ignore pre-join publish flag error
    }
    rtc.setDefaultSubscribeAllRemoteAudioStreams(true);

    // 若用户选择了指定麦克风且当前仍在线，提前写入 SDK 采集约束（避免传入空字符串触发 OverconstrainedError）
    const validPreferredMic = await this.resolvePreferredMicBeforeJoin();
    if (this.joinSeq !== seq || this.manualLeaving) return false;
    if (validPreferredMic) {
      const rtcWithMicSetter = rtc as AliRtcEngine & {
        setMicrophoneDeviceId?: (deviceId: string) => void;
      };
      try {
        rtcWithMicSetter.setMicrophoneDeviceId?.(validPreferredMic);
      } catch {
        // fallback to default mic
      }
    }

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
    rtc.setPlayoutVolume(this.deafened ? 0 : this.savedVoiceVolume);

    try {
      await rtc.joinChannel(base64Token, displayName);
      if (this.joinSeq !== seq || this.manualLeaving) {
        try {
          await rtc.leaveChannel();
        } catch {
          // ignore stale leave errors
        }
        return false;
      }
      this.joined = true;
      await this.ensureLocalMicPublished();
      if (this.joinSeq !== seq || this.manualLeaving) return false;
      this.applyAudioState();
      void resumeAllManagedAudio();
      return true;
    } catch (err) {
      if (this.joinSeq !== seq || this.manualLeaving) return false;
      this.joined = false;
      console.error('[GuaVoice] joinChannel failed:', err);
      return false;
    }
  }

  /**
   * 校验入房后本地麦克风音轨是否已成功采集并推送；
   * 若 SDK 默认采集阶段因设备切换或权限时序失败而退化为纯消息模式，在此主动补采并推流。
   */
  private async ensureLocalMicPublished(): Promise<boolean> {
    if (!this.engine || !this.joined) return false;
    try {
      const existingTrack = await this.engine.getAudioTrack();
      if (existingTrack && existingTrack.readyState === 'live') {
        this.setMicReadyState(true);
        return true;
      }
    } catch {
      // fall through to explicit capture
    }

    return await this.switchMicrophone(this.preferredMicDeviceId);
  }

  async switchMicrophone(deviceId: string): Promise<boolean> {
    this.preferredMicDeviceId = deviceId || '';
    const rtc = this.engine;
    if (!rtc || !this.joined) {
      return true;
    }

    try {
      const { track, resolvedDeviceId } = await captureMicTrack(this.preferredMicDeviceId);
      if (this.engine !== rtc || !this.joined) {
        track.stop();
        return false;
      }
      await rtc.switchMicrophone(resolvedDeviceId, track);
      try {
        await rtc.publishLocalAudioStream(true);
      } catch {
        // ignore if already published
      }
      this.applyAudioState();
      this.micErrorNotified = false;
      this.setMicReadyState(true);
      console.info('[GuaVoice] microphone active:', track.label || resolvedDeviceId);
      return true;
    } catch (err) {
      console.warn('[GuaVoice] switchMicrophone failed:', err);
      this.setMicReadyState(false, '无法打开麦克风，请检查系统麦克风权限或更换设备');
      return false;
    }
  }

  async retryMicCapture(): Promise<boolean> {
    if (typeof window !== 'undefined') {
      try {
        await window.guaDesktop?.requestMicPermission();
      } catch {
        // ignore
      }
    }
    return await this.switchMicrophone(this.preferredMicDeviceId);
  }

  async getLocalAudioTrack(): Promise<MediaStreamTrack | null> {
    if (!this.engine || !this.joined) return null;
    try {
      const track = await this.engine.getAudioTrack();
      return track && track.readyState === 'live' ? track : null;
    } catch {
      return null;
    }
  }

  private applyAudioState(): void {
    if (!this.engine || !this.joined) return;
    try {
      this.engine.muteLocalMic(this.currentMicMuted);
    } catch {
      // ignore mute error if no mic attached
    }
    this.engine.setPlayoutVolume(this.deafened ? 0 : this.savedVoiceVolume);
  }

  private scheduleAutoReconnect(toastMessage?: string): void {
    if (this.manualLeaving || this.reconnectInFlight || !this.lastJoinParams || this.reconnectTimer !== null) return;
    if (!this.reconnecting) {
      this.reconnecting = true;
      if (toastMessage) {
        this.listener?.onConnectionStateChanged?.('reconnecting', toastMessage);
      }
    }
    const delayMs = Math.min(
      RECONNECT_MAX_DELAY_MS,
      RECONNECT_BASE_DELAY_MS * Math.pow(2, Math.min(this.reconnectAttempts, 3)),
    );
    this.reconnectAttempts++;
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      void this.executeReconnect();
    }, delayMs);
  }

  private async executeReconnect(): Promise<void> {
    if (this.manualLeaving || this.reconnectInFlight || !this.lastJoinParams) return;
    this.reconnectInFlight = true;
    const seq = this.joinSeq;
    const params = this.lastJoinParams;
    let ok = false;
    try {
      let token = params.base64Token;
      if (params.refreshToken) {
        try {
          token = await params.refreshToken();
        } catch {
          // fallback to previous token
        }
      }
      if (this.joinSeq !== seq || this.manualLeaving) return;
      ok = await this.connectChannel(seq, token, params.displayName, true);
    } finally {
      this.reconnectInFlight = false;
    }
    if (this.joinSeq !== seq || this.manualLeaving) return;

    if (ok) {
      const wasFirstJoin = !this.hasJoinedOnce;
      this.hasJoinedOnce = true;
      this.reconnecting = false;
      this.reconnectAttempts = 0;
      if (wasFirstJoin) {
        this.listener?.onJoinResult(true);
      }
      this.listener?.onConnectionStateChanged?.('reconnected', '已重新连接');
    } else {
      this.scheduleAutoReconnect();
    }
  }

  private clearReconnectTimer(): void {
    if (this.reconnectTimer !== null) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
  }

  async leaveRoom(): Promise<void> {
    this.manualLeaving = true;
    this.joinSeq++;
    this.clearReconnectTimer();
    this.joined = false;
    this.hasJoinedOnce = false;
    this.reconnecting = false;
    this.reconnectAttempts = 0;
    this.micReady = false;
    this.listener = null;
    this.lastJoinParams = null;
    if (typeof window !== 'undefined') {
      window.removeEventListener('online', this.onWindowOnline);
    }
    const rtc = this.engine;
    if (rtc) {
      try {
        await rtc.leaveChannel();
      } catch {
        // ignore leave errors
      }
    }
    clearStaleManagedAudio();
  }

  setMicMuted(muted: boolean): void {
    this.currentMicMuted = muted;
    if (!this.engine || !this.joined) return;
    if (!muted && !this.micReady) {
      void this.retryMicCapture();
      return;
    }
    try {
      this.engine.muteLocalMic(muted);
    } catch {
      // ignore if mic not available
    }
  }

  setDeafened(deafened: boolean): void {
    this.deafened = deafened;
    if (!this.engine) return;
    this.engine.setPlayoutVolume(deafened ? 0 : this.savedVoiceVolume);
    if (!deafened) {
      void resumeAllManagedAudio();
    }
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
        this.engine.off('audioPublishStateChanged', this.onAudioPublishStateChanged);
        this.engine.off('audioSubscribeStateChanged', this.onAudioSubscribeStateChanged);
        this.engine.off('connectionStatusChange', this.onConnectionStatusChange);
        this.engine.off('bye', this.onBye);
        this.engine.off('authInfoExpired', this.onAuthExpired);
        this.engine.off('remoteAudioAutoPlayFail', this.onRemoteAudioAutoPlayFail);
        this.engine.off('occurError', this.onOccurError);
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
    rtc.on('audioPublishStateChanged', this.onAudioPublishStateChanged);
    rtc.on('audioSubscribeStateChanged', this.onAudioSubscribeStateChanged);
    rtc.on('connectionStatusChange', this.onConnectionStatusChange);
    rtc.on('bye', this.onBye);
    rtc.on('authInfoExpired', this.onAuthExpired);
    rtc.on('remoteAudioAutoPlayFail', this.onRemoteAudioAutoPlayFail);
    rtc.on('occurError', this.onOccurError);

    this.engine = rtc;
    return rtc;
  }
}

/**
 * 未配置云密钥时的本地空实现，用于纯界面体验与联调
 */
export class NoOpRtcVoiceEngine implements RtcVoiceEngine {
  async joinRoom(params: RtcJoinParams): Promise<void> {
    params.listener.onMicStateChanged?.(true);
    params.listener.onJoinResult(true);
  }
  async leaveRoom(): Promise<void> {}
  setMicMuted(_muted: boolean): void {}
  setDeafened(_deafened: boolean): void {}
  setPlayoutVolume(_volume: number): void {}
  async switchMicrophone(_deviceId: string): Promise<boolean> {
    return true;
  }
  async retryMicCapture(): Promise<boolean> {
    return true;
  }
  async getLocalAudioTrack(): Promise<MediaStreamTrack | null> {
    return null;
  }
  sendDataChannelMessage(_bytes: Uint8Array): boolean {
    return true;
  }
  async release(): Promise<void> {}
}
