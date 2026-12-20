import {
  isArtcConfigured,
  isLiveConfigured,
  loadCloudConfig,
} from '../../config/cloudConfig';
import { UploadProgress, uploadFileToOss } from '../../core/media/ossUploader';
import { DataChannelSender, SendPriority } from '../../core/protocol/dataChannelSender';
import {
  MAX_PACKET_UTF8_BYTES,
  trimToUtf8Bytes,
  validateTextMessage,
} from '../../core/protocol/messageValidator';
import {
  ChatData,
  ChatItem,
  ChatTypes,
  DcPacket,
  FileBody,
  JsonPacketCodec,
  PROTOCOL_VERSION,
  PacketKinds,
  isTextChat,
} from '../../core/protocol/protocolModels';
import { PeerPresence, RoomSyncEngine } from '../../core/protocol/roomSyncEngine';
import {
  buildArtcBase64Token,
  buildRtsPlayUrl,
  buildWhipPushUrl,
} from '../../core/signing/aliyunSigner';
import { IndexedDbMessageStore } from '../../core/storage/indexedDbMessages';
import {
  UserProfile,
  loadUserProfile,
  saveUserProfile,
} from '../../core/storage/localStoragePrefs';
import { AliRtsWebLivePlayer } from '../../live/liveStreamPlayer';
import {
  playSpeakerTestTone,
  setAudioOutputDevice,
} from '../../rtc/audioOutputRouter';
import {
  AliRtcWebVoiceEngine,
  NoOpRtcVoiceEngine,
  RtcVoiceEngine,
} from '../../rtc/rtcVoiceEngine';
import type { MicPermissionStatus } from '../../vite-env.d';

export interface AudioDeviceOption {
  deviceId: string;
  label: string;
}

export interface VoiceMemberUi {
  uid: string;
  name: string;
  avatarId: number;
  isMe: boolean;
  isSpeaking: boolean;
  liveStream: string | null;
}

export interface DanmakuEntry {
  key: string;
  item: ChatItem;
  topPercent: number;
  durationSec: number;
}

function generateMessageId(): string {
  const tsPart = Date.now().toString(36).toUpperCase().padStart(9, '0');
  const randBytes = new Uint8Array(5);
  globalThis.crypto.getRandomValues(randBytes);
  const randPart = Array.from(randBytes, (b) => b.toString(16).padStart(2, '0'))
    .join('')
    .toUpperCase();
  return `${tsPart}${randPart}`;
}

/**
 * Svelte 5 Runes 响应式房间状态引擎：
 * 直接驱动 ARTC 语音、DataChannel 同步、IndexedDB 端侧存储、RTS 2.0 直播与 OSS 上传，
 * 无需任何 React useRef 闭包同步样板代码。
 */
export class GuaRoomStore {
  readonly config = loadCloudConfig();
  private readonly codec = new JsonPacketCodec();
  private readonly messageStore = new IndexedDbMessageStore();

  profile = $state<UserProfile>(loadUserProfile());
  currentRoomCode = $state<string | null>(null);
  micEnabled = $state(true);
  deafened = $state(false);
  localSpeaking = $state(false);
  speakingUids = $state<Set<string>>(new Set());
  peers = $state<PeerPresence[]>([]);
  messages = $state<ChatItem[]>([]);
  isBroadcastingLive = $state(false);
  watchingStream = $state<string | null>(null);
  watchingHostName = $state('');
  livePlayError = $state<string | null>(null);
  liveMuted = $state(false);
  fullscreenStage = $state(false);
  danmakuEnabled = $state(true);
  danmakuEntries = $state<DanmakuEntry[]>([]);
  uploadingFile = $state(false);
  uploadProgress = $state<UploadProgress | null>(null);
  toast = $state<string | null>(null);
  microphones = $state<AudioDeviceOption[]>([]);
  speakers = $state<AudioDeviceOption[]>([]);
  micReady = $state(true);
  micErrorMessage = $state<string | null>(null);
  micPermissionStatus = $state<MicPermissionStatus>('granted');

  private rtc: RtcVoiceEngine | null = null;
  private sender: DataChannelSender | null = null;
  private sync: RoomSyncEngine | null = null;
  private livePlayer: AliRtsWebLivePlayer | null = null;
  private videoEl: HTMLVideoElement | null = null;
  private uploadAbortController: AbortController | null = null;
  private joinedAtMs = 0;
  private toastTimer: ReturnType<typeof setTimeout> | null = null;
  private playSeq = 0;
  private roomSessionSeq = 0;
  private readonly onMediaDevicesChanged = () => {
    void this.refreshAudioDevices();
  };

  constructor() {
    if (typeof navigator !== 'undefined' && navigator.mediaDevices?.addEventListener) {
      navigator.mediaDevices.addEventListener('devicechange', this.onMediaDevicesChanged);
    }
    void this.refreshAudioDevices();
  }

  members = $derived.by<VoiceMemberUi[]>(() => {
    const me: VoiceMemberUi = {
      uid: this.profile.uid,
      name: this.profile.nickname.trim() || '好友',
      avatarId: this.profile.avatarId,
      isMe: true,
      isSpeaking: this.localSpeaking && this.micEnabled,
      liveStream: this.isBroadcastingLive ? this.profile.uid : null,
    };
    const remote: VoiceMemberUi[] = this.peers.map((p) => ({
      uid: p.uid,
      name: p.name,
      avatarId: p.avatar,
      isMe: false,
      isSpeaking: this.speakingUids.has(p.uid),
      liveStream: p.liveStream,
    }));
    return [me, ...remote];
  });

  buildFreshWhipPushUrl(): string | null {
    if (!isLiveConfigured(this.config)) return null;
    return buildWhipPushUrl({
      pushDomain: this.config.livePushDomain,
      appName: this.config.liveAppName,
      streamName: this.profile.uid,
      authKey: this.config.liveAuthKey,
    });
  }

  showToast(msg: string): void {
    this.toast = msg;
    if (this.toastTimer) clearTimeout(this.toastTimer);
    this.toastTimer = setTimeout(() => {
      this.toast = null;
    }, 2400);
  }

  updateProfile(patch: Partial<UserProfile>): void {
    this.profile = { ...this.profile, ...patch };
    saveUserProfile(this.profile);
  }

  attachVideoElement(el: HTMLVideoElement | null): void {
    this.videoEl = el;
    if (!el) {
      this.livePlayer?.stop();
      return;
    }
    if (this.watchingStream) {
      void this.startLivePlayback(this.watchingStream, el);
    }
  }

  private async startLivePlayback(streamName: string, videoEl: HTMLVideoElement): Promise<void> {
    const seq = ++this.playSeq;
    if (!isLiveConfigured(this.config)) {
      this.livePlayError = '当前版本尚未启用直播拉流服务';
      return;
    }

    const player = this.livePlayer ?? new AliRtsWebLivePlayer();
    this.livePlayer = player;
    player.setVolume(this.profile.liveVolume);
    player.setMuted(this.liveMuted);
    this.livePlayError = null;

    const url = buildRtsPlayUrl({
      playDomain: this.config.livePlayDomain,
      appName: this.config.liveAppName,
      streamName,
      authKey: this.config.liveAuthKey,
    });

    try {
      await player.play(url, videoEl);
    } catch {
      if (this.playSeq === seq && this.watchingStream === streamName) {
        this.livePlayError = '画面连接中，请确认主播已在 OBS 开始推流';
      }
    }
  }

  private pushDanmaku(item: ChatItem): void {
    // 全屏弹幕层严格过滤非文字消息，仅消费 type === 'text'
    if (!isTextChat(item)) return;
    if (!this.fullscreenStage || !this.danmakuEnabled) return;

    const entry: DanmakuEntry = {
      key: `${item.id}_${Math.random().toString(36).slice(2, 6)}`,
      item,
      topPercent: 12 + Math.floor(Math.random() * 58),
      durationSec: 6.5 + Math.random() * 2.5,
    };
    this.danmakuEntries = [...this.danmakuEntries.slice(-24), entry];
    setTimeout(() => {
      this.danmakuEntries = this.danmakuEntries.filter((e) => e.key !== entry.key);
    }, Math.ceil((entry.durationSec + 0.5) * 1000));
  }

  private appendUniqueMessages(incoming: ChatItem[]): void {
    if (incoming.length === 0) return;
    const seen = new Set(this.messages.map((m) => m.id));
    let added = false;
    const merged = [...this.messages];
    for (const item of incoming) {
      if (!seen.has(item.id)) {
        seen.add(item.id);
        merged.push(item);
        added = true;
      }
    }
    if (!added) return;
    merged.sort((a, b) => a.ts - b.ts);
    this.messages = merged;
  }

  private reconcileWatchingHost(): void {
    if (!this.watchingStream) return;
    if (this.watchingStream === this.profile.uid) {
      if (!this.isBroadcastingLive) {
        this.stopWatching();
      }
      return;
    }
    const host = this.peers.find((p) => p.liveStream === this.watchingStream);
    if (!host) {
      this.stopWatching();
      this.showToast('主播已结束直播');
    } else if (host.name !== this.watchingHostName) {
      this.watchingHostName = host.name;
    }
  }

  async enterRoom(roomCode: string): Promise<void> {
    const cleanRoom = roomCode.trim();
    if (!cleanRoom) return;

    if (this.currentRoomCode !== null || this.rtc !== null || this.sync !== null) {
      await this.leaveRoom();
    }

    const sessionSeq = ++this.roomSessionSeq;
    const cleanName = this.profile.nickname.trim() || '好友';
    if (cleanName !== this.profile.nickname) {
      this.updateProfile({ nickname: cleanName });
    }

    this.joinedAtMs = Date.now();
    this.currentRoomCode = cleanRoom;
    this.micEnabled = this.profile.joinMicEnabled;
    this.deafened = false;
    this.isBroadcastingLive = false;
    this.peers = [];
    const loadedMessages = await this.messageStore.loadRoomMessages(cleanRoom);
    if (this.roomSessionSeq !== sessionSeq) return;
    this.messages = loadedMessages;

    const engine: RtcVoiceEngine = isArtcConfigured(this.config)
      ? new AliRtcWebVoiceEngine()
      : new NoOpRtcVoiceEngine();
    this.rtc = engine;

    const sender = new DataChannelSender(this.codec, (bytes) =>
      engine.sendDataChannelMessage(bytes),
    );
    sender.start();
    this.sender = sender;

    const sync = new RoomSyncEngine(this.profile.uid, sender, this.codec, {
      getSelfPresence: () => ({
        name: this.profile.nickname.trim() || '好友',
        avatar: this.profile.avatarId,
        joinedAt: this.joinedAtMs,
        liveStream: this.isBroadcastingLive ? this.profile.uid : null,
      }),
      queryLocalHistory: (sinceTs, limit) =>
        this.messageStore.queryRecent(cleanRoom, sinceTs, limit),
      getLatestLocalTs: () => this.messageStore.getLatestTimestamp(cleanRoom),
      onIncomingChat: async (item) => {
        if (this.roomSessionSeq !== sessionSeq) return;
        await this.messageStore.saveMessages(cleanRoom, [item]);
        if (this.roomSessionSeq !== sessionSeq) return;
        this.appendUniqueMessages([item]);
        this.pushDanmaku(item);
      },
      onSyncedMessages: async (items) => {
        if (this.roomSessionSeq !== sessionSeq) return;
        await this.messageStore.saveMessages(cleanRoom, items);
        if (this.roomSessionSeq !== sessionSeq) return;
        this.appendUniqueMessages(items);
      },
      onPeersChanged: (nextPeers) => {
        if (this.roomSessionSeq !== sessionSeq) return;
        this.peers = nextPeers;
        this.reconcileWatchingHost();
      },
    });
    this.sync = sync;

    const buildFreshToken = () =>
      isArtcConfigured(this.config)
        ? buildArtcBase64Token({
            appId: this.config.artcAppId,
            appKey: this.config.artcAppKey,
            channelId: cleanRoom,
            userId: this.profile.uid,
          })
        : Promise.resolve('local-preview-token');

    const token = await buildFreshToken();
    if (this.roomSessionSeq !== sessionSeq) {
      await engine.release();
      return;
    }

    this.micReady = true;
    this.micErrorMessage = null;
    void setAudioOutputDevice(this.profile.outputDeviceId);

    await engine.joinRoom({
      base64Token: token,
      refreshToken: buildFreshToken,
      displayName: cleanName,
      initialMicEnabled: this.profile.joinMicEnabled,
      initialVoiceVolume: this.profile.voiceVolume,
      initialMicDeviceId: this.profile.inputDeviceId,
      listener: {
        onJoinResult: (success, msg) => {
          if (this.roomSessionSeq !== sessionSeq) return;
          if (success) {
            sync.start();
            void this.refreshAudioDevices();
          } else {
            this.showToast(msg || '进入房间失败');
          }
        },
        onConnectionStateChanged: (state, msg) => {
          if (this.roomSessionSeq !== sessionSeq) return;
          if (msg) {
            this.showToast(msg);
          }
          if (state === 'reconnected') {
            sync.start();
          }
        },
        onMicStateChanged: (ready, msg) => {
          if (this.roomSessionSeq !== sessionSeq) return;
          this.micReady = ready;
          this.micErrorMessage = ready ? null : (msg || null);
          if (ready) {
            void this.refreshAudioDevices();
          }
        },
        onRemoteUserOffline: (uid) => {
          if (this.roomSessionSeq !== sessionSeq) return;
          sync.onRemoteUserOffline(uid);
        },
        onDataChannelMessage: (_uid, bytes) => {
          if (this.roomSessionSeq !== sessionSeq) return;
          void sync.onRawPacket(bytes);
        },
        onSpeakingUsersChanged: (uids, local) => {
          if (this.roomSessionSeq !== sessionSeq) return;
          this.speakingUids = uids;
          this.localSpeaking = local;
        },
      },
    });
    if (this.roomSessionSeq !== sessionSeq) {
      await engine.release();
    }
  }

  stopWatching(): void {
    this.playSeq++;
    this.livePlayer?.stop();
    this.watchingStream = null;
    this.watchingHostName = '';
    this.livePlayError = null;
    this.fullscreenStage = false;
  }

  async leaveRoom(): Promise<void> {
    this.roomSessionSeq++;
    this.uploadAbortController?.abort();
    this.stopWatching();
    this.sync?.stop();
    this.sync = null;
    this.sender?.stop();
    this.sender = null;

    const rtc = this.rtc;
    this.rtc = null;
    if (rtc) {
      await rtc.release();
    }

    this.currentRoomCode = null;
    this.peers = [];
    this.speakingUids = new Set();
    this.localSpeaking = false;
    this.isBroadcastingLive = false;
    this.messages = [];
    this.danmakuEntries = [];
    this.micReady = true;
    this.micErrorMessage = null;
  }

  dispose(): void {
    this.roomSessionSeq++;
    if (typeof navigator !== 'undefined' && navigator.mediaDevices?.removeEventListener) {
      navigator.mediaDevices.removeEventListener('devicechange', this.onMediaDevicesChanged);
    }
    this.uploadAbortController?.abort();
    this.sync?.stop();
    this.sender?.stop();
    this.livePlayer?.release();
    void this.rtc?.release();
  }

  async refreshAudioDevices(): Promise<void> {
    if (typeof window !== 'undefined' && window.guaDesktop?.getMicPermissionStatus) {
      try {
        this.micPermissionStatus = await window.guaDesktop.getMicPermissionStatus();
      } catch {
        // ignore IPC error
      }
    }

    if (typeof navigator === 'undefined' || !navigator.mediaDevices?.enumerateDevices) {
      return;
    }

    try {
      const devices = await navigator.mediaDevices.enumerateDevices();
      const mics: AudioDeviceOption[] = [];
      const spks: AudioDeviceOption[] = [];
      const seenMic = new Set<string>();
      const seenSpk = new Set<string>();

      for (const d of devices) {
        if (!d.deviceId || d.deviceId === 'default' || d.deviceId === 'communications') {
          continue;
        }
        if (d.kind === 'audioinput' && !seenMic.has(d.deviceId)) {
          seenMic.add(d.deviceId);
          mics.push({
            deviceId: d.deviceId,
            label: d.label.trim() || `麦克风 ${mics.length + 1}`,
          });
        } else if (d.kind === 'audiooutput' && !seenSpk.has(d.deviceId)) {
          seenSpk.add(d.deviceId);
          spks.push({
            deviceId: d.deviceId,
            label: d.label.trim() || `扬声器 ${spks.length + 1}`,
          });
        }
      }

      this.microphones = mics;
      this.speakers = spks;

      if (this.profile.inputDeviceId && !seenMic.has(this.profile.inputDeviceId)) {
        this.updateProfile({ inputDeviceId: '' });
      }
      if (this.profile.outputDeviceId && !seenSpk.has(this.profile.outputDeviceId)) {
        this.updateProfile({ outputDeviceId: '' });
        void setAudioOutputDevice('');
      }
    } catch {
      // ignore enumerateDevices errors
    }
  }

  async selectMicrophone(deviceId: string): Promise<void> {
    const cleanId = deviceId || '';
    this.updateProfile({ inputDeviceId: cleanId });
    if (!this.rtc) {
      this.showToast('已更新麦克风设备');
      return;
    }
    const ok = await this.rtc.switchMicrophone(cleanId);
    if (ok) {
      this.micReady = true;
      this.micErrorMessage = null;
      await this.refreshAudioDevices();
      this.showToast('已切换麦克风');
    } else {
      this.showToast('切换麦克风失败，请检查设备或权限');
    }
  }

  async selectSpeaker(deviceId: string): Promise<void> {
    const cleanId = deviceId || '';
    this.updateProfile({ outputDeviceId: cleanId });
    await setAudioOutputDevice(cleanId);
    this.showToast('已切换输出设备');
  }

  async retryMicrophone(): Promise<void> {
    if (!this.rtc) return;
    const ok = await this.rtc.retryMicCapture();
    await this.refreshAudioDevices();
    if (ok) {
      this.micReady = true;
      this.micErrorMessage = null;
      this.showToast('麦克风已恢复');
    } else {
      this.showToast('仍无法访问麦克风，请检查系统权限');
    }
  }

  async openMicPrivacySettings(): Promise<void> {
    try {
      await window.guaDesktop?.openMicPrivacySettings();
    } catch {
      // ignore
    }
  }

  async testSpeaker(): Promise<void> {
    try {
      await playSpeakerTestTone(this.profile.outputDeviceId);
    } catch {
      this.showToast('测试声音播放失败');
    }
  }

  async getLocalAudioTrack(): Promise<MediaStreamTrack | null> {
    return (await this.rtc?.getLocalAudioTrack()) ?? null;
  }

  toggleMic(): void {
    this.micEnabled = !this.micEnabled;
    this.rtc?.setMicMuted(!this.micEnabled);
    this.showToast(this.micEnabled ? '已开麦' : '已闭麦');
  }

  toggleDeafen(): void {
    this.deafened = !this.deafened;
    this.rtc?.setDeafened(this.deafened);
    this.showToast(this.deafened ? '已闭耳' : '已恢复语音');
  }

  setLiveVolume(vol: number): void {
    const clamped = Math.max(0, Math.min(1, vol));
    this.updateProfile({ liveVolume: clamped });
    this.livePlayer?.setVolume(clamped);
  }

  setVoiceVolume(vol: number): void {
    const clamped = Math.max(0, Math.min(100, Math.round(vol)));
    this.updateProfile({ voiceVolume: clamped });
    this.rtc?.setPlayoutVolume(clamped);
  }

  toggleLiveMute(): void {
    this.liveMuted = !this.liveMuted;
    this.livePlayer?.setMuted(this.liveMuted);
  }

  toggleFullscreen(): void {
    this.fullscreenStage = !this.fullscreenStage;
  }

  toggleDanmaku(): void {
    this.danmakuEnabled = !this.danmakuEnabled;
  }

  toggleBroadcast(): void {
    this.isBroadcastingLive = !this.isBroadcastingLive;
    this.reconcileWatchingHost();
    this.showToast(
      this.isBroadcastingLive ? '已标记开播，好友可点击你的头像观看' : '已结束直播',
    );
  }

  watchMember(member: VoiceMemberUi): void {
    if (!member.liveStream) {
      this.showToast(`${member.name} 正在语音中`);
      return;
    }
    const switched = this.watchingStream !== member.liveStream;
    this.watchingStream = member.liveStream;
    this.watchingHostName = member.name;
    this.livePlayError = null;
    if (switched && this.videoEl) {
      void this.startLivePlayback(member.liveStream, this.videoEl);
    }
  }

  async sendTextMessage(text: string): Promise<boolean> {
    const room = this.currentRoomCode;
    if (!room) return false;

    const validation = validateTextMessage(text);
    if (!validation.ok) {
      if (validation.reason === 'too_long') {
        this.showToast('消息过长，请精简后发送');
      }
      return false;
    }

    const now = Date.now();
    const id = generateMessageId();
    const senderName = this.profile.nickname.trim() || '好友';
    const item: ChatItem = {
      id,
      uid: this.profile.uid,
      ts: now,
      name: senderName,
      avatar: this.profile.avatarId,
      type: ChatTypes.TEXT,
      body: { text },
    };

    const packet: DcPacket<ChatData> = {
      v: PROTOCOL_VERSION,
      k: PacketKinds.CHAT,
      uid: this.profile.uid,
      ts: now,
      d: {
        id,
        name: senderName,
        avatar: this.profile.avatarId,
        type: ChatTypes.TEXT,
        body: { text },
      },
    };

    const queued = this.sender?.enqueue(packet, SendPriority.HIGH) ?? false;
    if (!queued) {
      this.showToast('消息过长，请精简后发送');
      return false;
    }

    await this.messageStore.saveMessages(room, [item]);
    this.appendUniqueMessages([item]);
    this.pushDanmaku(item);
    return true;
  }

  cancelUpload(): void {
    this.uploadAbortController?.abort();
  }

  private fitFileBodyToPacketLimit(
    body: FileBody,
    id: string,
    senderName: string,
    ts: number,
  ): FileBody {
    const buildProbe = (candidateBody: FileBody): DcPacket<ChatData> => ({
      v: PROTOCOL_VERSION,
      k: PacketKinds.CHAT,
      uid: this.profile.uid,
      ts,
      d: {
        id,
        name: senderName,
        avatar: this.profile.avatarId,
        type: ChatTypes.FILE,
        body: candidateBody,
      },
    });
    const fullBytes = this.codec.encode(buildProbe(body)).length;
    if (fullBytes <= MAX_PACKET_UTF8_BYTES) return body;

    const dotIdx = body.fileName.lastIndexOf('.');
    const ext = dotIdx > 0 && body.fileName.length - dotIdx <= 12 ? body.fileName.slice(dotIdx) : '';
    const emptyBytes = this.codec.encode(buildProbe({ ...body, fileName: ext })).length;
    const availBytes = Math.max(0, MAX_PACKET_UTF8_BYTES - emptyBytes - 3);
    const stem = dotIdx > 0 && ext ? body.fileName.slice(0, dotIdx) : body.fileName;
    const shortName = availBytes > 0 ? `${trimToUtf8Bytes(stem, availBytes)}${ext}` : trimToUtf8Bytes(body.fileName, 48);
    return { ...body, fileName: shortName || 'file' };
  }

  async sendFile(file: File): Promise<void> {
    const room = this.currentRoomCode;
    if (!room) return;
    if (this.uploadingFile) {
      this.showToast('当前有文件正在上传，请稍候或先取消');
      return;
    }

    const sessionSeq = this.roomSessionSeq;
    const controller = new AbortController();
    this.uploadAbortController = controller;
    this.uploadingFile = true;
    this.uploadProgress = {
      fileName: file.name,
      uploadedBytes: 0,
      totalBytes: file.size,
      percent: 0,
      resumed: false,
    };

    try {
      const uploadedBody = await uploadFileToOss(this.config, file, {
        signal: controller.signal,
        onProgress: (progress) => {
          this.uploadProgress = progress;
        },
      });
      if (this.roomSessionSeq !== sessionSeq || this.currentRoomCode !== room) {
        return;
      }

      const now = Date.now();
      const id = generateMessageId();
      const senderName = this.profile.nickname.trim() || '好友';
      const body = this.fitFileBodyToPacketLimit(uploadedBody, id, senderName, now);
      const item: ChatItem = {
        id,
        uid: this.profile.uid,
        ts: now,
        name: senderName,
        avatar: this.profile.avatarId,
        type: ChatTypes.FILE,
        body,
      };
      const packet: DcPacket<ChatData> = {
        v: PROTOCOL_VERSION,
        k: PacketKinds.CHAT,
        uid: this.profile.uid,
        ts: now,
        d: {
          id,
          name: senderName,
          avatar: this.profile.avatarId,
          type: ChatTypes.FILE,
          body,
        },
      };
      const queued = this.sender?.enqueue(packet, SendPriority.HIGH) ?? false;
      if (!queued) {
        this.showToast('文件信息过长，未能发送到房间');
        return;
      }
      await this.messageStore.saveMessages(room, [item]);
      if (this.roomSessionSeq === sessionSeq) {
        this.appendUniqueMessages([item]);
      }
    } catch (err) {
      if (err instanceof DOMException && err.name === 'AbortError') {
        if (this.roomSessionSeq === sessionSeq) {
          this.showToast('已取消上传');
        }
      } else if (this.roomSessionSeq === sessionSeq) {
        this.showToast(err instanceof Error ? err.message : '文件发送失败');
      }
    } finally {
      if (this.uploadAbortController === controller) {
        this.uploadAbortController = null;
        this.uploadingFile = false;
        this.uploadProgress = null;
      }
    }
  }
}
