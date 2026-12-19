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
}
