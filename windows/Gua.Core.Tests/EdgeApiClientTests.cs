using System.Net;
using System.Text;
using Gua.Core.Config;
using Gua.Core.Network;
using Xunit;

namespace Gua.Core.Tests;

public sealed class EdgeApiClientTests
{
    private sealed class MockHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler)
        : HttpMessageHandler
    {
        public List<(HttpMethod Method, string Url, string Token, string Body)> Requests { get; } = [];

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var token = request.Headers.TryGetValues("X-Gua-Token", out var vals) ? string.Join(",", vals) : string.Empty;
            var body = request.Content is not null ? await request.Content.ReadAsStringAsync(cancellationToken) : string.Empty;
            Requests.Add((request.Method, request.RequestUri?.ToString() ?? string.Empty, token, body));
            return await handler(request, cancellationToken);
        }
    }

    [Fact]
    public void EdgeMediaSigner_MatchesSpecsSigningSection3Vector()
    {
        var sig = EdgeMediaSigner.ComputeMediaSignature(
            "test-app-token",
            "20261226/a1b2c3d4e5f6.webp",
            1766709000L);
        Assert.Equal("a7a99eb36e81a4308403d1bb974c9fe698b4deca392cc3633153c61abda01670", sig);

        var config = new CloudConfig("https://app.example.com/gua/", "test-app-token");
        const string raw = "https://app.example.com/gua/storage/20261226/a1b2c3d4e5f6.webp";
        var signed = EdgeMediaSigner.ResolveSignedMediaUrl(config, raw, nowSec: 1766705400L);
        Assert.Equal(
            $"{raw}?exp=1766709000&sig=a7a99eb36e81a4308403d1bb974c9fe698b4deca392cc3633153c61abda01670",
            signed);
        Assert.Equal(signed, EdgeMediaSigner.ResolveSignedMediaUrl(config, raw, nowSec: 1766705999L));
        Assert.Equal(signed, EdgeMediaSigner.ResolveSignedMediaUrl(config, signed, nowSec: 1766705400L));
        Assert.Equal("https://other.example.com/x.png", EdgeMediaSigner.ResolveSignedMediaUrl(config, "https://other.example.com/x.png", nowSec: 1766705400L));
    }

    [Fact]
    public async Task EdgeApiClient_FetchesArtcLivePushAndLivePlayWithHeaderToken()
    {
        var handler = new MockHandler((req, _) =>
        {
            var path = req.RequestUri?.AbsolutePath ?? string.Empty;
            var json = path switch
            {
                "/gua/api/artc/token" => """{"token":"ARTC_B64","expireAt":1766793600}""",
                "/gua/api/live/push" => """{"ertmp":{"server":"rtmp://push.example.com/gua","streamKey":"u1?auth_key=k","fullUrl":"rtmp://push.example.com/gua/u1?auth_key=k"},"whipUrl":"https://push.example.com/gua/u1?auth_key=k","expireAt":1766710800}""",
                "/gua/api/live/play" => """{"playUrl":"artc://play.example.com/gua/u1?auth_key=k","expireAt":1766710800}""",
                _ => "{}",
            };
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(json, Encoding.UTF8, "application/json"),
            });
        });

        using var http = new HttpClient(handler);
        using var client = new EdgeApiClient(new CloudConfig("https://app.example.com/gua", "shared-secret"), http);

        var token = await client.FetchArtcTokenAsync("room01", "u1");
        Assert.Equal("ARTC_B64", token);

        var push = await client.FetchLivePushCredentialsAsync("u1");
        Assert.Equal("rtmp://push.example.com/gua", push.Ertmp.Server);
        Assert.Equal("u1?auth_key=k", push.Ertmp.StreamKey);
        Assert.Equal("https://push.example.com/gua/u1?auth_key=k", push.WhipUrl);

        var play = await client.FetchLivePlayUrlAsync("u1");
        Assert.Equal("artc://play.example.com/gua/u1?auth_key=k", play);

        Assert.Equal(3, handler.Requests.Count);
        Assert.All(handler.Requests, r => Assert.Equal("shared-secret", r.Token));
    }

    [Fact]
    public async Task EdgeApiClient_RejectsIncompleteLivePushCredentials_AndNicknameTruncatesSafelyByRune()
    {
        var handler = new MockHandler((_, _) => Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent("""{"ertmp":{"server":"","streamKey":"k","fullUrl":"f"},"whipUrl":"https://w"}""", Encoding.UTF8, "application/json"),
        }));
        using var http = new HttpClient(handler);
        using var client = new EdgeApiClient(new CloudConfig("https://app.example.com/gua", "shared-secret"), http);

        await Assert.ThrowsAsync<InvalidOperationException>(() => client.FetchLivePushCredentialsAsync("u1"));

        var truncated = Gua.Core.Storage.UserProfileStore.TruncateNicknameSafely("abcdefghijklmno😀extra", 16);
        Assert.Equal("abcdefghijklmno😀", truncated);
    }
}
