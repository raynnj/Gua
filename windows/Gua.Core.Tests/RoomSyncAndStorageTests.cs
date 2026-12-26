using System.Text;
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
        public List<ChatItem> IncomingChats { get; } = [];
        public IReadOnlyList<PeerPresence> LastPeers { get; private set; } = [];
        public List<long> PeersRevisions { get; } = [];

        public PresenceData GetSelfPresence() => SelfPresence;

        public Task OnIncomingChatAsync(ChatItem item)
        {
            IncomingChats.Add(item);
            return Task.CompletedTask;
        }

        public void OnPeersChanged(IReadOnlyList<PeerPresence> peers, long peersRevision)
        {
            LastPeers = peers;
            PeersRevisions.Add(peersRevision);
        }
    }

    [Fact]
    public void DataChannelSender_PrioritizesHighOverNormalAndCoalescesPresence()
    {
        var now = 1_000L;
        var sentKinds = new List<string>();
        var sentPayloads = new List<DcPacket>();
        var codec = new JsonPacketCodec();
        using var sender = new DataChannelSender(codec, bytes =>
        {
            var pkt = codec.Decode(bytes);
            if (pkt is not null)
            {
                sentKinds.Add(pkt.K);
                sentPayloads.Add(pkt);
            }
            return true;
        }, () => now);

        Assert.True(sender.Enqueue(1, PacketKinds.Presence, "u1", now, new PresenceData("old", 0, 100, null), SendPriority.Normal));
        Assert.True(sender.Enqueue(1, PacketKinds.Presence, "u1", now + 1, new PresenceData("new", 0, 100, "live"), SendPriority.Normal));
        Assert.True(sender.Enqueue(1, PacketKinds.Chat, "u1", now, new ChatData("m1", "A", 0, ChatTypes.Text, codec.SerializeToElement(new TextBody("hi"))), SendPriority.High));

        var count = sender.DrainOnce();
        Assert.Equal(2, count); // old presence was coalesced
        Assert.Equal([PacketKinds.Chat, PacketKinds.Presence], sentKinds);

        var latestPresence = codec.DecodePayload<PresenceData>(sentPayloads[1].D);
        Assert.NotNull(latestPresence);
        Assert.Equal("new", latestPresence.Name);
        Assert.Equal("live", latestPresence.LiveStream);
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
            Assert.True(sender.Enqueue(1, PacketKinds.Chat, "u1", now, new ChatData($"m{i}", "A", 0, ChatTypes.Text, codec.SerializeToElement(new TextBody("x"))), SendPriority.High));
        }

        Assert.Equal(30, sender.DrainOnce());
        Assert.Equal(30, sent);
        Assert.Equal(10, sender.PendingCount);

        now += 1001;
        Assert.Equal(10, sender.DrainOnce());
        Assert.Equal(40, sent);
    }

    [Fact]
    public void DataChannelSender_Enforces20KBpsByteCap_SizeLimit_QueueCap_AndStopRejectsEnqueue()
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
        Assert.False(sender.EnqueueEncoded(PacketKinds.Chat, [], SendPriority.High));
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

        // 3) 单优先级队列深度上限（256）
        for (var i = 0; i < DataChannelSender.MaxQueueDepthPerPriority; i++)
        {
            Assert.True(sender.EnqueueEncoded(PacketKinds.Chat, new byte[10], SendPriority.High));
        }
        Assert.False(sender.EnqueueEncoded(PacketKinds.Chat, new byte[10], SendPriority.High));

        // 4) Stop() 清空队列并拒绝后续入队，直到重新 Start()
        sender.Stop();
        Assert.Equal(0, sender.PendingCount);
        Assert.False(sender.EnqueueEncoded(PacketKinds.Chat, new byte[10], SendPriority.High));
        Assert.Equal(0, sender.DrainOnce());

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
            Assert.False(stopSender.EnqueueEncoded(PacketKinds.Chat, new byte[16], SendPriority.High));
        }

        // 6) Dispose() 后拒绝入队
        var disposedSender = new DataChannelSender(codec, _ => true, () => now);
        disposedSender.Dispose();
        Assert.False(disposedSender.EnqueueEncoded(PacketKinds.Chat, new byte[16], SendPriority.High));
    }

    [Fact]
    public async Task DataChannelSender_ConcurrentEnqueueAndDrain_NeverOverlapsTransportAndPreservesOrderAndRateLimit()
    {
        var codec = new JsonPacketCodec();
        var activeTransportCalls = 0;
        var maxConcurrentTransportCalls = 0;
        var sentIds = new List<int>();
        var sentTimes = new List<(long Ts, int Bytes)>();
        var failOnceForId = 7;
        var failedOnce = false;
        var gate = new object();

        var clockMs = 50_000L;
        using var sender = new DataChannelSender(codec, bytes =>
        {
            var concurrency = Interlocked.Increment(ref activeTransportCalls);
            try
            {
                int prevMax;
                do
                {
                    prevMax = Volatile.Read(ref maxConcurrentTransportCalls);
                    if (concurrency <= prevMax) break;
                }
                while (Interlocked.CompareExchange(ref maxConcurrentTransportCalls, concurrency, prevMax) != prevMax);

                // 故意短暂停留，放大并发排空竞态窗口（旧实现此处会并发进入多个 DrainOnceInternal）
                Thread.SpinWait(4000);

                var seq = BitConverter.ToInt32(bytes, 0);
                if (seq == failOnceForId && !failedOnce)
                {
                    failedOnce = true;
                    return false;
                }

                lock (gate)
                {
                    sentIds.Add(seq);
                    sentTimes.Add((Volatile.Read(ref clockMs), bytes.Length));
                }
                return true;
            }
            finally
            {
                Interlocked.Decrement(ref activeTransportCalls);
            }
        }, () => Volatile.Read(ref clockMs));

        sender.Start();

        // 连续入队 45 个 200B 有序包（超过 30 包/秒上限），并在发送期间持续并发入队与触发 DrainOnce
        const int totalPackets = 45;
        var producer = Task.Run(() =>
        {
            for (var i = 0; i < totalPackets; i++)
            {
                var buf = new byte[200];
                BitConverter.TryWriteBytes(buf, i);
                Assert.True(sender.EnqueueEncoded(PacketKinds.Chat, buf, SendPriority.High));
                if (i % 5 == 0)
                {
                    sender.DrainOnce();
                }
            }
        });

        // 模拟时钟推进（前 30 包在首个 1 秒窗口内，剩余 15 包在下一个 1 秒窗口内）
        await producer;
        var firstWindowDeadline = DateTime.UtcNow.AddSeconds(3);
        while (DateTime.UtcNow < firstWindowDeadline)
        {
            int count;
            lock (gate) count = sentIds.Count;
            if (count >= 30) break;
            await Task.Delay(15);
        }

        // 在第一个 1000ms 窗口内，绝对不能超过 30 包
        int countBeforeAdvance;
        lock (gate) countBeforeAdvance = sentIds.Count;
        Assert.InRange(countBeforeAdvance, 1, DataChannelSender.MaxPacketsPerSecond);

        // 推进虚拟时钟进入下一秒，等待剩余全部发完
        Interlocked.Add(ref clockMs, 1001);
        var doneDeadline = DateTime.UtcNow.AddSeconds(3);
        while (DateTime.UtcNow < doneDeadline)
        {
            int count;
            lock (gate) count = sentIds.Count;
            if (count >= totalPackets) break;
            await Task.Delay(15);
        }

        List<int> snapshotIds;
        List<(long Ts, int Bytes)> snapshotTimes;
        lock (gate)
        {
            snapshotIds = [.. sentIds];
            snapshotTimes = [.. sentTimes];
        }

        Assert.Equal(1, Volatile.Read(ref maxConcurrentTransportCalls));
        Assert.Equal(Enumerable.Range(0, totalPackets).ToList(), snapshotIds);

        // 验证任意 1000ms 滑动窗口内包数 <= 30 且字节数 <= 20KB
        for (var i = 0; i < snapshotTimes.Count; i++)
        {
            var windowEnd = snapshotTimes[i].Ts;
            var windowPackets = 0;
            var windowBytes = 0;
            for (var j = 0; j <= i; j++)
            {
                if (snapshotTimes[j].Ts >= windowEnd - 1000)
                {
                    windowPackets++;
                    windowBytes += snapshotTimes[j].Bytes;
                }
            }
            Assert.True(windowPackets <= DataChannelSender.MaxPacketsPerSecond);
            Assert.True(windowBytes <= DataChannelSender.MaxBytesPerSecond);
        }
    }

    [Fact]
    public async Task RoomSyncEngine_TracksPresenceOrder_Revisions_Offline_Expiry_Chat_AndIgnoresUnknownKinds()
    {
        var now = 5_000L;
        var codec = new JsonPacketCodec();
        var sentGate = new object();
        var sentPackets = new List<DcPacket>();
        using var sender = new DataChannelSender(codec, bytes =>
        {
            var pkt = codec.Decode(bytes);
            if (pkt is not null)
            {
                lock (sentGate)
                {
                    sentPackets.Add(pkt);
                }
            }
            return true;
        }, () => now);
        var cb = new FakeCallbacks();
        using var engine = new RoomSyncEngine("u_self", sender, codec, cb, () => now, () => now);

        engine.Start();
        engine.SendPresenceHeartbeat();
        sender.DrainOnce();
        lock (sentGate)
        {
            Assert.Contains(sentPackets, p => p.K == PacketKinds.Presence);
            sentPackets.Clear();
        }

        // 接收多位好友心跳并验证按 joinedAt ASC, uid ASC 排序 + peersRevision 严格单调递增
        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_b", now, new PresenceData("B", 1, 2_000L, null)));
        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_c", now, new PresenceData("C", 2, 1_000L, null)));
        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_a", now, new PresenceData("A", 0, 1_000L, "streamA")));

        var peers = engine.GetPeersSnapshot();
        Assert.Equal(["u_a", "u_c", "u_b"], peers.Select(p => p.Uid).ToList());
        Assert.Equal("streamA", peers[0].LiveStream);

        // 实时聊天报文分发 + 空白昵称与越界头像清洗
        var rawChat = """
            {
              "v": 1,
              "k": "chat",
              "uid": "u_a",
              "ts": 5500,
              "d": {
                "id": "01JEXX9K2M8F3A001",
                "name": "   ",
                "avatar": 999,
                "type": "text",
                "body": {"text": "冲锋::heart::"}
              }
            }
            """;
        await engine.OnRawPacketAsync(Encoding.UTF8.GetBytes(rawChat));
        var incoming = Assert.Single(cb.IncomingChats);
        Assert.Equal("01JEXX9K2M8F3A001", incoming.Id);
        Assert.Equal("好友", incoming.Name);
        Assert.Equal(ProtocolConstants.MaxAvatarId, incoming.Avatar);
        Assert.Equal("冲锋::heart::", incoming.TryGetTextBody()?.Text);

        // 未知报文类型（含历史遗留 sync_req / sync_res 或未来扩展）必须静默忽略，不产生任何应答包
        var legacySyncReq = """{"v":1,"k":"sync_req","uid":"u_a","ts":5600,"d":{"reqId":"s1","targetUid":"u_self","sinceTs":0,"limit":50}}""";
        var futurePacket = """{"v":1,"k":"reaction_v2","uid":"u_a","ts":5601,"d":{"emoji":"heart"}}""";
        await engine.OnRawPacketAsync(Encoding.UTF8.GetBytes(legacySyncReq));
        await engine.OnRawPacketAsync(Encoding.UTF8.GetBytes(futurePacket));
        sender.DrainOnce();
        lock (sentGate)
        {
            Assert.DoesNotContain(sentPackets, p => p.K != PacketKinds.Presence);
        }
        Assert.Single(cb.IncomingChats);

        // 远端离线立即清理
        engine.OnRemoteUserOffline("u_c");
        Assert.Equal(["u_a", "u_b"], engine.GetPeersSnapshot().Select(p => p.Uid).ToList());

        // 超过 10 秒未收到心跳清理在线与直播状态
        now += RoomSyncEngine.PeerTimeoutMs + 1L;
        engine.PruneExpiredPeers();
        Assert.Empty(engine.GetPeersSnapshot());

        // 验证 peersRevision 严格单调递增
        Assert.True(cb.PeersRevisions.Count >= 5);
        for (var i = 1; i < cb.PeersRevisions.Count; i++)
        {
            Assert.True(cb.PeersRevisions[i] > cb.PeersRevisions[i - 1]);
        }
    }

    [Fact]
    public async Task RoomSyncEngine_UsesMonotonicClockForExpiry_AndSkipsRedundantEmitOnUnchangedHeartbeat()
    {
        var wallMs = 1_765_800_000_000L;
        var monoMs = 10_000L;
        var codec = new JsonPacketCodec();
        using var sender = new DataChannelSender(codec, _ => true, () => monoMs);
        var cb = new FakeCallbacks();
        using var engine = new RoomSyncEngine("u_self", sender, codec, cb, () => wallMs, () => monoMs);
        engine.Start();

        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_a", wallMs, new PresenceData("Alice", 2, 1000L, null)));
        Assert.Single(cb.PeersRevisions);

        // 3 秒后续期心跳且字段未变化：不应触发冗余 OnPeersChanged
        monoMs += 3_000L;
        wallMs += 3_000L;
        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_a", wallMs, new PresenceData("Alice", 2, 1000L, null)));
        Assert.Single(cb.PeersRevisions);

        // 墙钟大幅向前跳变 1 小时，单调时钟未超 10 秒：成员不得误掉线
        wallMs += 3_600_000L;
        monoMs += 5_000L;
        engine.PruneExpiredPeers();
        Assert.Single(engine.GetPeersSnapshot());
        Assert.Single(cb.PeersRevisions);

        // 字段变化（开播）时立即触发新一轮刷新
        await engine.OnRawPacketAsync(codec.Encode(1, PacketKinds.Presence, "u_a", wallMs, new PresenceData("Alice", 2, 1000L, "u_a")));
        Assert.Equal(2, cb.PeersRevisions.Count);
        Assert.Equal("u_a", cb.LastPeers[0].LiveStream);

        // 单调时钟超过 10 秒后正常清理
        monoMs += RoomSyncEngine.PeerTimeoutMs + 1L;
        engine.PruneExpiredPeers();
        Assert.Empty(engine.GetPeersSnapshot());
        Assert.Equal(3, cb.PeersRevisions.Count);
    }

    [Fact]
    public void DataChannelSender_DropsFailedPresenceImmediately_AndCapsChatRetries()
    {
        var now = 1_000L;
        var codec = new JsonPacketCodec();
        var attempts = 0;
        using var sender = new DataChannelSender(codec, _ =>
        {
            attempts++;
            return false;
        }, () => now);

        // 1) presence 失败直接丢弃，不重插队首
        Assert.True(sender.Enqueue(1, PacketKinds.Presence, "u1", now, new PresenceData("A", 0, 100L, null), SendPriority.Normal));
        Assert.Equal(0, sender.DrainOnce());
        Assert.Equal(1, attempts);
        Assert.Equal(0, sender.PendingCount);

        // 2) chat 最多重试 MaxSendRetries 次后放弃，不永久阻塞队头
        attempts = 0;
        Assert.True(sender.Enqueue(1, PacketKinds.Chat, "u1", now, new ChatData("m1", "A", 0, ChatTypes.Text, codec.SerializeToElement(new TextBody("hi"))), SendPriority.High));
        for (var i = 0; i < DataChannelSender.MaxSendRetries; i++)
        {
            Assert.Equal(0, sender.DrainOnce());
        }
        Assert.Equal(DataChannelSender.MaxSendRetries, attempts);
        Assert.Equal(0, sender.PendingCount);
    }

    [Fact]
    public void UserProfileStore_AtomicallyPersistsSanitizesAndRecoversFromCorruption()
    {
        var dir = Path.Combine(Path.GetTempPath(), $"gua_profile_test_{Guid.NewGuid():N}");
        var profilePath = Path.Combine(dir, "user_profile.json");
        try
        {
            // 1) 首次创建并持久化
            UserProfile created;
            using (var store = new UserProfileStore(profilePath))
            {
                created = store.LoadOrCreateProfile();
                Assert.StartsWith("u_", created.Uid);
                Assert.InRange(created.AvatarId, 0, ProtocolConstants.MaxAvatarId);
                Assert.True(created.DefaultMicOn);
                Assert.True(File.Exists(profilePath));

                var updated = created with
                {
                    Nickname = "  老王测试昵称超过十六个字符需要截断  ",
                    AvatarId = 99,
                    DefaultMicOn = false,
                    VoiceVolume = 3.5f,
                    LiveVolume = 0.55f,
                    LiveMuted = true,
                };
                store.SaveProfile(updated);
            }

            // 2) 重新打开读取并验证清洗钳位与字段完整
            using (var store = new UserProfileStore(profilePath))
            {
                var reloaded = store.LoadOrCreateProfile();
                Assert.Equal(created.Uid, reloaded.Uid);
                Assert.Equal(16, reloaded.Nickname.Length);
                Assert.Equal(ProtocolConstants.MaxAvatarId, reloaded.AvatarId);
                Assert.False(reloaded.DefaultMicOn);
                Assert.Equal(2.0f, reloaded.VoiceVolume);
                Assert.Equal(0.55f, reloaded.LiveVolume);
                Assert.True(reloaded.LiveMuted);
            }

            // 3) 多线程并发原子写不留临时文件且文件内容始终合法 JSON
            using (var store = new UserProfileStore(profilePath))
            {
                Parallel.For(0, 24, i =>
                {
                    store.SaveProfile(new UserProfile(
                        Uid: created.Uid,
                        Nickname: $"用户{i}",
                        AvatarId: i % 36,
                        DefaultMicOn: i % 2 == 0,
                        VoiceVolume: 1.0f,
                        LiveVolume: 0.5f,
                        LiveMuted: false));
                });

                var afterConcurrent = store.LoadOrCreateProfile();
                Assert.Equal(created.Uid, afterConcurrent.Uid);
                Assert.StartsWith("用户", afterConcurrent.Nickname);
                Assert.Empty(Directory.GetFiles(dir, "*.tmp"));
            }

            // 4) 损坏 JSON 时安全重建而不崩溃
            File.WriteAllText(profilePath, "{broken json");
            using (var store = new UserProfileStore(profilePath))
            {
                var recovered = store.LoadOrCreateProfile();
                Assert.StartsWith("u_", recovered.Uid);
                Assert.InRange(recovered.AvatarId, 0, ProtocolConstants.MaxAvatarId);
            }

            // 5) Dispose 后抛出 ObjectDisposedException
            var disposedStore = new UserProfileStore(profilePath);
            disposedStore.Dispose();
            Assert.Throws<ObjectDisposedException>(() => disposedStore.LoadOrCreateProfile());
            Assert.Throws<ObjectDisposedException>(() => disposedStore.SaveProfile(created));
        }
        finally
        {
            if (Directory.Exists(dir)) Directory.Delete(dir, recursive: true);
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
}
