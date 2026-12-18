import { describe, expect, it, vi } from 'vitest';
import { DataChannelSender, SendPriority } from './dataChannelSender';
import { MAX_SYNC_BATCH_UTF8_BYTES } from './messageValidator';
import {
  ChatItem,
  ChatTypes,
  DcPacket,
  JsonPacketCodec,
  PROTOCOL_VERSION,
  PacketKinds,
  PresenceData,
  SyncReqData,
  SyncResData,
} from './protocolModels';
import { RoomSyncEngine } from './roomSyncEngine';

describe('DataChannelSender priority & presence dedupe', () => {
  it('sends HIGH chat before NORMAL presence and deduplicates queued presence packets', () => {
    const codec = new JsonPacketCodec();
    const sent: DcPacket[] = [];
    const sender = new DataChannelSender(
      codec,
      (bytes) => {
        const pkt = codec.decode(bytes);
        if (pkt) sent.push(pkt);
        return true;
      },
      () => 1_000_000,
    );

    sender.enqueue(
      { v: 1, k: PacketKinds.PRESENCE, uid: 'u1', ts: 1, d: { name: 'old', avatar: 0, joinedAt: 1 } },
      SendPriority.NORMAL,
    );
    sender.enqueue(
      { v: 1, k: PacketKinds.PRESENCE, uid: 'u1', ts: 2, d: { name: 'new', avatar: 0, joinedAt: 1 } },
      SendPriority.NORMAL,
    );
    sender.enqueue(
      {
        v: 1,
        k: PacketKinds.CHAT,
        uid: 'u1',
        ts: 3,
        d: { id: 'm1', name: 'new', avatar: 0, type: ChatTypes.TEXT, body: { text: 'hi' } },
      },
      SendPriority.HIGH,
    );

    sender.drainOnce();
    expect(sent.map((p) => p.k)).toEqual([PacketKinds.CHAT, PacketKinds.PRESENCE]);
    expect((sent[1].d as unknown as PresenceData).name).toBe('new');
  });
});

describe('RoomSyncEngine (presence, single-responder election & batching)', () => {
  it('elects oldest joinedAt peer as sync target and prunes peers after 10s', async () => {
    let now = 1_765_800_000_000;
    const codec = new JsonPacketCodec();
    const sent: DcPacket[] = [];
    const sender = new DataChannelSender(
      codec,
      (bytes) => {
        const pkt = codec.decode(bytes);
        if (pkt) sent.push(pkt);
        return true;
      },
      () => now,
    );

    const onPeersChanged = vi.fn();
    const engine = new RoomSyncEngine(
      'u_me',
      sender,
      codec,
      {
        getSelfPresence: () => ({ name: '我', avatar: 1, joinedAt: now, liveStream: null }),
        queryLocalHistory: async () => [],
        getLatestLocalTs: async () => null,
        onIncomingChat: () => {},
        onSyncedMessages: () => {},
        onPeersChanged,
      },
      () => now,
    );

    await engine.onRawPacket(
      codec.encode({
        v: PROTOCOL_VERSION,
        k: PacketKinds.PRESENCE,
        uid: 'u_newer',
        ts: now,
        d: { name: '小李', avatar: 2, joinedAt: now - 10_000, liveStream: null },
      }),
    );
    await engine.onRawPacket(
      codec.encode({
        v: PROTOCOL_VERSION,
        k: PacketKinds.PRESENCE,
        uid: 'u_oldest',
        ts: now,
        d: { name: '老王', avatar: 0, joinedAt: now - 60_000, liveStream: 'u_oldest' },
      }),
    );

    await engine.triggerHistorySync();
    sender.drainOnce();

    const req = sent.find((p) => p.k === PacketKinds.SYNC_REQ) as DcPacket<SyncReqData>;
    expect(req).toBeDefined();
    expect(req.d.targetUid).toBe('u_oldest');
    expect(req.d.limit).toBe(100);
    // 10 分钟 + 30 秒时钟偏差容忍 = 630_000 ms
    expect(req.d.sinceTs).toBe(now - 630_000);

    // 11 秒后超时清理
    now += 11_000;
    engine.pruneExpiredPeers();
    expect(engine.getPeersSnapshot()).toHaveLength(0);
    engine.stop();
  });

  it('responds only when targeted and packs sync_res batches <= 880B each', async () => {
    const now = 1_765_800_600_000;
    const codec = new JsonPacketCodec();
    const sent: Uint8Array[] = [];
    const sender = new DataChannelSender(
      codec,
      (bytes) => {
        sent.push(bytes);
        return true;
      },
      () => now,
    );

    const history: ChatItem[] = Array.from({ length: 12 }, (_, i) => ({
      id: `M_${i}`,
      uid: 'u_host',
      ts: now - 5000 + i * 100,
      name: '老王',
      avatar: 0,
      type: ChatTypes.TEXT,
      body: { text: `历史消息测试内容第${i}条，确保单包不超过限制。`.repeat(3) },
    }));

    const engine = new RoomSyncEngine(
      'u_host',
      sender,
      codec,
      {
        getSelfPresence: () => ({ name: '老王', avatar: 0, joinedAt: now - 60_000, liveStream: null }),
        queryLocalHistory: async () => history,
        getLatestLocalTs: async () => now,
        onIncomingChat: () => {},
        onSyncedMessages: () => {},
        onPeersChanged: () => {},
      },
      () => now,
    );

    // 发给别人的 sync_req 不应应答
    await engine.onRawPacket(
      codec.encode({
        v: PROTOCOL_VERSION,
        k: PacketKinds.SYNC_REQ,
        uid: 'u_joiner',
        ts: now,
        d: { reqId: 'r_other', targetUid: 'u_someone_else', sinceTs: 0, limit: 100 },
      }),
    );
    sender.drainOnce();
    expect(sent).toHaveLength(0);

    // 点名本端时打包分批应答
    const batches = engine.packSyncBatches('r_mine', 'u_joiner', history);
    expect(batches.length).toBeGreaterThan(1);
    let totalCount = 0;
    for (let i = 0; i < batches.length; i++) {
      const encoded = codec.encode(batches[i]);
      expect(encoded.length).toBeLessThanOrEqual(MAX_SYNC_BATCH_UTF8_BYTES);
      const d = batches[i].d as SyncResData;
      expect(d.idx).toBe(i + 1);
      expect(d.tot).toBe(batches.length);
      totalCount += d.items.length;
    }
    expect(totalCount).toBe(history.length);
    engine.stop();
  });

  it('sends empty sync_res ack, enforces 10min+30s floor, sorts uids by code-unit, and respects stop() mid-await', async () => {
    const now = 1_765_800_600_000;
    const codec = new JsonPacketCodec();
    const sent: DcPacket[] = [];
    const sender = new DataChannelSender(
      codec,
      (bytes) => {
        const pkt = codec.decode(bytes);
        if (pkt) sent.push(pkt);
        return true;
      },
      () => now,
    );

    let queriedSince = -1;
    const latestDeferred: { resolve: ((v: number | null) => void) | null } = { resolve: null };
    const engine = new RoomSyncEngine(
      'u_host',
      sender,
      codec,
      {
        getSelfPresence: () => ({ name: '老王', avatar: 0, joinedAt: now - 60_000, liveStream: null }),
        queryLocalHistory: async (sinceTs) => {
          queriedSince = sinceTs;
          return [];
        },
        getLatestLocalTs: () =>
          new Promise<number | null>((resolve) => {
            latestDeferred.resolve = resolve;
          }),
        onIncomingChat: () => {},
        onSyncedMessages: () => {},
        onPeersChanged: () => {},
      },
      () => now,
    );

    // 1) 空历史应答 + sinceTs 下限保护
    await engine.onRawPacket(
      codec.encode({
        v: PROTOCOL_VERSION,
        k: PacketKinds.SYNC_REQ,
        uid: 'u_joiner',
        ts: now,
        d: { reqId: 'r_empty', targetUid: 'u_host', sinceTs: 0, limit: 100 },
      }),
    );
    sender.drainOnce();
    expect(queriedSince).toBe(now - 630_000);
    expect(sent).toHaveLength(1);
    expect(sent[0].k).toBe(PacketKinds.SYNC_RES);
    expect((sent[0].d as SyncResData).items).toEqual([]);

    // 2) 同 joinedAt 时按 UTF-16 字典序（'u_B' < 'u_a'）与 Android 对齐
    await engine.onRawPacket(
      codec.encode({
        v: PROTOCOL_VERSION,
        k: PacketKinds.PRESENCE,
        uid: 'u_a',
        ts: now,
        d: { name: 'a', avatar: 0, joinedAt: 1000, liveStream: null },
      }),
    );
    await engine.onRawPacket(
      codec.encode({
        v: PROTOCOL_VERSION,
        k: PacketKinds.PRESENCE,
        uid: 'u_B',
        ts: now,
        d: { name: 'B', avatar: 1, joinedAt: 1000, liveStream: null },
      }),
    );
    expect(engine.selectNextSyncTarget()?.uid).toBe('u_B');

    // 3) 异步 triggerHistorySync 等待期间 stop()，不应发出 sync_req
    sent.length = 0;
    const syncPromise = engine.triggerHistorySync();
    engine.stop();
    latestDeferred.resolve?.(null);
    const triggered = await syncPromise;
    sender.drainOnce();
    expect(triggered).toBe(false);
    expect(sent).toHaveLength(0);
  });
});
