using System.Text.Json;
using System.Text.Json.Serialization;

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

    private readonly Dictionary<int, AvatarEntry> _avatarById;
    private readonly Dictionary<string, EmojiEntry> _emojiByCode;

    private SharedAssetsCatalog(
        string sharedRootDir,
        IReadOnlyList<AvatarCategory> avatarCategories,
        IReadOnlyList<AvatarEntry> avatars,
        IReadOnlyList<EmojiEntry> emojis)
    {
        SharedRootDir = sharedRootDir;
        AvatarCategories = avatarCategories;
        Avatars = avatars;
        Emojis = emojis;
        _avatarById = avatars.ToDictionary(a => a.Id);
        _emojiByCode = emojis.ToDictionary(e => e.Code, StringComparer.Ordinal);
    }

    public static SharedAssetsCatalog LoadFromDirectory(string sharedRootDir)
    {
        var avatarManifestPath = Path.Combine(sharedRootDir, "avatars", "manifest.json");
        var emojiManifestPath = Path.Combine(sharedRootDir, "emojis", "manifest.json");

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

        var categories = avatarManifest?.Categories ?? [new AvatarCategory("all", "全部")];
        var avatars = avatarManifest?.Avatars ?? [];
        var emojis = emojiManifest?.Emojis ?? [];
        return new SharedAssetsCatalog(sharedRootDir, categories, avatars, emojis);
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
}
