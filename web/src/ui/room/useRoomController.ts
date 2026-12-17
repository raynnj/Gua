import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  isArtcConfigured,
  isLiveConfigured,
  loadCloudConfig,
} from '../../config/cloudConfig';
import { uploadFileToOss } from '../../core/media/ossUploader';
import { DataChannelSender, SendPriority } from '../../core/protocol/dataChannelSender';
import { validateTextMessage } from '../../core/protocol/messageValidator';
import {
  ChatData,
  ChatItem,
  ChatTypes,
  DcPacket,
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
  AliRtcWebVoiceEngine,
  NoOpRtcVoiceEngine,
  RtcVoiceEngine,
} from '../../rtc/rtcVoiceEngine';
import { DanmakuEntry } from '../components/LiveStage';
import { VoiceMemberUi } from '../components/FloatingVoiceRail';

function generateMessageId(): string {
  const tsPart = Date.now().toString(36).toUpperCase().padStart(9, '0');
  const randBytes = new Uint8Array(5);
  globalThis.crypto.getRandomValues(randBytes);
  const randPart = Array.from(randBytes, (b) => b.toString(16).padStart(2, '0'))
    .join('')
    .toUpperCase();
  return `${tsPart}${randPart}`;
}

export function useRoomController() {
  const config = useMemo(() => loadCloudConfig(), []);
  const codec = useMemo(() => new JsonPacketCodec(), []);
  const messageStore = useMemo(() => new IndexedDbMessageStore(), []);

  const [profile, setProfile] = useState<UserProfile>(() => loadUserProfile());
  const [currentRoomCode, setCurrentRoomCode] = useState<string | null>(null);
  const [micEnabled, setMicEnabled] = useState(true);
  const [deafened, setDeafened] = useState(false);
  const [localSpeaking, setLocalSpeaking] = useState(false);
  const [speakingUids, setSpeakingUids] = useState<Set<string>>(new Set());
  const [peers, setPeers] = useState<PeerPresence[]>([]);
  const [messages, setMessages] = useState<ChatItem[]>([]);
  const [isBroadcastingLive, setIsBroadcastingLive] = useState(false);
  const [watchingStream, setWatchingStream] = useState<string | null>(null);
  const [watchingHostName, setWatchingHostName] = useState('');
  const [livePlayError, setLivePlayError] = useState<string | null>(null);
  const [liveMuted, setLiveMuted] = useState(false);
  const [fullscreenStage, setFullscreenStage] = useState(false);
  const [danmakuEnabled, setDanmakuEnabled] = useState(true);
  const [danmakuEntries, setDanmakuEntries] = useState<DanmakuEntry[]>([]);
  const [uploadingFile, setUploadingFile] = useState(false);
  const [toast, setToast] = useState<string | null>(null);

  const videoRef = useRef<HTMLVideoElement | null>(null);
  const rtcRef = useRef<RtcVoiceEngine | null>(null);
  const senderRef = useRef<DataChannelSender | null>(null);
  const syncRef = useRef<RoomSyncEngine | null>(null);
  const livePlayerRef = useRef<AliRtsWebLivePlayer | null>(null);
  const joinedAtRef = useRef<number>(0);
  const toastTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  // 最新可变状态给定时回调读取，避免闭包陈旧
  const profileRef = useRef(profile);
  profileRef.current = profile;
  const broadcastingRef = useRef(isBroadcastingLive);
  broadcastingRef.current = isBroadcastingLive;
  const roomRef = useRef(currentRoomCode);
  roomRef.current = currentRoomCode;
  const fullscreenRef = useRef(fullscreenStage);
  fullscreenRef.current = fullscreenStage;
  const danmakuOnRef = useRef(danmakuEnabled);
  danmakuOnRef.current = danmakuEnabled;

  const showToast = useCallback((msg: string) => {
    setToast(msg);
    if (toastTimerRef.current) clearTimeout(toastTimerRef.current);
    toastTimerRef.current = setTimeout(() => setToast(null), 2400);
  }, []);

  const updateProfile = useCallback((patch: Partial<UserProfile>) => {
    setProfile((prev) => {
      const next = { ...prev, ...patch };
      saveUserProfile(next);
      return next;
    });
  }, []);

  const pushDanmaku = useCallback((item: ChatItem) => {
    // 全屏弹幕层严格过滤非文字消息
    if (!isTextChat(item)) return;
    if (!fullscreenRef.current || !danmakuOnRef.current) return;

    const entry: DanmakuEntry = {
      key: `${item.id}_${Math.random().toString(36).slice(2, 6)}`,
      item,
      topPercent: 12 + Math.floor(Math.random() * 58),
      durationSec: 6.5 + Math.random() * 2.5,
    };
    setDanmakuEntries((prev) => [...prev.slice(-24), entry]);
    setTimeout(() => {
      setDanmakuEntries((prev) => prev.filter((e) => e.key !== entry.key));
    }, Math.ceil((entry.durationSec + 0.5) * 1000));
  }, []);

  const appendUniqueMessages = useCallback((incoming: ChatItem[]) => {
    if (incoming.length === 0) return;
    setMessages((prev) => {
      const seen = new Set(prev.map((m) => m.id));
      let added = false;
      const merged = [...prev];
      for (const item of incoming) {
        if (!seen.has(item.id)) {
          seen.add(item.id);
          merged.push(item);
          added = true;
        }
      }
      if (!added) return prev;
      merged.sort((a, b) => a.ts - b.ts);
      return merged;
    });
  }, []);

  const stopWatching = useCallback(() => {
    livePlayerRef.current?.stop();
    setWatchingStream(null);
    setWatchingHostName('');
    setLivePlayError(null);
    setFullscreenStage(false);
  }, []);

  const leaveRoom = useCallback(async () => {
    stopWatching();
    syncRef.current?.stop();
    syncRef.current = null;
    senderRef.current?.stop();
    senderRef.current = null;

    const rtc = rtcRef.current;
    rtcRef.current = null;
    if (rtc) {
      await rtc.leaveRoom();
    }

    setCurrentRoomCode(null);
    setPeers([]);
    setSpeakingUids(new Set());
    setLocalSpeaking(false);
    setIsBroadcastingLive(false);
    setMessages([]);
    setDanmakuEntries([]);
  }, [stopWatching]);

  const enterRoom = useCallback(
    async (roomCode: string) => {
      const cleanRoom = roomCode.trim();
      if (!cleanRoom) return;

      const curProfile = profileRef.current;
      const cleanName = curProfile.nickname.trim() || '好友';
      if (cleanName !== curProfile.nickname) {
        updateProfile({ nickname: cleanName });
      }

      joinedAtRef.current = Date.now();
      setCurrentRoomCode(cleanRoom);
      setMicEnabled(curProfile.joinMicEnabled);
      setDeafened(false);
      setIsBroadcastingLive(false);
      setPeers([]);

      const existing = await messageStore.loadRoomMessages(cleanRoom);
      setMessages(existing);

      const engine: RtcVoiceEngine = isArtcConfigured(config)
        ? new AliRtcWebVoiceEngine()
        : new NoOpRtcVoiceEngine();
      rtcRef.current = engine;

      const sender = new DataChannelSender(codec, (bytes) =>
        engine.sendDataChannelMessage(bytes),
      );
      sender.start();
      senderRef.current = sender;

      const sync = new RoomSyncEngine(curProfile.uid, sender, codec, {
        getSelfPresence: () => ({
          name: profileRef.current.nickname.trim() || '好友',
          avatar: profileRef.current.avatarId,
          joinedAt: joinedAtRef.current,
          liveStream: broadcastingRef.current ? profileRef.current.uid : null,
        }),
        queryLocalHistory: (sinceTs, limit) =>
          messageStore.queryRecent(cleanRoom, sinceTs, limit),
        getLatestLocalTs: () => messageStore.getLatestTimestamp(cleanRoom),
        onIncomingChat: async (item) => {
          await messageStore.saveMessages(cleanRoom, [item]);
          appendUniqueMessages([item]);
          pushDanmaku(item);
        },
        onSyncedMessages: async (items) => {
          await messageStore.saveMessages(cleanRoom, items);
          appendUniqueMessages(items);
        },
        onPeersChanged: (nextPeers) => {
          setPeers(nextPeers);
        },
      });
      syncRef.current = sync;

      const token = isArtcConfigured(config)
        ? await buildArtcBase64Token({
            appId: config.artcAppId,
            appKey: config.artcAppKey,
            channelId: cleanRoom,
            userId: curProfile.uid,
          })
        : 'local-preview-token';

      await engine.joinRoom({
        base64Token: token,
        displayName: cleanName,
        initialMicEnabled: curProfile.joinMicEnabled,
        initialVoiceVolume: curProfile.voiceVolume,
        listener: {
          onJoinResult: (success, msg) => {
            if (success) {
              sync.start();
            } else {
              showToast(msg || '进入房间失败');
            }
          },
          onRemoteUserOffline: (uid) => {
            sync.onRemoteUserOffline(uid);
          },
          onDataChannelMessage: (_uid, bytes) => {
            void sync.onRawPacket(bytes);
          },
          onSpeakingUsersChanged: (uids, local) => {
            setSpeakingUids(uids);
            setLocalSpeaking(local);
          },
        },
      });
    },
    [appendUniqueMessages, codec, config, messageStore, pushDanmaku, showToast, updateProfile],
  );

  // 关闭标签页、桌面端窗口或组件卸载时彻底退房，避免后台空跑计费
  useEffect(() => {
    const handleBeforeUnload = () => {
      syncRef.current?.stop();
      senderRef.current?.stop();
      livePlayerRef.current?.release();
      void rtcRef.current?.release();
    };
    window.addEventListener('beforeunload', handleBeforeUnload);

    const disposeDesktopClose = window.guaDesktop?.onPrepareClose(() => {
      void leaveRoom().finally(() => {
        window.guaDesktop?.confirmClose();
      });
    });

    return () => {
      window.removeEventListener('beforeunload', handleBeforeUnload);
      disposeDesktopClose?.();
      handleBeforeUnload();
    };
  }, [leaveRoom]);

  // 监测正在观看的主播下播时自动关闭画面
  useEffect(() => {
    if (!watchingStream) return;
    if (watchingStream === profile.uid) {
      if (!isBroadcastingLive) {
        stopWatching();
      }
      return;
    }
    const peer = peers.find((p) => p.liveStream === watchingStream);
    if (!peer) {
      stopWatching();
      showToast('主播已结束直播');
    } else if (peer.name !== watchingHostName) {
      setWatchingHostName(peer.name);
    }
  }, [isBroadcastingLive, peers, profile.uid, showToast, stopWatching, watchingHostName, watchingStream]);

  // 绑定直播拉流到 <video> 元素
  useEffect(() => {
    if (!watchingStream) return;
    const videoEl = videoRef.current;
    if (!videoEl) return;

    if (!isLiveConfigured(config)) {
      setLivePlayError('当前版本尚未启用直播拉流服务');
      return;
    }

    const player = livePlayerRef.current ?? new AliRtsWebLivePlayer();
    livePlayerRef.current = player;
    player.setVolume(profileRef.current.liveVolume);
    player.setMuted(liveMuted);
    setLivePlayError(null);

    const url = buildRtsPlayUrl({
      playDomain: config.livePlayDomain,
      appName: config.liveAppName,
      streamName: watchingStream,
      authKey: config.liveAuthKey,
    });

    let cancelled = false;
    player.play(url, videoEl).catch(() => {
      if (!cancelled) {
        setLivePlayError('画面连接中，请确认主播已在 OBS 开始推流');
      }
    });

    return () => {
      cancelled = true;
      player.stop();
    };
  }, [config, liveMuted, watchingStream]);

  const toggleMic = useCallback(() => {
    setMicEnabled((prev) => {
      const next = !prev;
      rtcRef.current?.setMicMuted(!next);
      showToast(next ? '已开麦' : '已闭麦');
      return next;
    });
  }, [showToast]);

  const toggleDeafen = useCallback(() => {
    setDeafened((prev) => {
      const next = !prev;
      rtcRef.current?.setDeafened(next);
      showToast(next ? '已闭耳' : '已恢复语音');
      return next;
    });
  }, [showToast]);

  const setLiveVolume = useCallback(
    (vol: number) => {
      const clamped = Math.max(0, Math.min(1, vol));
      updateProfile({ liveVolume: clamped });
      livePlayerRef.current?.setVolume(clamped);
    },
    [updateProfile],
  );

  const setVoiceVolume = useCallback(
    (vol: number) => {
      const clamped = Math.max(0, Math.min(100, Math.round(vol)));
      updateProfile({ voiceVolume: clamped });
      rtcRef.current?.setPlayoutVolume(clamped);
    },
    [updateProfile],
  );

  const toggleLiveMute = useCallback(() => {
    setLiveMuted((prev) => {
      const next = !prev;
      livePlayerRef.current?.setMuted(next);
      return next;
    });
  }, []);

  const sendTextMessage = useCallback(
    async (text: string): Promise<boolean> => {
      const room = roomRef.current;
      if (!room) return false;

      const validation = validateTextMessage(text);
      if (!validation.ok) {
        if (validation.reason === 'too_long') {
          showToast('消息过长，请精简后发送');
        }
        return false;
      }

      const cur = profileRef.current;
      const now = Date.now();
      const id = generateMessageId();
      const item: ChatItem = {
        id,
        uid: cur.uid,
        ts: now,
        name: cur.nickname.trim() || '好友',
        avatar: cur.avatarId,
        type: ChatTypes.TEXT,
        body: { text },
      };

      const packet: DcPacket<ChatData> = {
        v: PROTOCOL_VERSION,
        k: PacketKinds.CHAT,
        uid: cur.uid,
        ts: now,
        d: {
          id,
          name: item.name,
          avatar: item.avatar,
          type: ChatTypes.TEXT,
          body: { text },
        },
      };

      const queued = senderRef.current?.enqueue(packet, SendPriority.HIGH) ?? false;
      if (!queued) {
        showToast('消息体积超出限制');
        return false;
      }

      await messageStore.saveMessages(room, [item]);
      appendUniqueMessages([item]);
      pushDanmaku(item);
      return true;
    },
    [appendUniqueMessages, messageStore, pushDanmaku, showToast],
  );

  const sendFile = useCallback(
    async (file: File) => {
      const room = roomRef.current;
      if (!room) return;
      setUploadingFile(true);
      try {
        const body = await uploadFileToOss(config, file);
        const cur = profileRef.current;
        const now = Date.now();
        const id = generateMessageId();
        const item: ChatItem = {
          id,
          uid: cur.uid,
          ts: now,
          name: cur.nickname.trim() || '好友',
          avatar: cur.avatarId,
          type: ChatTypes.FILE,
          body,
        };
        const packet: DcPacket<ChatData> = {
          v: PROTOCOL_VERSION,
          k: PacketKinds.CHAT,
          uid: cur.uid,
          ts: now,
          d: {
            id,
            name: item.name,
            avatar: item.avatar,
            type: ChatTypes.FILE,
            body,
          },
        };
        senderRef.current?.enqueue(packet, SendPriority.HIGH);
        await messageStore.saveMessages(room, [item]);
        appendUniqueMessages([item]);
      } catch (err) {
        showToast(err instanceof Error ? err.message : '文件发送失败');
      } finally {
        setUploadingFile(false);
      }
    },
    [appendUniqueMessages, config, messageStore, showToast],
  );

  const whipPushUrl = useMemo(() => {
    if (!isLiveConfigured(config)) return null;
    return buildWhipPushUrl({
      pushDomain: config.livePushDomain,
      appName: config.liveAppName,
      streamName: profile.uid,
      authKey: config.liveAuthKey,
    });
  }, [config, profile.uid]);

  const toggleBroadcast = useCallback(() => {
    setIsBroadcastingLive((prev) => {
      const next = !prev;
      showToast(next ? '已标记开播，好友可点击你的头像观看' : '已结束直播');
      return next;
    });
  }, [showToast]);

  const watchMember = useCallback(
    (member: VoiceMemberUi) => {
      if (!member.liveStream) {
        showToast(`${member.name} 正在语音中`);
        return;
      }
      setWatchingStream(member.liveStream);
      setWatchingHostName(member.name);
      setLivePlayError(null);
    },
    [showToast],
  );

  const members: VoiceMemberUi[] = useMemo(() => {
    const me: VoiceMemberUi = {
      uid: profile.uid,
      name: profile.nickname.trim() || '好友',
      avatarId: profile.avatarId,
      isMe: true,
      isSpeaking: localSpeaking && micEnabled,
      liveStream: isBroadcastingLive ? profile.uid : null,
    };
    const remote: VoiceMemberUi[] = peers.map((p) => ({
      uid: p.uid,
      name: p.name,
      avatarId: p.avatar,
      isMe: false,
      isSpeaking: speakingUids.has(p.uid),
      liveStream: p.liveStream,
    }));
    return [me, ...remote];
  }, [isBroadcastingLive, localSpeaking, micEnabled, peers, profile, speakingUids]);

  return {
    profile,
    currentRoomCode,
    micEnabled,
    deafened,
    members,
    messages,
    isBroadcastingLive,
    watchingStream,
    watchingHostName,
    livePlayError,
    liveMuted,
    fullscreenStage,
    danmakuEnabled,
    danmakuEntries,
    whipPushUrl,
    uploadingFile,
    toast,
    videoRef,
    updateProfile,
    enterRoom,
    leaveRoom,
    toggleMic,
    toggleDeafen,
    setLiveVolume,
    setVoiceVolume,
    toggleLiveMute,
    setFullscreenStage,
    toggleDanmaku: () => setDanmakuEnabled((p) => !p),
    sendTextMessage,
    sendFile,
    toggleBroadcast,
    watchMember,
    stopWatching,
  };
}
