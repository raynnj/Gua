using System.Net;
using System.Net.Http.Headers;
using Gua.Core.Config;
using Gua.Core.Media;
using Gua.Core.Protocol;
using Xunit;

namespace Gua.Core.Tests;

public sealed class OssUploaderTests
{
    private sealed class RecordingHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler)
        : HttpMessageHandler
    {
        public List<(HttpMethod Method, string Url, string? RawContentType)> Requests { get; } = [];

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            // 在真正序列化 body 前就读取 Content-Type 请求头，精确模拟真实 HttpClient 发送请求头的时序
            string? rawContentType = null;
            if (request.Content is not null && request.Content.Headers.TryGetValues("Content-Type", out var values))
            {
                rawContentType = string.Join(", ", values);
            }

            lock (Requests)
            {
                Requests.Add((request.Method, request.RequestUri?.ToString() ?? string.Empty, rawContentType));
            }

            if (request.Content is not null)
            {
                await request.Content.ReadAsByteArrayAsync(cancellationToken);
            }

            return await handler(request, cancellationToken);
        }
    }

    private static CloudConfig MakeOssConfig() => new(
        ArtcAppId: "",
        ArtcAppKey: "",
        LivePushDomain: "",
        LivePlayDomain: "",
        LiveAppName: "gua",
        LiveAuthKey: "",
        OssEndpoint: "https://oss-cn-hangzhou.aliyuncs.com",
        OssBucket: "mybucket",
        OssAccessKeyId: "ak123",
        OssAccessKeySecret: "sk456",
        OssPublicBaseUrl: "");

    [Fact]
    public async Task SinglePutUpload_SendsExactContentTypeHeaderBeforeSerialization()
    {
        var tmpFile = Path.Combine(Path.GetTempPath(), $"gua_small_{Guid.NewGuid():N}.png");
        var ckptFile = Path.Combine(Path.GetTempPath(), $"gua_ckpt_{Guid.NewGuid():N}.json");
        try
        {
            await File.WriteAllBytesAsync(tmpFile, new byte[4096]);
            var handler = new RecordingHandler((_, _) => Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)));
            using var http = new HttpClient(handler);
            var uploader = new OssUploader(http, ckptFile);

            var body = await uploader.UploadFileAsync(MakeOssConfig(), tmpFile, metadata: new MediaMetadata(640, 480, null));

            Assert.Equal(FileKinds.Image, body.Kind);
            Assert.Equal("image/png", body.Mime);
            Assert.Equal(640, body.W);
            Assert.Equal(480, body.H);

            var req = Assert.Single(handler.Requests);
            Assert.Equal(HttpMethod.Put, req.Method);
            Assert.Equal("image/png", req.RawContentType);
        }
        finally
        {
            if (File.Exists(tmpFile)) File.Delete(tmpFile);
            if (File.Exists(ckptFile)) File.Delete(ckptFile);
        }
    }

    [Fact]
    public async Task MultipartUpload_SendsExactContentTypesWithoutCharsetOnCompleteXml()
    {
        var tmpFile = Path.Combine(Path.GetTempPath(), $"gua_big_{Guid.NewGuid():N}.bin");
        var ckptFile = Path.Combine(Path.GetTempPath(), $"gua_ckpt_{Guid.NewGuid():N}.json");
        try
        {
            // 10MB 触发分片上传（2 个 5MB 分片）
            await using (var fs = File.Create(tmpFile))
            {
                fs.SetLength(OssUploader.MultipartThresholdBytes);
            }

            var handler = new RecordingHandler((req, _) =>
            {
                var url = req.RequestUri?.ToString() ?? string.Empty;
                if (req.Method == HttpMethod.Post && url.Contains("?uploads", StringComparison.Ordinal))
                {
                    return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent("<InitiateMultipartUploadResult><UploadId>up_001</UploadId></InitiateMultipartUploadResult>")
                    });
                }
                if (req.Method == HttpMethod.Put && url.Contains("partNumber=", StringComparison.Ordinal))
                {
                    var resp = new HttpResponseMessage(HttpStatusCode.OK);
                    resp.Headers.ETag = new EntityTagHeaderValue("\"etag_part\"");
                    return Task.FromResult(resp);
                }
                if (req.Method == HttpMethod.Post && url.Contains("uploadId=up_001", StringComparison.Ordinal))
                {
                    return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK));
                }
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.BadRequest));
            });

            using var http = new HttpClient(handler);
            var uploader = new OssUploader(http, ckptFile);

            var body = await uploader.UploadFileAsync(MakeOssConfig(), tmpFile);

            Assert.Equal(FileKinds.File, body.Kind);
            Assert.Equal(OssUploader.MultipartThresholdBytes, body.Size);

            var initReq = Assert.Single(handler.Requests, r => r.Method == HttpMethod.Post && r.Url.Contains("?uploads"));
            Assert.Equal("application/octet-stream", initReq.RawContentType);

            var partReqs = handler.Requests.Where(r => r.Method == HttpMethod.Put && r.Url.Contains("partNumber=")).ToList();
            Assert.Equal(2, partReqs.Count);
            Assert.All(partReqs, r => Assert.Equal("application/octet-stream", r.RawContentType));

            var completeReq = Assert.Single(handler.Requests, r => r.Method == HttpMethod.Post && r.Url.Contains("uploadId=up_001"));
            // 必须精确为 application/xml，严禁带 ; charset=utf-8
            Assert.Equal("application/xml", completeReq.RawContentType);
        }
        finally
        {
            if (File.Exists(tmpFile)) File.Delete(tmpFile);
            if (File.Exists(ckptFile)) File.Delete(ckptFile);
        }
    }

    [Fact]
    public async Task MultipartUpload_PreservesCheckpointOnNetworkFailure_AndAbortsOnUserCancel()
    {
        var tmpFile = Path.Combine(Path.GetTempPath(), $"gua_fail_{Guid.NewGuid():N}.bin");
        var ckptFile = Path.Combine(Path.GetTempPath(), $"gua_ckpt_{Guid.NewGuid():N}.json");
        try
        {
            await using (var fs = File.Create(tmpFile))
            {
                fs.SetLength(OssUploader.MultipartThresholdBytes);
            }

            // 1) 模拟 partNumber=2 持续返回 500：应保留断点且不发 DELETE Abort
            var failHandler = new RecordingHandler((req, _) =>
            {
                var url = req.RequestUri?.ToString() ?? string.Empty;
                if (req.Method == HttpMethod.Post && url.Contains("?uploads"))
                {
                    return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent("<InitiateMultipartUploadResult><UploadId>up_fail</UploadId></InitiateMultipartUploadResult>")
                    });
                }
                if (req.Method == HttpMethod.Put && url.Contains("partNumber=1"))
                {
                    var resp = new HttpResponseMessage(HttpStatusCode.OK);
                    resp.Headers.ETag = new EntityTagHeaderValue("\"etag_1\"");
                    return Task.FromResult(resp);
                }
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.InternalServerError));
            });

            using (var http = new HttpClient(failHandler))
            {
                var uploader = new OssUploader(http, ckptFile);
                await Assert.ThrowsAsync<InvalidOperationException>(() =>
                    uploader.UploadFileAsync(MakeOssConfig(), tmpFile));
            }

            Assert.DoesNotContain(failHandler.Requests, r => r.Method == HttpMethod.Delete);
            Assert.True(File.Exists(ckptFile));
            var savedJson = await File.ReadAllTextAsync(ckptFile);
            Assert.Contains("up_fail", savedJson);

            // 2) 用户主动取消：应清理断点并发起 DELETE Abort
            using var userCts = new CancellationTokenSource();
            var cancelHandler = new RecordingHandler((req, _) =>
            {
                if (req.Method == HttpMethod.Put)
                {
                    userCts.Cancel();
                    throw new OperationCanceledException(userCts.Token);
                }
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK));
            });

            using (var http = new HttpClient(cancelHandler))
            {
                var uploader = new OssUploader(http, ckptFile);
                await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
                    uploader.UploadFileAsync(MakeOssConfig(), tmpFile, ct: userCts.Token));
            }

            var afterCancelJson = await File.ReadAllTextAsync(ckptFile);
            Assert.DoesNotContain("up_fail", afterCancelJson);
        }
        finally
        {
            if (File.Exists(tmpFile)) File.Delete(tmpFile);
            if (File.Exists(ckptFile)) File.Delete(ckptFile);
        }
    }
}
