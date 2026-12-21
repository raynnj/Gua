using Gua.Core.Config;
using Gua.Core.Media;
using Gua.Core.Protocol;
using Gua.Core.Storage;
using Xunit;

namespace Gua.Core.Tests;

public sealed class RoomSyncAndStorageTests
{
    private sealed class FakeCallbacks : IRoomSyncCallbacks
    {
        public PresenceData SelfPresence { get; set; } = new("我", 0, 10_000L, null);
        public List<ChatItem> LocalHistory { get; } = [];
        public long? LatestTs { get; set; }
        public List<ChatItem> IncomingChats { get; } = [];
        public List<ChatItem> SyncedChats { get; } = [];
        public IReadOnlyList<PeerPresence> LastPeers { get; private set; } = [];

        public PresenceData GetSelfPresence() => SelfPresence;
        public Task<IReadOnlyList<ChatItem>> QueryLocalHistoryAsync(long sinceTs, int limit) =>
            Task.FromResult<IReadOnlyList<ChatItem>>(
                LocalHistory.Where(m => m.Ts >= sinceTs).Take(limit).ToList());
        public Task<long?> GetLatestLocalTsAsync() => Task.FromResult(LatestTs);
        public Task OnIncomingChatAsync(ChatItem item)
        {
            IncomingChats.Add(item);
            return Task.CompletedTask;
        }
        public Task OnSyncedMessagesAsync(IReadOnlyList<ChatItem> items)
        {
            SyncedChats.AddRange(items);
            return Task.CompletedTask;
        }
        public void OnPeersChanged(IReadOnlyList<PeerPresence> peers) => LastPeers = peers;
    }

    [Fact]
    public void DataChannelSender_PrioritizesHighOverNormalAndCoalescesPresence()
    {
        var now = 1_000L;
        var sentKinds = new List<string>();
        var codec = new JsonPacketCodec();
        using var sender = new DataChannelSender(codec, bytes =>
        {
            var pkt = codec.Decode(bytes);
            if (pkt is not null) sentKinds.Add(pkt.K);
            return true;
        }, () => now);

        sender.Enqueue(1, PacketKinds.SyncRes, "u1", now, new SyncResData("r1", "u2", 1, 1, []), SendPriority.Low, 50);
        sender.Enqueue(1, PacketKinds.Presence, "u1", now, new PresenceData("old", 0, 100, null), SendPriority.Normal);
        sender.Enqueue(1, PacketKinds.Presence, "u1", now + 1, new PresenceData("new", 0, 100, "live"), SendPriority.Normal);
        sender.Enqueue(1, PacketKinds.Chat, "u1", now, new ChatData("m1", "A", 0, ChatTypes.Text, codec.SerializeToElement(new TextBody("hi"))), SendPriority.High);

        var count = sender.DrainOnce();
        Assert.Equal(3, count); // old presence was coalesced
        Assert.Equal(new[] { PacketKinds.Chat, PacketKinds.Presence, PacketKinds.SyncRes }, sentKinds);
    }

    [Fact]
    public void DataChannelSender_Enforces30PacketsPerSecondLimit()
    {
        var now = 1_000L;
        var sent = 0;
        var codec = new JsonPacketCodec();
        using var sender = new DataChannelSender(codec, _ =>
        {
            sent++;
            return true;
        }, () => now);

        for (var i = 0; i < 40; i++)
        {
            sender.Enqueue(1, PacketKinds.Chat, "u1", now, new ChatData($"m{i}", "A", 0, ChatTypes.Text, codec.SerializeToElement(new TextBody("x"))), SendPriority.High);
        }

        Assert.Equal(30, sender.DrainOnce());
        Assert.Equal(30, sent);
        Assert.Equal(10, sender.PendingCount);

        now += 1001;
        Assert.Equal(10, sender.DrainOnce());
        Assert.Equal(40, sent);
    }

    [Fact]
    public async Task RoomSyncEngine_SelectsEarliestJoinedPeerWithUidTieBreak_AndExpiresAfter10s()
    {
        var now = 5_000L;
        var codec = new JsonPacketCodec();
        var sentPackets = new List<DcPacket>();
        using var sender = new DataChannelSender(codec, bytes =>
        {
            var pkt = codec.Decode(bytes);
            if (pkt is not null) sentPackets.Add(pkt);
            return true;
        }, () => now);
        var cb = new FakeCallbacks();
        using var engine = new RoomSyncEngine("u_self", sender, codec, cb, () => now);

        // Start manually without waiting for timers by feeding packets after marking active
        engine.Start();
        sender.DrainOnce();
        sentPackets.Clear();

        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_b", now, new PresenceData("B", 1, 2_000L, null)));
        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_c", now, new PresenceData("C", 2, 1_000L, null)));
        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_a", now, new PresenceData("A", 0, 1_000L, "streamA")));

        var target = engine.SelectNextSyncTarget();
        Assert.NotNull(target);
        Assert.Equal("u_a", target.Uid);
        Assert.Equal("streamA", target.LiveStream);

        Assert.True(await engine.TriggerHistorySyncAsync());
        sender.DrainOnce();
        var reqPacket = Assert.Single(sentPackets, p => p.K == PacketKinds.SyncReq);
        var req = codec.DecodePayload<SyncReqData>(reqPacket.D);
        Assert.NotNull(req);
        Assert.Equal("u_a", req.TargetUid);

        // Expire peers after > 10s
        now += 10_001L;
        engine.PruneExpiredPeers();
        Assert.Empty(engine.GetPeersSnapshot());
    }

    [Fact]
    public void RoomSyncEngine_PacksSyncBatchesWithin880Bytes()
    {
        var codec = new JsonPacketCodec();
        using var sender = new DataChannelSender(codec, _ => true);
        var cb = new FakeCallbacks();
        using var engine = new RoomSyncEngine("u_host", sender, codec, cb, () => 1_765_800_600_000L);

        var items = Enumerable.Range(0, 15).Select(i => new ChatItem(
            Id: $"01JEXX9K2M8F3A{i:D3}",
            Uid: "u_host",
            Ts: 1_765_800_000_000L + i * 1000,
            Name: "老王",
            Avatar: 0,
            Type: ChatTypes.Text,
            Body: codec.SerializeToElement(new TextBody($"第{i}条测试消息：兄弟们冲锋准备打团战::heart::")))).ToList();

        var batches = engine.PackSyncBatches("s_1234", "u_new", items);
        Assert.True(batches.Count >= 2);
        var flattened = new List<string>();
        foreach (var batch in batches)
        {
            var encoded = codec.Encode(1, PacketKinds.SyncRes, "u_host", 1_765_800_600_000L, batch);
            Assert.True(encoded.Length <= MessageValidator.MaxSyncBatchUtf8Bytes);
            flattened.AddRange(batch.Items.Select(x => x.Id));
        }
        Assert.Equal(items.Select(x => x.Id), flattened);
    }

    [Fact]
    public void LocalMessageStore_DeduplicatesByPrimaryKeyAndPersistsProfile()
    {
        var dbPath = Path.Combine(Path.GetTempPath(), $"gua_test_{Guid.NewGuid():N}.db");
        try
        {
            var codec = new JsonPacketCodec();
            using var store = new LocalMessageStore(dbPath);
            var profile = store.LoadOrCreateProfile();
            Assert.StartsWith("u_", profile.Uid);

            var updated = profile with { Nickname = "老王", AvatarId = 12, DefaultMicOn = false, LiveVolume = 0.55f };
            store.SaveProfile(updated);
            var reloaded = store.LoadOrCreateProfile();
            Assert.Equal("老王", reloaded.Nickname);
            Assert.Equal(12, reloaded.AvatarId);
            Assert.False(reloaded.DefaultMicOn);

            var msg = new ChatItem("msg_001", profile.Uid, 1000L, "老王", 12, ChatTypes.Text, codec.SerializeToElement(new TextBody("hello")));
            Assert.True(store.InsertMessage("roomA", msg));
            Assert.False(store.InsertMessage("roomA", msg)); // PK idempotent dedup
            Assert.Single(store.LoadRoomMessages("roomA"));
            Assert.Empty(store.LoadRoomMessages("roomB"));
        }
        finally
        {
            if (File.Exists(dbPath)) File.Delete(dbPath);
        }
    }

    [Fact]
    public void OssUploader_InfersKindAndBuildsPresignedUrls()
    {
        Assert.Equal(FileKinds.Gif, OssUploader.ResolveFileKind("image/gif", "a.gif"));
        Assert.Equal(FileKinds.Image, OssUploader.ResolveFileKind("application/octet-stream", "boss.webp"));
        Assert.Equal(FileKinds.Video, OssUploader.ResolveFileKind("application/octet-stream", "clip.mp4"));
        Assert.Equal(FileKinds.File, OssUploader.ResolveFileKind("application/pdf", "doc.pdf"));

        var xml = OssUploader.BuildCompleteMultipartXml([(2, "etag2"), (1, "\"etag1\"")]);
        Assert.Equal(
            "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>\"etag1\"</ETag></Part><Part><PartNumber>2</PartNumber><ETag>\"etag2\"</ETag></Part></CompleteMultipartUpload>",
            xml);

        var config = new CloudConfig("", "", "", "", "gua", "", "https://oss-cn-hangzhou.aliyuncs.com", "mybucket", "ak123", "sk456", "");
        var uploader = new OssUploader();
        var signed = uploader.ResolveSignedGetUrl(config, "https://mybucket.oss-cn-hangzhou.aliyuncs.com/gua/20261219/test.webp", nowSec: 1_765_800_000L);
        Assert.Contains("OSSAccessKeyId=ak123", signed);
        Assert.Contains("Signature=", signed);
        Assert.Equal(signed, uploader.ResolveSignedGetUrl(config, "https://mybucket.oss-cn-hangzhou.aliyuncs.com/gua/20261219/test.webp", nowSec: 1_765_800_010L));
    }

    [Fact]
    public void RoomSyncEngine_AllowsSingleItemUpTo900BytesAndReturnsEmptyAckWhenAllSkipped()
    {
        var codec = new JsonPacketCodec();
        using var sender = new DataChannelSender(codec, _ => true);
        var cb = new FakeCallbacks();
        using var engine = new RoomSyncEngine("u_host", sender, codec, cb, () => 1_765_800_600_000L);

        // 构造单条打包后介于 881..900 B 的消息
        var itemInFallbackRange = new ChatItem(
            Id: "01JEXX9K2M8F3A000",
            Uid: "u_host",
            Ts: 1_765_800_000_000L,
            Name: "测试昵称",
            Avatar: 0,
            Type: ChatTypes.Text,
            Body: codec.SerializeToElement(new TextBody(new string('a', 640))));
        var singleProbe = codec.Encode(1, PacketKinds.SyncRes, "u_host", 1_765_800_600_000L,
            new SyncResData("s_1", "u_new", 100, 100, [itemInFallbackRange]));
        Assert.InRange(singleProbe.Length, MessageValidator.MaxSyncBatchUtf8Bytes + 1, MessageValidator.MaxPacketUtf8Bytes);

        var batches = engine.PackSyncBatches("s_1", "u_new", [itemInFallbackRange]);
        var batch = Assert.Single(batches);
        Assert.Single(batch.Items);
        Assert.Equal(itemInFallbackRange.Id, batch.Items[0].Id);

        // 全部超 900B 时返回 1 个空 ACK
        var oversized = itemInFallbackRange with { Body = codec.SerializeToElement(new TextBody(new string('x', 950))) };
        var ackBatches = engine.PackSyncBatches("s_2", "u_new", [oversized]);
        var ack = Assert.Single(ackBatches);
        Assert.Equal(1, ack.Idx);
        Assert.Equal(1, ack.Tot);
        Assert.Empty(ack.Items);
    }

    [Fact]
    public void MessageValidator_TrimsBeforeChecking680Bytes()
    {
        var exactly680 = new string('a', 680);
        var padded = "   " + exactly680 + "\n  ";
        var res = MessageValidator.ValidateTextMessage(padded);
        Assert.True(res.Ok);
        Assert.Equal(680, res.ByteLength);
    }

    [Fact]
    public void SharedAssetsCatalog_ReadsAvatarLabelFromSharedManifest()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        string? sharedDir = null;
        while (dir is not null)
        {
            var candidate = Path.Combine(dir.FullName, "shared");
            if (File.Exists(Path.Combine(candidate, "avatars", "manifest.json")))
            {
                sharedDir = candidate;
                break;
            }
            dir = dir.Parent;
        }
        Assert.NotNull(sharedDir);

        var catalog = Gua.Core.Assets.SharedAssetsCatalog.LoadFromDirectory(sharedDir!);
        Assert.Equal(ProtocolConstants.MaxAvatarId + 1, catalog.Avatars.Count);
        Assert.All(catalog.Avatars, a => Assert.False(string.IsNullOrWhiteSpace(a.Name)));
    }

    [Fact]
    public void DataChannelSender_Enforces20KBpsByteCap_LowInterval_SizeLimit_QueueCap_AndStopSafety()
    {
        var now = 10_000L;
        var sentSizes = new List<int>();
        var codec = new JsonPacketCodec();
        using var sender = new DataChannelSender(codec, bytes =>
        {
            sentSizes.Add(bytes.Length);
            return true;
        }, () => now);

        // 1) > 900B 拒绝入队
        Assert.False(sender.EnqueueEncoded(PacketKinds.Chat, new byte[MessageValidator.MaxPacketUtf8Bytes + 1], SendPriority.High));
        Assert.Equal(0, sender.PendingCount);

        // 2) 20 KB/s (20480 B) 字节限速：每包 900B，单秒最多发 22 包（22 * 900 = 19800 <= 20480；23 * 900 = 20700 > 20480）
        var payload900 = new byte[MessageValidator.MaxPacketUtf8Bytes];
        for (var i = 0; i < 25; i++)
        {
            Assert.True(sender.EnqueueEncoded(PacketKinds.Chat, payload900, SendPriority.High));
        }

        Assert.Equal(22, sender.DrainOnce());
        Assert.Equal(22 * 900, sentSizes.Sum());
        Assert.Equal(3, sender.PendingCount);

        now += 1001;
        Assert.Equal(3, sender.DrainOnce());
        Assert.Equal(0, sender.PendingCount);

        // 3) Low 优先级 50ms 最小间隔节流
        now += 1001;
        sentSizes.Clear();
        Assert.True(sender.EnqueueEncoded(PacketKinds.SyncRes, new byte[100], SendPriority.Low, minIntervalMs: 50));
        Assert.True(sender.EnqueueEncoded(PacketKinds.SyncRes, new byte[100], SendPriority.Low, minIntervalMs: 50));
        Assert.Equal(1, sender.DrainOnce());
        Assert.Equal(1, sender.PendingCount);

        now += 49;
        Assert.Equal(0, sender.DrainOnce());
        now += 1;
        Assert.Equal(1, sender.DrainOnce());
        Assert.Equal(0, sender.PendingCount);

        // 4) 单优先级队列深度上限（256）
        for (var i = 0; i < DataChannelSender.MaxQueueDepthPerPriority; i++)
        {
            Assert.True(sender.EnqueueEncoded(PacketKinds.Chat, new byte[10], SendPriority.High));
        }
        Assert.False(sender.EnqueueEncoded(PacketKinds.Chat, new byte[10], SendPriority.High));
        sender.Stop();
        Assert.Equal(0, sender.PendingCount);

        // 5) Stop() 在发送失败回调期间被调用时，不得将失败包重新插回队列
        DataChannelSender? stopSender = null;
        stopSender = new DataChannelSender(codec, _ =>
        {
            stopSender!.Stop();
            return false;
        }, () => now);
        using (stopSender)
        {
            Assert.True(stopSender.EnqueueEncoded(PacketKinds.Chat, new byte[16], SendPriority.High));
            Assert.Equal(0, stopSender.DrainOnce());
            Assert.Equal(0, stopSender.PendingCount);
        }
    }

    [Fact]
    public async Task RoomSyncEngine_UsesInitialBaselineSnapshotUnaffectedByLiveChat()
    {
        var now = 1_765_800_600_000L;
        var initialBaseline = now - 5 * 60 * 1000L; // 5 分钟前
        var codec = new JsonPacketCodec();
        var sentPackets = new List<DcPacket>();
        using var sender = new DataChannelSender(codec, bytes =>
        {
            var pkt = codec.Decode(bytes);
            if (pkt is not null) sentPackets.Add(pkt);
            return true;
        }, () => now);

        var cb = new FakeCallbacks { LatestTs = initialBaseline };
        using var engine = new RoomSyncEngine("u_self", sender, codec, cb, () => now);
        engine.Start(initialBaselineTs: initialBaseline);
        sender.DrainOnce();
        sentPackets.Clear();

        // 在 3.5s 等待期间：收到好友心跳 + 收到实时新聊天消息（模拟 DB 最新时间戳被推到 now）
        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_host", now, new PresenceData("房主", 1, 1000L, null)));
        var liveChat = new ChatData("m_live", "房主", 1, ChatTypes.Text, codec.SerializeToElement(new TextBody("刚发的实时消息")));
        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Chat, "u_host", now, liveChat));
        cb.LatestTs = now;

        Assert.True(await engine.TriggerHistorySyncAsync());
        sender.DrainOnce();

        var reqPkt = Assert.Single(sentPackets, p => p.K == PacketKinds.SyncReq);
        var req = codec.DecodePayload<SyncReqData>(reqPkt.D);
        Assert.NotNull(req);
        Assert.Equal(initialBaseline, req.SinceTs);
    }

    [Fact]
    public async Task RoomSyncEngine_RetriesUpToTwoTimesAcrossNextEarliestPeers()
    {
        var now = 1_765_800_600_000L;
        var codec = new JsonPacketCodec();
        var targets = new List<string>();
        var gate = new object();
        using var sender = new DataChannelSender(codec, bytes =>
        {
            var pkt = codec.Decode(bytes);
            if (pkt?.K == PacketKinds.SyncReq)
            {
                var req = codec.DecodePayload<SyncReqData>(pkt.D);
                if (req is not null)
                {
                    lock (gate) targets.Add(req.TargetUid);
                }
            }
            return true;
        }, () => now);

        sender.Start();
        var cb = new FakeCallbacks();
        using var engine = new RoomSyncEngine("u_self", sender, codec, cb, () => now, syncTimeoutMs: 40);
        engine.Start();

        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_a", now, new PresenceData("A", 0, 1_000L, null)));
        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_b", now, new PresenceData("B", 1, 2_000L, null)));
        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_c", now, new PresenceData("C", 2, 3_000L, null)));
        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_d", now, new PresenceData("D", 3, 4_000L, null)));

        Assert.True(await engine.TriggerHistorySyncAsync());

        // 等待初始请求 + 最多 2 次超时顺延重试（共 3 次：u_a -> u_b -> u_c，不会触发第 4 位 u_d）
        var deadline = DateTime.UtcNow.AddSeconds(2);
        while (DateTime.UtcNow < deadline)
        {
            lock (gate)
            {
                if (targets.Count >= 3) break;
            }
            await Task.Delay(20);
        }
        await Task.Delay(120);

        List<string> snapshot;
        lock (gate) snapshot = [.. targets];
        Assert.Equal(["u_a", "u_b", "u_c"], snapshot);
    }

    [Fact]
    public async Task RoomSyncEngine_SanitizesSyncResItemsAndRejectsBlankReqId()
    {
        var now = 1_765_800_600_000L;
        var codec = new JsonPacketCodec();
        var sentPackets = new List<DcPacket>();
        using var sender = new DataChannelSender(codec, bytes =>
        {
            var pkt = codec.Decode(bytes);
            if (pkt is not null) sentPackets.Add(pkt);
            return true;
        }, () => now);
        var cb = new FakeCallbacks();
        cb.LocalHistory.Add(new ChatItem("m1", "u_self", now - 1000, "我", 0, ChatTypes.Text, codec.SerializeToElement(new TextBody("hi"))));

        using var engine = new RoomSyncEngine("u_self", sender, codec, cb, () => now);
        engine.Start();
        sender.DrainOnce();
        sentPackets.Clear();

        // 1) sync_req reqId 为空白时忽略
        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.SyncReq, "u_peer", now, new SyncReqData("   ", "u_self", now - 10_000, 50)));
        sender.DrainOnce();
        Assert.DoesNotContain(sentPackets, p => p.K == PacketKinds.SyncRes);

        // 2) sync_res 过滤异常条目并清洗空白昵称与越界头像
        var rawSyncRes = """
            {
              "v": 1,
              "k": "sync_res",
              "uid": "u_peer",
              "ts": 1765800600000,
              "d": {
                "reqId": "s_1",
                "toUid": "u_self",
                "idx": 1,
                "tot": 1,
                "items": [
                  {"id": "", "uid": "u_peer", "ts": 1000, "name": "A", "avatar": 1, "type": "text", "body": {"text": "bad id"}},
                  {"id": "m_bad_uid", "uid": " ", "ts": 1001, "name": "A", "avatar": 1, "type": "text", "body": {"text": "bad uid"}},
                  {"id": "m_bad_type", "uid": "u_peer", "ts": 1002, "name": "A", "avatar": 1, "type": "", "body": {"text": "bad type"}},
                  {"id": "m_bad_body", "uid": "u_peer", "ts": 1003, "name": "A", "avatar": 1, "type": "text", "body": "not_an_object"},
                  {"id": "m_good", "uid": "u_peer", "ts": 1004, "name": "   ", "avatar": 999, "type": "text", "body": {"text": "ok"}}
                ]
              }
            }
            """;
        await engine.OnRawPacketAsync(System.Text.Encoding.UTF8.GetBytes(rawSyncRes));

        var good = Assert.Single(cb.SyncedChats);
        Assert.Equal("m_good", good.Id);
        Assert.Equal("好友", good.Name);
        Assert.Equal(ProtocolConstants.MaxAvatarId, good.Avatar);
    }

    [Fact]
    public void LocalMessageStore_SkipsCorruptJsonRowsWithoutCrashing()
    {
        var dbPath = Path.Combine(Path.GetTempPath(), $"gua_corrupt_{Guid.NewGuid():N}.db");
        try
        {
            var codec = new JsonPacketCodec();
            using var store = new LocalMessageStore(dbPath);
            var validMsg = new ChatItem("msg_ok", "u_1", 2000L, "老王", 1, ChatTypes.Text, codec.SerializeToElement(new TextBody("ok")));
            Assert.True(store.InsertMessage("roomX", validMsg));

            using (var rawConn = new Microsoft.Data.Sqlite.SqliteConnection($"Data Source={dbPath}"))
            {
                rawConn.Open();
                using var cmd = rawConn.CreateCommand();
                cmd.CommandText = """
                    INSERT INTO chat_messages (id, room_id, uid, ts, name, avatar, type, body_json)
                    VALUES ('msg_corrupt', 'roomX', 'u_2', 1500, '坏行', 0, 'text', '{not valid json');
                    """;
                cmd.ExecuteNonQuery();
            }

            var loaded = store.LoadRoomMessages("roomX");
            var only = Assert.Single(loaded);
            Assert.Equal("msg_ok", only.Id);
        }
        finally
        {
            if (File.Exists(dbPath)) File.Delete(dbPath);
        }
    }
}
