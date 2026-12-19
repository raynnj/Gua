using System.Text;
using System.Text.Json;
using Gua.Core.Assets;
using Gua.Core.Protocol;
using Xunit;

namespace Gua.Core.Tests;

public sealed class ProtocolAndValidatorTests
{
    private static string FindRepoRoot()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null)
        {
            if (Directory.Exists(Path.Combine(dir.FullName, "shared", "protocol-fixtures")))
            {
                return dir.FullName;
            }
            dir = dir.Parent;
        }
        throw new DirectoryNotFoundException("Could not locate Gua repository root.");
    }

    [Fact]
    public void SharedFixtures_DecodeAndRoundTrip_AllPackets()
    {
        var fixturePath = Path.Combine(FindRepoRoot(), "shared", "protocol-fixtures", "valid_packets.json");
        using var doc = JsonDocument.Parse(File.ReadAllText(fixturePath));
        var codec = new JsonPacketCodec();

        foreach (var prop in doc.RootElement.EnumerateObject())
        {
            var rawBytes = Encoding.UTF8.GetBytes(prop.Value.GetRawText());
            var packet = codec.Decode(rawBytes);
            Assert.NotNull(packet);
            Assert.Equal(ProtocolConstants.Version, packet.V);

            switch (packet.K)
            {
                case PacketKinds.Presence:
                    var p = codec.DecodePayload<PresenceData>(packet.D);
                    Assert.NotNull(p);
                    Assert.InRange(p.Avatar, 0, ProtocolConstants.MaxAvatarId);
                    break;
                case PacketKinds.Chat:
                    var c = codec.DecodePayload<ChatData>(packet.D);
                    Assert.NotNull(c);
                    Assert.False(string.IsNullOrWhiteSpace(c.Id));
                    break;
                case PacketKinds.SyncReq:
                    var req = codec.DecodePayload<SyncReqData>(packet.D);
                    Assert.NotNull(req);
                    Assert.Equal("u_8f3a", req.TargetUid);
                    break;
                case PacketKinds.SyncRes:
                    var res = codec.DecodePayload<SyncResData>(packet.D);
                    Assert.NotNull(res);
                    Assert.Single(res.Items);
                    break;
            }

            var reencoded = codec.EncodePacket(packet);
            Assert.True(reencoded.Length <= MessageValidator.MaxPacketUtf8Bytes);
        }
    }

    [Fact]
    public void Decoder_IgnoresUnknownFields()
    {
        var codec = new JsonPacketCodec();
        var raw = """{"v":1,"k":"presence","uid":"u_1","ts":123,"futureHeader":true,"d":{"name":"A","avatar":2,"joinedAt":100,"liveStream":null,"extraField":"ignored"}}""";
        var packet = codec.Decode(Encoding.UTF8.GetBytes(raw));
        Assert.NotNull(packet);
        var presence = codec.DecodePayload<PresenceData>(packet.D);
        Assert.NotNull(presence);
        Assert.Equal("A", presence.Name);
        Assert.Equal(2, presence.Avatar);
    }

    [Fact]
    public void Utf8Validator_CountsBytesNotChars_AndTrimsSafely()
    {
        // 226 Chinese chars * 3 bytes = 678 <= 680; 227 * 3 = 681 > 680
        var okCjk = new string('瓜', 226);
        var tooLongCjk = new string('瓜', 227);
        Assert.True(MessageValidator.ValidateTextMessage(okCjk).Ok);
        Assert.False(MessageValidator.ValidateTextMessage(tooLongCjk).Ok);
        Assert.Equal(TextValidationError.TooLong, MessageValidator.ValidateTextMessage(tooLongCjk).Error);

        // 4-byte emoji surrogate pairs must never split mid-codepoint
        var emojis = string.Concat(Enumerable.Repeat("🔥", 171)); // 171 * 4 = 684 bytes
        var trimmed = MessageValidator.TrimToUtf8Bytes(emojis, MessageValidator.MaxTextUtf8Bytes);
        Assert.Equal(680, MessageValidator.GetUtf8ByteLength(trimmed));
        Assert.Equal(170, trimmed.EnumerateRunes().Count());
    }

    [Fact]
    public void EmojiTokenizer_ParsesInlineAndSingleEmoji()
    {
        Assert.Equal("heart", MessageValidator.ExtractSingleEmojiCode("  ::heart::  "));
        Assert.Null(MessageValidator.ExtractSingleEmojiCode("hi ::heart::"));
        Assert.Null(MessageValidator.ExtractSingleEmojiCode("::a:: ::b::"));

        var segments = MessageValidator.TokenizeEmojiText("快上线::heart::冲::gg_1::!");
        Assert.Equal(5, segments.Count);
        Assert.Equal(new PlainTextSegment("快上线"), segments[0]);
        Assert.Equal(new EmojiSegment("heart", "::heart::"), segments[1]);
        Assert.Equal(new PlainTextSegment("冲"), segments[2]);
        Assert.Equal(new EmojiSegment("gg_1", "::gg_1::"), segments[3]);
        Assert.Equal(new PlainTextSegment("!"), segments[4]);
    }

    [Fact]
    public void SharedAssetsCatalog_LoadsAll36AvatarsAnd68Emojis()
    {
        var sharedDir = Path.Combine(FindRepoRoot(), "shared");
        var catalog = SharedAssetsCatalog.LoadFromDirectory(sharedDir);

        Assert.Equal(36, catalog.Avatars.Count);
        Assert.Equal(68, catalog.Emojis.Count);
        Assert.True(File.Exists(catalog.GetAvatarFilePath(0)));
        Assert.True(File.Exists(catalog.GetAvatarFilePath(35)));
        Assert.True(File.Exists(catalog.GetEmojiFilePath("heart")));
    }
}
