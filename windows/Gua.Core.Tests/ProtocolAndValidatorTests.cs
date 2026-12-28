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
                case PacketKinds.Game:
                    var g = codec.DecodePayload<GameData>(packet.D);
                    Assert.NotNull(g);
                    Assert.False(string.IsNullOrWhiteSpace(g.Sid));
                    Assert.False(string.IsNullOrWhiteSpace(g.Gid));
                    Assert.False(string.IsNullOrWhiteSpace(g.T));
                    break;
                default:
                    Assert.Fail($"Unexpected fixture packet kind: {packet.K}");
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

    [Fact]
    public void FileBody_DeserializesWhenMimeIsNullOrOmitted()
    {
        var codec = new JsonPacketCodec();

        var withNullMime = """{"kind":"file","url":"https://cdn.example.com/a.bin","fileName":"a.bin","mime":null,"size":123}""";
        using var docNull = JsonDocument.Parse(withNullMime);
        var bodyNull = codec.DecodePayload<FileBody>(docNull.RootElement);
        Assert.NotNull(bodyNull);
        Assert.Null(bodyNull.Mime);
        Assert.Equal("a.bin", bodyNull.FileName);
        Assert.Equal(123, bodyNull.Size);

        var withoutMime = """{"kind":"image","url":"https://cdn.example.com/p.png","fileName":"p.png","size":456,"w":100,"h":80}""";
        using var docOmitted = JsonDocument.Parse(withoutMime);
        var bodyOmitted = codec.DecodePayload<FileBody>(docOmitted.RootElement);
        Assert.NotNull(bodyOmitted);
        Assert.Null(bodyOmitted.Mime);
        Assert.Equal("p.png", bodyOmitted.FileName);
        Assert.Equal(456, bodyOmitted.Size);
        Assert.Equal(100, bodyOmitted.W);
        Assert.Equal(80, bodyOmitted.H);
    }

    [Fact]
    public void FitFileBodyToPacketLimit_HandlesJsonEscapedQuotesBackslashesLongExtAndZeroAvail()
    {
        var codec = new JsonPacketCodec();
        int Measure(FileBody candidate)
        {
            var chat = new ChatData(
                Id: "01JEXX9K2M8F3A0001",
                Name: "测试昵称",
                Avatar: 3,
                Type: ChatTypes.File,
                Body: codec.SerializeToElement(candidate));
            return codec.Encode(1, PacketKinds.Chat, "u_1234", 1_765_800_000_000L, chat).Length;
        }

        // 1) 包含大量需要 JSON 转义的引号与反斜杠（每个字符在 JSON 中占 2 字节，Unicode/emoji 占 4 字节）
        var nastyName = string.Concat(Enumerable.Repeat("\"\\🔥", 200)) + ".png";
        var escapedBody = new FileBody(
            Kind: FileKinds.Image,
            Url: "https://mybucket.oss-cn-hangzhou.aliyuncs.com/gua/20261221/sample_image_file.png",
            FileName: nastyName,
            Mime: "image/png",
            Size: 123456,
            W: 1920,
            H: 1080);

        Assert.True(Measure(escapedBody) > MessageValidator.MaxPacketUtf8Bytes);
        var fittedEscaped = MessageValidator.FitFileBodyToPacketLimit(escapedBody, Measure);
        Assert.True(Measure(fittedEscaped) <= MessageValidator.MaxPacketUtf8Bytes);
        Assert.EndsWith(".png", fittedEscaped.FileName, StringComparison.Ordinal);

        // 2) 超长扩展名（> 16B UTF-8）应丢弃后缀防止挤占空间
        var longExtName = new string('a', 700) + ".very_long_extension_over_16_bytes";
        var longExtBody = escapedBody with { FileName = longExtName };
        var fittedLongExt = MessageValidator.FitFileBodyToPacketLimit(longExtBody, Measure);
        Assert.True(Measure(fittedLongExt) <= MessageValidator.MaxPacketUtf8Bytes);
        Assert.DoesNotContain(".very_long_extension_over_16_bytes", fittedLongExt.FileName, StringComparison.Ordinal);

        // 3) avail == 0：超长 URL 导致即便保留 stem=1 也放不下时，依次尝试 "file"+ext -> "file"，且绝不反向放大
        var hugeUrl = "https://mybucket.oss-cn-hangzhou.aliyuncs.com/gua/" + new string('u', 690) + ".bin";
        var tightBody = new FileBody(
            Kind: FileKinds.File,
            Url: hugeUrl,
            FileName: "my_super_long_archive_name.tar.gz",
            Mime: "application/octet-stream",
            Size: 999999);
        var fittedTight = MessageValidator.FitFileBodyToPacketLimit(tightBody, Measure);
        Assert.True(Measure(fittedTight) <= Measure(tightBody));
        Assert.True(fittedTight.FileName == "file.gz" || fittedTight.FileName == "file");

        // 4) 当原文件名本身比 "file" 更短且总包仍超限时，绝不能反向放大为 "file"
        var impossibleUrl = "https://mybucket.oss-cn-hangzhou.aliyuncs.com/gua/" + new string('z', 860);
        var shortOriginal = new FileBody(
            Kind: FileKinds.File,
            Url: impossibleUrl,
            FileName: "x",
            Mime: "application/octet-stream",
            Size: 1);
        var fittedShort = MessageValidator.FitFileBodyToPacketLimit(shortOriginal, Measure);
        Assert.Equal("x", fittedShort.FileName);
    }
}
