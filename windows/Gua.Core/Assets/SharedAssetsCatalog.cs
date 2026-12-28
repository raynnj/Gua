using System.Text.Json;
using System.Text.Json.Serialization;

using Gua.Core.Protocol;

namespace Gua.Core.Assets;

public sealed record AvatarCategory(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("label")] string Label);

public sealed record AvatarEntry(
    [property: JsonPropertyName("id")] int Id,
    [property: JsonPropertyName("label")] string Name,
    [property: JsonPropertyName("category")] string Category,
    [property: JsonPropertyName("file")] string File,
    [property: JsonPropertyName("bg")] string Bg);

public sealed record AvatarManifest(
    [property: JsonPropertyName("version")] int Version,
    [property: JsonPropertyName("categories")] List<AvatarCategory> Categories,
    [property: JsonPropertyName("avatars")] List<AvatarEntry> Avatars);

public sealed record EmojiEntry(
    [property: JsonPropertyName("code")] string Code,
    [property: JsonPropertyName("label")] string Label,
    [property: JsonPropertyName("file")] string File,
    [property: JsonPropertyName("animated")] bool Animated);

public sealed record EmojiManifest(
    [property: JsonPropertyName("version")] int Version,
    [property: JsonPropertyName("syntax")] string Syntax,
    [property: JsonPropertyName("animated")] bool Animated,
    [property: JsonPropertyName("emojis")] List<EmojiEntry> Emojis);

public sealed record GameManifestEntry(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("subtitle")] string Subtitle,
    [property: JsonPropertyName("category")] string Category,
    [property: JsonPropertyName("minPlayers")] int MinPlayers,
    [property: JsonPropertyName("maxPlayers")] int MaxPlayers,
    [property: JsonPropertyName("entry")] string Entry,
    [property: JsonPropertyName("icon")] string Icon);

public sealed record GameManifest(
    [property: JsonPropertyName("version")] int Version,
    [property: JsonPropertyName("games")] List<GameManifestEntry> Games);

public sealed record ActiveGameMember(string Uid, string Name, int AvatarId, string Role);

public sealed record ActiveGameTable(
    string Sid,
    string Gid,
    string GameName,
    string HostUid,
    string Phase,
    int MinPlayers,
    int MaxPlayers,
    IReadOnlyList<ActiveGameMember> Players,
    int SpectatorCount)
{
    public bool CanJoinAsPlayer =>
        string.Equals(Phase, GamePhases.Lobby, StringComparison.Ordinal) && Players.Count < MaxPlayers;
}

public sealed record VoiceIsolationPolicy(
    IReadOnlySet<string>? AllowedUids,
    IReadOnlySet<string> MutedUids);

public sealed class SharedAssetsCatalog
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    public string SharedRootDir { get; }
    public IReadOnlyList<AvatarCategory> AvatarCategories { get; }
    public IReadOnlyList<AvatarEntry> Avatars { get; }
    public IReadOnlyList<EmojiEntry> Emojis { get; }
    public IReadOnlyList<GameManifestEntry> Games { get; }

    private readonly Dictionary<int, AvatarEntry> _avatarById;
    private readonly Dictionary<string, EmojiEntry> _emojiByCode;
    private readonly Dictionary<string, GameManifestEntry> _gameById;

    private SharedAssetsCatalog(
        string sharedRootDir,
        IReadOnlyList<AvatarCategory> avatarCategories,
        IReadOnlyList<AvatarEntry> avatars,
        IReadOnlyList<EmojiEntry> emojis,
        IReadOnlyList<GameManifestEntry> games)
    {
        SharedRootDir = sharedRootDir;
        AvatarCategories = avatarCategories;
        Avatars = avatars;
        Emojis = emojis;
        Games = games;
        _avatarById = avatars.ToDictionary(a => a.Id);
        _emojiByCode = emojis.ToDictionary(e => e.Code, StringComparer.Ordinal);
        _gameById = games.ToDictionary(g => g.Id, StringComparer.Ordinal);
    }

    public static SharedAssetsCatalog LoadFromDirectory(string sharedRootDir)
    {
        var avatarManifestPath = Path.Combine(sharedRootDir, "avatars", "manifest.json");
        var emojiManifestPath = Path.Combine(sharedRootDir, "emojis", "manifest.json");
        var gameManifestPath = Path.Combine(sharedRootDir, "games", "manifest.json");

        AvatarManifest? avatarManifest = null;
        if (File.Exists(avatarManifestPath))
        {
            avatarManifest = JsonSerializer.Deserialize<AvatarManifest>(File.ReadAllText(avatarManifestPath), JsonOptions);
        }

        EmojiManifest? emojiManifest = null;
        if (File.Exists(emojiManifestPath))
        {
            emojiManifest = JsonSerializer.Deserialize<EmojiManifest>(File.ReadAllText(emojiManifestPath), JsonOptions);
        }

        GameManifest? gameManifest = null;
        if (File.Exists(gameManifestPath))
        {
            gameManifest = JsonSerializer.Deserialize<GameManifest>(File.ReadAllText(gameManifestPath), JsonOptions);
        }

        var categories = avatarManifest?.Categories ?? [new AvatarCategory("all", "全部")];
        var avatars = avatarManifest?.Avatars ?? [];
        var emojis = emojiManifest?.Emojis ?? [];
        var games = gameManifest?.Games ?? [];
        return new SharedAssetsCatalog(sharedRootDir, categories, avatars, emojis, games);
    }

    public AvatarEntry? GetAvatar(int id)
    {
        var clamped = Math.Clamp(id, 0, 35);
        return _avatarById.TryGetValue(clamped, out var entry)
            ? entry
            : Avatars.FirstOrDefault();
    }

    public string? GetAvatarFilePath(int id)
    {
        var entry = GetAvatar(id);
        return entry is null ? null : Path.Combine(SharedRootDir, "avatars", entry.File);
    }

    public EmojiEntry? GetEmoji(string code) =>
        _emojiByCode.TryGetValue(code, out var entry) ? entry : null;

    public string? GetEmojiFilePath(string code)
    {
        var entry = GetEmoji(code);
        return entry is null ? null : Path.Combine(SharedRootDir, "emojis", entry.File);
    }

    public GameManifestEntry? GetGame(string gid) =>
        _gameById.TryGetValue(gid, out var entry) ? entry : null;

    public static IReadOnlyList<ActiveGameTable> AggregateActiveTables(
        string selfUid,
        string selfName,
        int selfAvatar,
        PresenceGameData? selfGame,
        IEnumerable<PeerPresence> peers,
        IReadOnlyList<GameManifestEntry> catalog)
    {
        var byId = catalog.ToDictionary(g => g.Id, StringComparer.Ordinal);
        var participants = new List<(string Uid, string Name, int Avatar, PeerGameUi Game)>();
        if (selfGame is not null && !string.IsNullOrWhiteSpace(selfUid))
        {
            participants.Add((selfUid, selfName, selfAvatar, new PeerGameUi(selfGame.Sid, selfGame.Gid, selfGame.Role, selfGame.Phase)));
        }
        foreach (var peer in peers)
        {
            if (peer.Game is not null)
            {
                participants.Add((peer.Uid, peer.Name, peer.Avatar, peer.Game));
            }
        }

        var result = new List<ActiveGameTable>();
        foreach (var group in participants.GroupBy(p => p.Game.Sid, StringComparer.Ordinal))
        {
            var list = group.ToList();
            var host = list.FirstOrDefault(p => string.Equals(p.Game.Role, GameRoles.Host, StringComparison.Ordinal));
            if (string.IsNullOrEmpty(host.Uid)) continue;

            byId.TryGetValue(host.Game.Gid, out var meta);
            var players = list
                .Where(p => !string.Equals(p.Game.Role, GameRoles.Spec, StringComparison.Ordinal))
                .OrderBy(p => string.Equals(p.Game.Role, GameRoles.Host, StringComparison.Ordinal) ? 0 : 1)
                .ThenBy(p => p.Uid, StringComparer.Ordinal)
                .Select(p => new ActiveGameMember(p.Uid, p.Name, p.Avatar, p.Game.Role))
                .ToList();
            var specCount = list.Count(p => string.Equals(p.Game.Role, GameRoles.Spec, StringComparison.Ordinal));

            result.Add(new ActiveGameTable(
                Sid: host.Game.Sid,
                Gid: host.Game.Gid,
                GameName: meta?.Name ?? host.Game.Gid,
                HostUid: host.Uid,
                Phase: host.Game.Phase,
                MinPlayers: meta?.MinPlayers ?? 2,
                MaxPlayers: meta?.MaxPlayers ?? 5,
                Players: players,
                SpectatorCount: specCount));
        }

        result.Sort((a, b) => string.CompareOrdinal(a.Sid, b.Sid));
        return result;
    }

    public static VoiceIsolationPolicy ComputeVoiceIsolation(
        string? activeSid,
        IEnumerable<PeerPresence> peers)
    {
        if (string.IsNullOrWhiteSpace(activeSid))
        {
            var muted = peers
                .Where(p => p.Game is not null)
                .Select(p => p.Uid)
                .ToHashSet(StringComparer.Ordinal);
            return new VoiceIsolationPolicy(AllowedUids: null, MutedUids: muted);
        }

        var allowed = peers
            .Where(p => string.Equals(p.Game?.Sid, activeSid, StringComparison.Ordinal))
            .Select(p => p.Uid)
            .ToHashSet(StringComparer.Ordinal);
        return new VoiceIsolationPolicy(AllowedUids: allowed, MutedUids: new HashSet<string>(StringComparer.Ordinal));
    }
}
