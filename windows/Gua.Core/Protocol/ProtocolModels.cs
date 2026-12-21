using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Gua.Core.Protocol;

public static class ProtocolConstants
{
    public const int Version = 1;
    public const int MaxAvatarId = 35;
}

public static class PacketKinds
{
    public const string Presence = "presence";
    public const string Chat = "chat";
    public const string SyncReq = "sync_req";
    public const string SyncRes = "sync_res";
}

public static class ChatTypes
{
    public const string Text = "text";
    public const string File = "file";
}

public static class FileKinds
{
    public const string Image = "image";
    public const string Gif = "gif";
    public const string Video = "video";
    public const string File = "file";
}

public sealed record DcPacket(
    [property: JsonPropertyName("v")] int V,
    [property: JsonPropertyName("k")] string K,
    [property: JsonPropertyName("uid")] string Uid,
    [property: JsonPropertyName("ts")] long Ts,
    [property: JsonPropertyName("d")] JsonElement D);

public sealed record PresenceData(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("avatar")] int Avatar,
    [property: JsonPropertyName("joinedAt")] long JoinedAt,
    [property: JsonPropertyName("liveStream")] string? LiveStream = null);

public sealed record TextBody(
    [property: JsonPropertyName("text")] string Text);

public sealed record FileBody(
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("url")] string Url,
    [property: JsonPropertyName("fileName")] string FileName,
    [property: JsonPropertyName("mime")] string? Mime = null,
    [property: JsonPropertyName("size")] long Size = 0,
    [property: JsonPropertyName("w")] int? W = null,
    [property: JsonPropertyName("h")] int? H = null,
    [property: JsonPropertyName("dur")] int? Dur = null);

public sealed record ChatData(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("avatar")] int Avatar,
    [property: JsonPropertyName("type")] string Type,
    [property: JsonPropertyName("body")] JsonElement Body);

public sealed record ChatItem(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("uid")] string Uid,
    [property: JsonPropertyName("ts")] long Ts,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("avatar")] int Avatar,
    [property: JsonPropertyName("type")] string Type,
    [property: JsonPropertyName("body")] JsonElement Body)
{
    public TextBody? TryGetTextBody()
    {
        if (!string.Equals(Type, ChatTypes.Text, StringComparison.Ordinal)) return null;
        try
        {
            return Body.Deserialize<TextBody>(JsonPacketCodec.SerializerOptions);
        }
        catch
        {
            return null;
        }
    }

    public FileBody? TryGetFileBody()
    {
        if (!string.Equals(Type, ChatTypes.File, StringComparison.Ordinal)) return null;
        try
        {
            return Body.Deserialize<FileBody>(JsonPacketCodec.SerializerOptions);
        }
        catch
        {
            return null;
        }
    }
}

public sealed record SyncReqData(
    [property: JsonPropertyName("reqId")] string ReqId,
    [property: JsonPropertyName("targetUid")] string TargetUid,
    [property: JsonPropertyName("sinceTs")] long SinceTs,
    [property: JsonPropertyName("limit")] int Limit);

public sealed record SyncResData(
    [property: JsonPropertyName("reqId")] string ReqId,
    [property: JsonPropertyName("toUid")] string ToUid,
    [property: JsonPropertyName("idx")] int Idx,
    [property: JsonPropertyName("tot")] int Tot,
    [property: JsonPropertyName("items")] List<ChatItem> Items);

/// <summary>
/// 报文编解码抽象，默认使用 UTF-8 JSON（忽略未知字段），预留切换二进制（如 Protobuf）扩展点。
/// </summary>
public interface IPacketCodec
{
    byte[] Encode<TPayload>(int version, string kind, string uid, long ts, TPayload payload);
    byte[] EncodePacket(DcPacket packet);
    DcPacket? Decode(ReadOnlySpan<byte> bytes);
    TPayload? DecodePayload<TPayload>(JsonElement element);
    JsonElement SerializeToElement<T>(T value);
}

public sealed class JsonPacketCodec : IPacketCodec
{
    public static readonly JsonSerializerOptions SerializerOptions = new()
    {
        PropertyNameCaseInsensitive = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.Never,
        ReadCommentHandling = JsonCommentHandling.Skip,
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    public byte[] Encode<TPayload>(int version, string kind, string uid, long ts, TPayload payload)
    {
        var element = JsonSerializer.SerializeToElement(payload, SerializerOptions);
        var packet = new DcPacket(version, kind, uid, ts, element);
        return EncodePacket(packet);
    }

    public byte[] EncodePacket(DcPacket packet)
    {
        var json = JsonSerializer.Serialize(packet, SerializerOptions);
        return Encoding.UTF8.GetBytes(json);
    }

    public DcPacket? Decode(ReadOnlySpan<byte> bytes)
    {
        if (bytes.IsEmpty) return null;
        try
        {
            var packet = JsonSerializer.Deserialize<DcPacket>(bytes, SerializerOptions);
            if (packet is null || string.IsNullOrWhiteSpace(packet.K) || string.IsNullOrWhiteSpace(packet.Uid))
            {
                return null;
            }
            if (packet.D.ValueKind != JsonValueKind.Object)
            {
                return null;
            }
            return packet;
        }
        catch
        {
            return null;
        }
    }

    public TPayload? DecodePayload<TPayload>(JsonElement element)
    {
        try
        {
            return element.Deserialize<TPayload>(SerializerOptions);
        }
        catch
        {
            return default;
        }
    }

    public JsonElement SerializeToElement<T>(T value) =>
        JsonSerializer.SerializeToElement(value, SerializerOptions);
}
