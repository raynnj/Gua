using System.Text;
using System.Text.Json;
using Gua.Core.Signing;
using Xunit;

namespace Gua.Core.Tests;

public sealed class AliyunSignerTests
{
    [Fact]
    public void ArtcToken_MatchesOfficialSpecTestVector()
    {
        var token = AliyunSigner.ComputeArtcTokenHash(
            appId: "abc",
            appKey: "abckey",
            channelId: "abcChannel",
            userId: "abcUser",
            timestampSec: 1699423634L,
            nonce: "");

        Assert.Equal("3c9ee8d9f8734f0b7560ed8022a0590659113955819724fc9345ab8eedf84f31", token);

        var b64 = AliyunSigner.BuildArtcBase64Token(
            appId: "abc",
            appKey: "abckey",
            channelId: "abcChannel",
            userId: "abcUser",
            timestampSec: 1699423634L,
            nonce: "");

        var json = Encoding.UTF8.GetString(Convert.FromBase64String(b64));
        using var doc = JsonDocument.Parse(json);
        Assert.Equal("abc", doc.RootElement.GetProperty("appid").GetString());
        Assert.Equal("abcChannel", doc.RootElement.GetProperty("channelid").GetString());
        Assert.Equal("abcUser", doc.RootElement.GetProperty("userid").GetString());
        Assert.Equal("", doc.RootElement.GetProperty("nonce").GetString());
        Assert.Equal(1699423634L, doc.RootElement.GetProperty("timestamp").GetInt64());
        Assert.Equal(token, doc.RootElement.GetProperty("token").GetString());
    }

    [Fact]
    public void LiveAuthKey_Ertmp_Whip_And_Rts_MatchSpec()
    {
        var expectedMd5 = AliyunSigner.Md5Hex("/gua/laowang-1765803600-0-0-testLiveKey123");
        var expectedAuth = $"1765803600-0-0-{expectedMd5}";

        var auth = AliyunSigner.BuildLiveAuthKey("gua", "laowang", "testLiveKey123", 1765803600L);
        Assert.Equal(expectedAuth, auth);

        var ertmp = AliyunSigner.BuildErtmpPushTarget("https://push.example.com/", "gua", "laowang", "testLiveKey123", 1765803600L);
        Assert.Equal("rtmp://push.example.com/gua", ertmp.Server);
        Assert.Equal($"laowang?auth_key={expectedAuth}", ertmp.StreamKey);
        Assert.Equal($"rtmp://push.example.com/gua/laowang?auth_key={expectedAuth}", ertmp.FullUrl);

        var whip = AliyunSigner.BuildWhipPushUrl("push.example.com", "gua", "laowang", "testLiveKey123", 1765803600L);
        Assert.Equal($"https://push.example.com/gua/laowang?auth_key={expectedAuth}", whip);

        var rts = AliyunSigner.BuildRtsPlayUrl("https://play.example.com/", "gua", "laowang", "testLiveKey123", 1765803600L);
        Assert.Equal($"artc://play.example.com/gua/laowang?auth_key={expectedAuth}", rts);
    }
}
