import { DataChannelSender, SendPriority } from './dataChannelSender';
import { MAX_SYNC_BATCH_UTF8_BYTES } from './messageValidator';
import {
  ChatData,
  ChatItem,
  DcPacket,
  MAX_AVATAR_ID,
  PROTOCOL_VERSION,
  PacketCodec,
  PacketKinds,
  PresenceData,
  SyncReqData,
  SyncResData,
} from './protocolModels';

export interface PeerPresence {
  uid: string;
  name: string;
  avatar: number;
  joinedAt: number;
  liveStream: string | null;
  lastSeenAt: number;
}

export interface RoomSyncCallbacks {
  getSelfPresence: () => PresenceData;
  queryLocalHistory: (sinceTs: number, limit: number) => Promise<ChatItem[]>;
  getLatestLocalTs: () => Promise<number | null>;
  onIncomingChat: (item: ChatItem) => Promise<void> | void;
  onSyncedMessages: (items: ChatItem[]) => Promise<void> | void;
  onPeersChanged: (peers: PeerPresence[]) => void;
}

const PRESENCE_INTERVAL_MS = 3000;
const PEER_TIMEOUT_MS = 10_000;
const SYNC_INITIAL_DELAY_MS = 3500;
const SYNC_TIMEOUT_MS = 3000;
const SYNC_MAX_RETRIES = 2;
const SYNC_WINDOW_MS = 10 * 60 * 1000;
const SYNC_CLOCK_SKEW_MS = 30 * 1000;
const SYNC_MAX_ITEMS = 100;
const SYNC_LOW_INTERVAL_MS = 50;

/**
 * 端对端在线状态与历史同步引擎（严格对齐 specs/protocol.md）：
 * - 单一 3 秒定时心跳（不做额外事件补发）
 * - 超 10 秒无心跳或收到离线回调即清理在线与直播状态
 * - 进房 3.5 秒后选择 joinedAt 最早（相同取 uid 字典序最小）的 1 位好友请求历史
 * - 3 秒无响应顺延次久好友（最多重试 2 次）
 * - 仅被点名的 targetUid 分批（<= 880B、>= 50ms、LOW 优先级）应答
 */
export class RoomSyncEngine {
  private readonly peers = new Map<string, PeerPresence>();
  private presenceTimer: ReturnType<typeof setInterval> | null = null;
  private pruneTimer: ReturnType<typeof setInterval> | null = null;
  private syncStartTimer: ReturnType<typeof setTimeout> | null = null;
  private syncRetryTimer: ReturnType<typeof setTimeout> | null = null;

  private activeSyncReqId: string | null = null;
  private syncResponded = false;
  private triedTargets = new Set<string>();
  private retryCount = 0;
  private stopped = false;

  constructor(
    private readonly myUid: string,
    private readonly sender: DataChannelSender,
    private readonly codec: PacketCodec,
    private readonly callbacks: RoomSyncCallbacks,
    private readonly nowProvider: () => number = () => Date.now(),
  ) {}

  start(): void {
    this.stop();
    this.stopped = false;
    this.sendPresenceHeartbeat();
    this.presenceTimer = setInterval(() => {
      this.sendPresenceHeartbeat();
    }, PRESENCE_INTERVAL_MS);

    this.pruneTimer = setInterval(() => {
      this.pruneExpiredPeers();
    }, 2000);

    this.syncStartTimer = setTimeout(() => {
      void this.triggerHistorySync();
    }, SYNC_INITIAL_DELAY_MS);
  }

  stop(): void {
    this.stopped = true;
    if (this.presenceTimer) clearInterval(this.presenceTimer);
    if (this.pruneTimer) clearInterval(this.pruneTimer);
    if (this.syncStartTimer) clearTimeout(this.syncStartTimer);
    if (this.syncRetryTimer) clearTimeout(this.syncRetryTimer);
    this.presenceTimer = null;
    this.pruneTimer = null;
    this.syncStartTimer = null;
    this.syncRetryTimer = null;
    this.peers.clear();
    this.activeSyncReqId = null;
    this.syncResponded = false;
    this.triedTargets.clear();
    this.retryCount = 0;
  }

  getPeersSnapshot(): PeerPresence[] {
    return Array.from(this.peers.values()).sort((a, b) =>
      a.joinedAt !== b.joinedAt
        ? a.joinedAt - b.joinedAt
        : a.uid < b.uid
          ? -1
          : a.uid > b.uid
            ? 1
            : 0,
    );
  }

  sendPresenceHeartbeat(): void {
    const packet: DcPacket<PresenceData> = {
      v: PROTOCOL_VERSION,
      k: PacketKinds.PRESENCE,
      uid: this.myUid,
      ts: this.nowProvider(),
      d: this.callbacks.getSelfPresence(),
    };
    this.sender.enqueue(packet, SendPriority.NORMAL);
  }

  onRemoteUserOffline(uid: string): void {
    if (this.peers.delete(uid)) {
      this.callbacks.onPeersChanged(this.getPeersSnapshot());
    }
  }

  pruneExpiredPeers(): void {
    const now = this.nowProvider();
    let changed = false;
    for (const [uid, peer] of this.peers.entries()) {
      if (now - peer.lastSeenAt > PEER_TIMEOUT_MS) {
        this.peers.delete(uid);
        changed = true;
      }
    }
    if (changed) {
      this.callbacks.onPeersChanged(this.getPeersSnapshot());
    }
  }

  async onRawPacket(bytes: Uint8Array): Promise<void> {
    if (this.stopped) return;
    const packet = this.codec.decode(bytes);
    if (!packet || packet.v !== PROTOCOL_VERSION || packet.uid === this.myUid) {
      return;
    }

    switch (packet.k) {
      case PacketKinds.PRESENCE:
        this.handlePresence(packet as DcPacket<PresenceData>);
        break;
      case PacketKinds.CHAT:
        await this.handleChat(packet as DcPacket<ChatData>);
        break;
      case PacketKinds.SYNC_REQ:
        await this.handleSyncReq(packet as DcPacket<SyncReqData>);
        break;
      case PacketKinds.SYNC_RES:
        await this.handleSyncRes(packet as DcPacket<SyncResData>);
        break;
      default:
        break;
    }
  }

  selectNextSyncTarget(excludeUids: Set<string> = new Set()): PeerPresence | null {
    const candidates = this.getPeersSnapshot().filter((p) => !excludeUids.has(p.uid));
    return candidates.length > 0 ? candidates[0] : null;
  }

  async triggerHistorySync(): Promise<boolean> {
    if (this.stopped) return false;
    const target = this.selectNextSyncTarget(this.triedTargets);
    if (!target) {
      return false;
    }

    const now = this.nowProvider();
    const minWindowTs = now - (SYNC_WINDOW_MS + SYNC_CLOCK_SKEW_MS);
    const latestLocal = await this.callbacks.getLatestLocalTs();
    if (this.stopped) return false;
    const sinceTs = latestLocal !== null ? Math.max(latestLocal, minWindowTs) : minWindowTs;

    const reqId = `s_${Math.random().toString(36).slice(2, 8)}`;
    this.activeSyncReqId = reqId;
    this.syncResponded = false;
    this.triedTargets.add(target.uid);

    const packet: DcPacket<SyncReqData> = {
      v: PROTOCOL_VERSION,
      k: PacketKinds.SYNC_REQ,
      uid: this.myUid,
      ts: now,
      d: {
        reqId,
        targetUid: target.uid,
        sinceTs,
        limit: SYNC_MAX_ITEMS,
      },
    };

    this.sender.enqueue(packet, SendPriority.NORMAL);

    if (this.syncRetryTimer) clearTimeout(this.syncRetryTimer);
    this.syncRetryTimer = setTimeout(() => {
      if (!this.stopped && !this.syncResponded && this.retryCount < SYNC_MAX_RETRIES) {
        this.retryCount++;
        void this.triggerHistorySync();
      }
    }, SYNC_TIMEOUT_MS);

    return true;
  }

  private handlePresence(packet: DcPacket<PresenceData>): void {
    const d = packet.d;
    if (typeof d.name !== 'string' || typeof d.avatar !== 'number' || typeof d.joinedAt !== 'number') {
      return;
    }
    const safeAvatar = Number.isFinite(d.avatar)
      ? Math.min(MAX_AVATAR_ID, Math.max(0, Math.trunc(d.avatar)))
      : 0;
    this.peers.set(packet.uid, {
      uid: packet.uid,
      name: d.name,
      avatar: safeAvatar,
      joinedAt: d.joinedAt,
      liveStream: d.liveStream ? String(d.liveStream) : null,
      lastSeenAt: this.nowProvider(),
    });
    this.callbacks.onPeersChanged(this.getPeersSnapshot());
  }

  private async handleChat(packet: DcPacket<ChatData>): Promise<void> {
    const d = packet.d;
    if (!d.id || !d.type || !d.body) return;
    const item: ChatItem = {
      id: d.id,
      uid: packet.uid,
      ts: packet.ts,
      name: d.name ?? '好友',
      avatar:
        typeof d.avatar === 'number' && Number.isFinite(d.avatar)
          ? Math.min(MAX_AVATAR_ID, Math.max(0, Math.trunc(d.avatar)))
          : 0,
      type: d.type,
      body: d.body,
    };
    await this.callbacks.onIncomingChat(item);
  }

  private async handleSyncReq(packet: DcPacket<SyncReqData>): Promise<void> {
    const req = packet.d;
    if (req.targetUid !== this.myUid) {
      return;
    }
    const now = this.nowProvider();
    const floorTs = now - (SYNC_WINDOW_MS + SYNC_CLOCK_SKEW_MS);
    const reqSinceTs = typeof req.sinceTs === 'number' && Number.isFinite(req.sinceTs) ? req.sinceTs : floorTs;
    const effectiveSince = Math.max(reqSinceTs, floorTs);
    const limit = Math.min(Math.max(1, req.limit || SYNC_MAX_ITEMS), SYNC_MAX_ITEMS);
    const items = await this.callbacks.queryLocalHistory(effectiveSince, limit);
    if (this.stopped) return;

    const batches = this.packSyncBatches(req.reqId, packet.uid, items);
    for (const batchPacket of batches) {
      this.sender.enqueue(batchPacket, SendPriority.LOW, SYNC_LOW_INTERVAL_MS);
    }
  }

  private async handleSyncRes(packet: DcPacket<SyncResData>): Promise<void> {
    const res = packet.d;
    if (res.toUid !== this.myUid) {
      return;
    }
    if (this.activeSyncReqId && res.reqId === this.activeSyncReqId) {
      this.syncResponded = true;
      if (this.syncRetryTimer) {
        clearTimeout(this.syncRetryTimer);
        this.syncRetryTimer = null;
      }
    }
    if (Array.isArray(res.items) && res.items.length > 0) {
      await this.callbacks.onSyncedMessages(res.items);
    }
  }

  packSyncBatches(reqId: string, toUid: string, items: ChatItem[]): Array<DcPacket<SyncResData>> {
    const now = this.nowProvider();
    if (items.length === 0) {
      return [
        {
          v: PROTOCOL_VERSION,
          k: PacketKinds.SYNC_RES,
          uid: this.myUid,
          ts: now,
          d: {
            reqId,
            toUid,
            idx: 1,
            tot: 1,
            items: [],
          },
        },
      ];
    }

    const rawBatches: ChatItem[][] = [];
    let current: ChatItem[] = [];

    for (const item of items) {
      const candidate = [...current, item];
      const probe: DcPacket<SyncResData> = {
        v: PROTOCOL_VERSION,
        k: PacketKinds.SYNC_RES,
        uid: this.myUid,
        ts: now,
        d: { reqId, toUid, idx: 100, tot: 100, items: candidate },
      };
      if (this.codec.encode(probe).length <= MAX_SYNC_BATCH_UTF8_BYTES) {
        current = candidate;
      } else {
        if (current.length > 0) {
          rawBatches.push(current);
          current = [];
        }
        const singleProbe: DcPacket<SyncResData> = {
          v: PROTOCOL_VERSION,
          k: PacketKinds.SYNC_RES,
          uid: this.myUid,
          ts: now,
          d: { reqId, toUid, idx: 100, tot: 100, items: [item] },
        };
        if (this.codec.encode(singleProbe).length <= MAX_SYNC_BATCH_UTF8_BYTES) {
          current = [item];
        }
      }
    }
    if (current.length > 0) {
      rawBatches.push(current);
    }

    const total = rawBatches.length;
    return rawBatches.map((batch, index) => ({
      v: PROTOCOL_VERSION,
      k: PacketKinds.SYNC_RES,
      uid: this.myUid,
      ts: now,
      d: {
        reqId,
        toUid,
        idx: index + 1,
        tot: total,
        items: batch,
      },
    }));
  }
}
