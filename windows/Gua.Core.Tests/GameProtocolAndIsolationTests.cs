using Gua.Core.Assets;
using Gua.Core.Protocol;
using Xunit;

namespace Gua.Core.Tests;

public sealed class GameProtocolAndIsolationTests
{
    private readonly JsonPacketCodec _codec = new();

    private sealed class CapturingCallbacks(
        Func<PresenceData> selfPresence,
        Action<IReadOnlyList<PeerPresence>, long>? onPeers = null,
        Action<string, long, GameData>? onGame = null,
        Action<string, string, int>? onRev = null) : IRoomSyncCallbacks
    {
        public PresenceData GetSelfPresence() => selfPresence();
        public Task OnIncomingChatAsync(ChatItem item) => Task.CompletedTask;
        public void OnPeersChanged(IReadOnlyList<PeerPresence> peers, long peersRevision) => onPeers?.Invoke(peers, peersRevision);
        public Task OnIncomingGameAsync(string fromUid, long ts, GameData data)
        {
            onGame?.Invoke(fromUid, ts, data);
            return Task.CompletedTask;
        }
        public void OnGamePresenceRev(string hostUid, string sid, int rev) => onRev?.Invoke(hostUid, sid, rev);
    }

    [Fact]
    public async Task PresenceGameRevDoesNotTriggerRedundantPeerUiUpdates()
    {
        using var sender = new DataChannelSender(_codec, _ => true);
        var peerUpdates = 0;
        var revLog = new List<(string Host, string Sid, int Rev)>();
        using var engine = new RoomSyncEngine(
            myUid: "u_me",
            sender: sender,
            codec: _codec,
            callbacks: new CapturingCallbacks(
                selfPresence: () => new PresenceData("我", 0, 1),
                onPeers: (_, _) => peerUpdates++,
                onRev: (h, s, r) => revLog.Add((h, s, r))));
        engine.Start();

        var p1 = _codec.Encode(1, PacketKinds.Presence, "u_host", 1000, new PresenceData(
            "老王", 1, 100, null, new PresenceGameData("g_111", "liars_dice", GameRoles.Host, GamePhases.Playing, 3)));
        await engine.OnRawPacketAsync(p1);
        Assert.Equal(1, peerUpdates);

        var p2 = _codec.Encode(1, PacketKinds.Presence, "u_host", 4000, new PresenceData(
            "老王", 1, 100, null, new PresenceGameData("g_111", "liars_dice", GameRoles.Host, GamePhases.Playing, 4)));
        await engine.OnRawPacketAsync(p2);
        Assert.Equal(1, peerUpdates);
        Assert.Equal([("u_host", "g_111", 3), ("u_host", "g_111", 4)], revLog);
    }

    [Fact]
    public async Task GameOpenAndCloseImmediatelyUpdatePeerSubRoomState()
    {
        using var sender = new DataChannelSender(_codec, _ => true);
        var receivedGames = new List<GameData>();
        using var engine = new RoomSyncEngine(
            myUid: "u_me",
            sender: sender,
            codec: _codec,
            callbacks: new CapturingCallbacks(
                selfPresence: () => new PresenceData("我", 0, 1),
                onGame: (_, _, g) => receivedGames.Add(g)));
        engine.Start();

        await engine.OnRawPacketAsync(_codec.Encode(1, PacketKinds.Presence, "u_host", 1000, new PresenceData("老王", 0, 100)));
        Assert.Null(engine.GetPeersSnapshot()[0].Game);

        await engine.OnRawPacketAsync(_codec.Encode(1, PacketKinds.Game, "u_host", 1200,
            new GameData("g_aaa", "liars_dice", GameSubTypes.Open, null, 1, null, null)));
        Assert.Equal("g_aaa", engine.GetPeersSnapshot()[0].Game?.Sid);
        Assert.Single(receivedGames);

        await engine.OnRawPacketAsync(_codec.Encode(1, PacketKinds.Game, "u_host", 1500,
            new GameData("g_aaa", "liars_dice", GameSubTypes.Close)));
        Assert.Null(engine.GetPeersSnapshot()[0].Game);
        Assert.Equal(2, receivedGames.Count);
    }

    [Fact]
    public void AggregatesMultipleTablesAndComputesSubRoomVoiceIsolation()
    {
        var catalog = new List<GameManifestEntry>
        {
            new("liars_dice", "大话骰", "", "dice", 2, 5, "liars_dice/index.html", "liars_dice/icon.svg"),
            new("gomoku", "五子棋", "", "board", 2, 2, "gomoku/index.html", "gomoku/icon.svg"),
        };
        var peers = new List<PeerPresence>
        {
            new("u_1", "老王", 0, 1, null, new PeerGameUi("g_a", "liars_dice", GameRoles.Host, GamePhases.Lobby)),
            new("u_2", "阿瓜", 1, 2, null, new PeerGameUi("g_a", "liars_dice", GameRoles.Player, GamePhases.Lobby)),
            new("u_3", "小明", 2, 3, null, new PeerGameUi("g_b", "gomoku", GameRoles.Host, GamePhases.Playing)),
            new("u_4", "小红", 3, 4, null, new PeerGameUi("g_b", "gomoku", GameRoles.Player, GamePhases.Playing)),
            new("u_5", "阿强", 4, 5, null, null),
        };

        var tables = SharedAssetsCatalog.AggregateActiveTables("u_me", "我", 5, null, peers, catalog);
        Assert.Equal(2, tables.Count);
        Assert.True(tables[0].CanJoinAsPlayer);
        Assert.False(tables[1].CanJoinAsPlayer);

        var outer = SharedAssetsCatalog.ComputeVoiceIsolation(null, peers);
        Assert.Null(outer.AllowedUids);
        Assert.Equal(new HashSet<string> { "u_1", "u_2", "u_3", "u_4" }, outer.MutedUids);

        var sub = SharedAssetsCatalog.ComputeVoiceIsolation("g_a", peers);
        Assert.Equal(new HashSet<string> { "u_1", "u_2" }, sub.AllowedUids);
    }

    [Fact]
    public void LoadsRealSharedGamesManifestAndValidatesSubRoomChatLimit()
    {
        var repoRoot = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "..", "..", "..", ".."));
        var sharedDir = Path.Combine(repoRoot, "shared");
        var catalog = SharedAssetsCatalog.LoadFromDirectory(sharedDir);
        Assert.Contains(catalog.Games, g => g.Id == "liars_dice");

        Assert.True(MessageValidator.ValidateGameChatMessage("这把肯定吹牛::doge::").Ok);
        Assert.False(MessageValidator.ValidateGameChatMessage(new string('你', 200)).Ok);
    }
}
