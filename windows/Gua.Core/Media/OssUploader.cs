using System.Collections.Concurrent;
using System.Globalization;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Gua.Core.Config;
using Gua.Core.Network;
using Gua.Core.Protocol;

namespace Gua.Core.Media;

public sealed record UploadProgressInfo(
    string FileName,
    long UploadedBytes,
    long TotalBytes,
    int Percent,
    bool Resumed);

public sealed record MediaMetadata(int? Width, int? Height, long? DurationMs);

/// <summary>
/// 基于阿里云 ESA 边缘代理的流式文件上传与加速读取封装（与 Android / Apple 完全对齐）：
/// - 客户端零阿里云永久密钥，上传统一发往 `{ApiBaseUrl}/storage/<yyyyMMdd>/<uuid>[.<ext>]` 并携带 `X-Gua-Token`
/// - < 10 MB 单次流式 PUT
/// - >= 10 MB 自动分片上传（5 MB 切片、3 并发、单片重试、本地 JSON 24h 断点续传）
/// - 读取链接同步计算 30 分钟窗口稳定的 HMAC-SHA256 签名，命中 ESA 边缘缓存加速
/// </summary>
public sealed partial class OssUploader : IDisposable
{
    public const long MultipartThresholdBytes = 10L * 1024 * 1024;
    public const int DefaultChunkSizeBytes = 5 * 1024 * 1024;
    private const int MaxOssParts = 10_000;
    private const int UploadConcurrency = 3;
    private const int PartMaxRetries = 3;
    private const long CheckpointTtlMs = 24L * 60 * 60 * 1000;
    private const long SignedGetWindowSec = 1800;

    private static readonly Dictionary<string, string> ImageExtMime = new(StringComparer.OrdinalIgnoreCase)
    {
        ["gif"] = "image/gif",
        ["jpg"] = "image/jpeg",
        ["jpeg"] = "image/jpeg",
        ["png"] = "image/png",
        ["webp"] = "image/webp",
        ["bmp"] = "image/bmp",
        ["avif"] = "image/avif",
        ["heic"] = "image/heic",
        ["heif"] = "image/heif",
    };

    private static readonly Dictionary<string, string> VideoExtMime = new(StringComparer.OrdinalIgnoreCase)
    {
        ["mp4"] = "video/mp4",
        ["m4v"] = "video/x-m4v",
        ["webm"] = "video/webm",
        ["mov"] = "video/quicktime",
        ["mkv"] = "video/x-matroska",
        ["ogv"] = "video/ogg",
        ["3gp"] = "video/3gpp",
        ["avi"] = "video/x-msvideo",
        ["flv"] = "video/x-flv",
        ["mpeg"] = "video/mpeg",
        ["mpg"] = "video/mpeg",
    };

    [GeneratedRegex("^[a-z0-9]{1,8}$", RegexOptions.Compiled)]
    private static partial Regex SafeExtRegex();

    [GeneratedRegex("<UploadId>([^<]+)</UploadId>", RegexOptions.Compiled)]
    private static partial Regex UploadIdRegex();

    private sealed class UploadCheckpoint
    {
        public string ObjectKey { get; set; } = string.Empty;
        public string UploadId { get; set; } = string.Empty;
        public int ChunkSize { get; set; }
        public Dictionary<int, string> CompletedParts { get; set; } = [];
        public long UpdatedAt { get; set; }
    }

    private readonly HttpClient _http;
    private readonly bool _ownsHttpClient;
    private readonly string _checkpointFilePath;
    private readonly object _checkpointGate = new();
    private readonly ConcurrentDictionary<string, string> _signedGetCache = new(StringComparer.Ordinal);
    private bool _disposed;

    public OssUploader(HttpClient? httpClient = null, string? checkpointFilePath = null)
    {
        _ownsHttpClient = httpClient is null;
        _http = httpClient ?? new HttpClient { Timeout = TimeSpan.FromMinutes(10) };
        _checkpointFilePath = checkpointFilePath ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Gua",
            "oss_upload_checkpoints.json");
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        if (_ownsHttpClient)
        {
            _http.Dispose();
        }
    }

    public static string SanitizeFileExtension(string fileName)
    {
        var ext = Path.GetExtension(fileName).TrimStart('.').ToLowerInvariant();
        return SafeExtRegex().IsMatch(ext) ? ext : string.Empty;
    }

    private sealed class StaleMultipartUploadException(string message) : Exception(message);

    public static string InferMimeType(string? rawMime, string fileName)
    {
        var trimmed = (rawMime ?? string.Empty).Trim();
        if (!string.IsNullOrEmpty(trimmed) &&
            !trimmed.Equals("application/octet-stream", StringComparison.OrdinalIgnoreCase) &&
            MediaTypeHeaderValue.TryParse(trimmed, out _))
        {
            return trimmed;
        }

        var ext = SanitizeFileExtension(fileName);
        if (!string.IsNullOrEmpty(ext))
        {
            if (ImageExtMime.TryGetValue(ext, out var img)) return img;
            if (VideoExtMime.TryGetValue(ext, out var vid)) return vid;
        }
        return "application/octet-stream";
    }

    public static string ResolveFileKind(string mime, string fileName)
    {
        var lowerMime = mime.Trim().ToLowerInvariant();
        var ext = SanitizeFileExtension(fileName);
        if (lowerMime == "image/gif" || ext == "gif") return FileKinds.Gif;
        if (lowerMime.StartsWith("image/", StringComparison.Ordinal) || ImageExtMime.ContainsKey(ext)) return FileKinds.Image;
        if (lowerMime.StartsWith("video/", StringComparison.Ordinal) || VideoExtMime.ContainsKey(ext)) return FileKinds.Video;
        return FileKinds.File;
    }

    public static int ComputeChunkSize(long totalBytes)
    {
        if (totalBytes <= (long)DefaultChunkSizeBytes * MaxOssParts) return DefaultChunkSizeBytes;
        var minRequired = (long)Math.Ceiling((double)totalBytes / MaxOssParts);
        const long mb = 1024L * 1024L;
        return (int)(Math.Ceiling((double)minRequired / mb) * mb);
    }

    public static string BuildCompleteMultipartXml(IEnumerable<(int PartNumber, string ETag)> parts)
    {
        var sb = new StringBuilder("<CompleteMultipartUpload>");
        foreach (var (partNumber, etag) in parts.OrderBy(p => p.PartNumber))
        {
            var normalized = etag.StartsWith('"') ? etag : $"\"{etag}\"";
            var escaped = normalized.Replace("&", "&amp;").Replace("<", "&lt;").Replace(">", "&gt;");
            sb.Append(CultureInfo.InvariantCulture, $"<Part><PartNumber>{partNumber}</PartNumber><ETag>{escaped}</ETag></Part>");
        }
        sb.Append("</CompleteMultipartUpload>");
        return sb.ToString();
    }

    public static string? ExtractUploadIdFromXml(string xml)
    {
        var match = UploadIdRegex().Match(xml);
        return match.Success ? match.Groups[1].Value.Trim() : null;
    }

    public string ResolveSignedGetUrl(CloudConfig config, string rawUrl, long? nowSec = null, long? expiresSec = null)
    {
        if (string.IsNullOrWhiteSpace(rawUrl) || !config.IsConfigured) return rawUrl;
        if (rawUrl.Contains("sig=", StringComparison.Ordinal)) return rawUrl;

        var now = nowSec ?? DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        var expires = expiresSec ?? ((now / SignedGetWindowSec) + 2) * SignedGetWindowSec;
        var cacheKey = $"{config.NormalizedBaseUrl}|{rawUrl}@{expires}";

        if (_signedGetCache.TryGetValue(cacheKey, out var cached)) return cached;

        var signedUrl = EdgeMediaSigner.ResolveSignedMediaUrl(config, rawUrl, nowSec: now, expOverrideSec: expires);
        if (_signedGetCache.Count > 500) _signedGetCache.Clear();
        _signedGetCache[cacheKey] = signedUrl;
        return signedUrl;
    }

    public async Task<FileBody> UploadFileAsync(
        CloudConfig config,
        string localFilePath,
        string? rawMime = null,
        MediaMetadata? metadata = null,
        IProgress<UploadProgressInfo>? progress = null,
        CancellationToken ct = default)
    {
        if (!config.IsConfigured)
        {
            throw new InvalidOperationException("暂未启用文件上传功能");
        }

        var (fileName, fileSize, lastWriteTicks) = await Task.Run(() =>
        {
            ct.ThrowIfCancellationRequested();
            var fileInfo = new FileInfo(localFilePath);
            if (!fileInfo.Exists)
            {
                throw new FileNotFoundException("待上传文件不存在", localFilePath);
            }
            return (fileInfo.Name, fileInfo.Length, fileInfo.LastWriteTimeUtc.Ticks);
        }, ct).ConfigureAwait(false);

        var mime = InferMimeType(rawMime, fileName);
        var kind = ResolveFileKind(mime, fileName);
        var ext = SanitizeFileExtension(fileName);
        var suffix = string.IsNullOrEmpty(ext) ? string.Empty : $".{ext}";

        string MakePublicUrl(string storagePath) =>
            $"{config.NormalizedBaseUrl}/storage/{storagePath}";

        if (fileSize < MultipartThresholdBytes)
        {
            var storagePath = $"{DateTime.UtcNow:yyyyMMdd}/{RandomHex12()}{suffix}";
            var putUrl = MakePublicUrl(storagePath);

            var lastReportedPct = 0;
            progress?.Report(new UploadProgressInfo(fileName, 0, fileSize, 0, false));
            await using var fs = File.OpenRead(localFilePath);
            using var content = new ProgressStreamContent(fs, fileSize, mime, uploaded =>
            {
                var pct = fileSize > 0 ? Math.Min(99, (int)(uploaded * 100 / fileSize)) : 100;
                if (pct > lastReportedPct)
                {
                    lastReportedPct = pct;
                    progress?.Report(new UploadProgressInfo(fileName, uploaded, fileSize, pct, false));
                }
            });

            using var req = new HttpRequestMessage(HttpMethod.Put, putUrl) { Content = content };
            req.Headers.TryAddWithoutValidation("X-Gua-Token", config.NormalizedAppToken);
            using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
            if (!resp.IsSuccessStatusCode)
            {
                throw new InvalidOperationException($"上传失败 ({(int)resp.StatusCode})");
            }

            progress?.Report(new UploadProgressInfo(fileName, fileSize, fileSize, 100, false));
            return new FileBody(
                Kind: kind,
                Url: putUrl,
                FileName: fileName,
                Mime: mime,
                Size: fileSize,
                W: metadata?.Width,
                H: metadata?.Height,
                Dur: metadata?.DurationMs);
        }

        // >= 10MB 分片并发上传 + 断点续传（遇 HTTP 404 过期会话时自动清除旧断点并全新重传一次）
        var fingerprint = $"{config.NormalizedBaseUrl}|{fileName}|{fileSize}|{lastWriteTicks}";

        for (var multipartAttempt = 0; multipartAttempt < 2; multipartAttempt++)
        {
            var existing = multipartAttempt == 0 ? TryLoadCheckpoint(fingerprint) : null;
            var resumed = existing is not null && existing.CompletedParts.Count > 0;
            var checkpoint = existing ?? new UploadCheckpoint
            {
                ObjectKey = $"{DateTime.UtcNow:yyyyMMdd}/{RandomHex12()}{suffix}",
                UploadId = string.Empty,
                ChunkSize = ComputeChunkSize(fileSize),
                CompletedParts = [],
                UpdatedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            };

            if (string.IsNullOrEmpty(checkpoint.UploadId))
            {
                checkpoint.UploadId = await InitiateMultipartAsync(config, checkpoint.ObjectKey, mime, ct).ConfigureAwait(false);
                SaveCheckpoint(fingerprint, checkpoint);
            }

            var totalParts = (int)Math.Ceiling((double)fileSize / checkpoint.ChunkSize);
            var pendingParts = new ConcurrentQueue<int>();
            for (var i = 1; i <= totalParts; i++)
            {
                if (!checkpoint.CompletedParts.ContainsKey(i)) pendingParts.Enqueue(i);
            }

            var inFlight = new ConcurrentDictionary<int, long>();
            var lastReportedPct = -1;
            void EmitProgress(bool force = false)
            {
                long uploaded = 0;
                HashSet<int> completedKeys;
                lock (_checkpointGate)
                {
                    completedKeys = [.. checkpoint.CompletedParts.Keys];
                    foreach (var p in completedKeys)
                    {
                        var start = (long)(p - 1) * checkpoint.ChunkSize;
                        uploaded += Math.Min(checkpoint.ChunkSize, fileSize - start);
                    }
                }
                foreach (var kv in inFlight)
                {
                    if (!completedKeys.Contains(kv.Key))
                    {
                        uploaded += kv.Value;
                    }
                }
                var clamped = Math.Min(fileSize, uploaded);
                var pct = fileSize > 0 ? Math.Min(99, (int)(clamped * 100 / fileSize)) : 100;
                if (!force)
                {
                    while (true)
                    {
                        var prev = Volatile.Read(ref lastReportedPct);
                        if (pct <= prev) return;
                        if (Interlocked.CompareExchange(ref lastReportedPct, pct, prev) == prev) break;
                    }
                }
                else
                {
                    Volatile.Write(ref lastReportedPct, pct);
                }
                progress?.Report(new UploadProgressInfo(fileName, clamped, fileSize, pct, resumed));
            }

            EmitProgress(force: true);

            using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            StaleMultipartUploadException? staleEx = null;
            Exception? firstWorkerFailure = null;
            var workerCount = Math.Min(UploadConcurrency, Math.Max(1, pendingParts.Count));
            var workers = Enumerable.Range(0, workerCount).Select(workerIndex => Task.Run(async () =>
            {
                while (pendingParts.TryDequeue(out var partNum))
                {
                    linkedCts.Token.ThrowIfCancellationRequested();
                    var start = (long)(partNum - 1) * checkpoint.ChunkSize;
                    var len = (int)Math.Min(checkpoint.ChunkSize, fileSize - start);

                    var buffer = new byte[len];
                    await using (var fs = File.OpenRead(localFilePath))
                    {
                        fs.Seek(start, SeekOrigin.Begin);
                        await fs.ReadExactlyAsync(buffer, 0, len, linkedCts.Token).ConfigureAwait(false);
                    }

                    Exception? lastErr = null;
                    for (var attempt = 1; attempt <= PartMaxRetries; attempt++)
                    {
                        try
                        {
                            var partUrl = $"{MakePublicUrl(checkpoint.ObjectKey)}?partNumber={partNum}&uploadId={Uri.EscapeDataString(checkpoint.UploadId)}";

                            using var ms = new MemoryStream(buffer, writable: false);
                            using var partContent = new ProgressStreamContent(ms, len, "application/octet-stream", loaded =>
                            {
                                inFlight[partNum] = loaded;
                                EmitProgress();
                            });

                            using var req = new HttpRequestMessage(HttpMethod.Put, partUrl) { Content = partContent };
                            req.Headers.TryAddWithoutValidation("X-Gua-Token", config.NormalizedAppToken);
                            using var resp = await _http.SendAsync(req, linkedCts.Token).ConfigureAwait(false);

                            if (resp.StatusCode == System.Net.HttpStatusCode.NotFound)
                            {
                                inFlight.TryRemove(partNum, out _);
                                var stale = new StaleMultipartUploadException($"分片 #{partNum} 上传会话已失效 (404)");
                                Interlocked.CompareExchange(ref staleEx, stale, null);
                                linkedCts.Cancel();
                                throw stale;
                            }

                            if (!resp.IsSuccessStatusCode)
                            {
                                inFlight.TryRemove(partNum, out _);
                                throw new InvalidOperationException($"分片 #{partNum} 上传失败 ({(int)resp.StatusCode})");
                            }

                            var etag = resp.Headers.ETag?.Tag;
                            if (string.IsNullOrWhiteSpace(etag))
                            {
                                inFlight.TryRemove(partNum, out _);
                                throw new InvalidOperationException("上传校验失败，请重试");
                            }

                            lock (_checkpointGate)
                            {
                                checkpoint.CompletedParts[partNum] = etag;
                            }
                            inFlight.TryRemove(partNum, out _);
                            SaveCheckpoint(fingerprint, checkpoint);
                            EmitProgress();
                            lastErr = null;
                            break;
                        }
                        catch (StaleMultipartUploadException)
                        {
                            inFlight.TryRemove(partNum, out _);
                            throw;
                        }
                        catch (OperationCanceledException)
                        {
                            inFlight.TryRemove(partNum, out _);
                            throw;
                        }
                        catch (Exception ex)
                        {
                            inFlight.TryRemove(partNum, out _);
                            lastErr = ex;
                            if (attempt < PartMaxRetries)
                            {
                                await Task.Delay(attempt * 1000, linkedCts.Token).ConfigureAwait(false);
                            }
                        }
                    }

                    if (lastErr is not null)
                    {
                        Interlocked.CompareExchange(ref firstWorkerFailure, lastErr, null);
                        linkedCts.Cancel();
                        throw lastErr;
                    }
                }
            }, linkedCts.Token)).ToArray();

            try
            {
                try
                {
                    await Task.WhenAll(workers).ConfigureAwait(false);
                }
                catch when (Volatile.Read(ref staleEx) is not null)
                {
                    throw Volatile.Read(ref staleEx)!;
                }
                catch (OperationCanceledException) when (!ct.IsCancellationRequested && Volatile.Read(ref firstWorkerFailure) is not null)
                {
                    throw Volatile.Read(ref firstWorkerFailure)!;
                }

                await CompleteMultipartAsync(config, checkpoint, ct).ConfigureAwait(false);
                RemoveCheckpoint(fingerprint);
                progress?.Report(new UploadProgressInfo(fileName, fileSize, fileSize, 100, resumed));

                return new FileBody(
                    Kind: kind,
                    Url: MakePublicUrl(checkpoint.ObjectKey),
                    FileName: fileName,
                    Mime: mime,
                    Size: fileSize,
                    W: metadata?.Width,
                    H: metadata?.Height,
                    Dur: metadata?.DurationMs);
            }
            catch (StaleMultipartUploadException ex) when (multipartAttempt == 0)
            {
                RemoveCheckpoint(fingerprint);
                _ = ex;
                continue;
            }
            catch (StaleMultipartUploadException ex)
            {
                RemoveCheckpoint(fingerprint);
                throw new InvalidOperationException(ex.Message, ex);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                RemoveCheckpoint(fingerprint);
                _ = AbortMultipartAsync(config, checkpoint.ObjectKey, checkpoint.UploadId);
                throw;
            }
        }

        throw new InvalidOperationException("上传失败，请重试");
    }

    private async Task<string> InitiateMultipartAsync(CloudConfig config, string storagePath, string mime, CancellationToken ct)
    {
        var initUrl = $"{config.NormalizedBaseUrl}/storage/{storagePath}?uploads";
        using var req = new HttpRequestMessage(HttpMethod.Post, initUrl)
        {
            Content = new ByteArrayContent([]),
        };
        req.Content.Headers.ContentType = ParseContentTypeOrFallback(mime);
        req.Headers.TryAddWithoutValidation("X-Gua-Token", config.NormalizedAppToken);
        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        if (!resp.IsSuccessStatusCode)
        {
            throw new InvalidOperationException($"初始化上传失败 ({(int)resp.StatusCode})");
        }
        var xml = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        return ExtractUploadIdFromXml(xml) ?? throw new InvalidOperationException("初始化分片上传失败");
    }

    private async Task CompleteMultipartAsync(CloudConfig config, UploadCheckpoint cp, CancellationToken ct)
    {
        List<(int, string)> parts;
        lock (_checkpointGate)
        {
            parts = cp.CompletedParts.Select(kv => (kv.Key, kv.Value)).ToList();
        }
        var xml = BuildCompleteMultipartXml(parts);
        var completeUrl = $"{config.NormalizedBaseUrl}/storage/{cp.ObjectKey}?uploadId={Uri.EscapeDataString(cp.UploadId)}";

        // 严禁使用 StringContent(..., Encoding.UTF8, "application/xml")，避免附带 `; charset=utf-8` 导致上游 OSS V1 签名不匹配
        using var content = new ByteArrayContent(Encoding.UTF8.GetBytes(xml));
        content.Headers.ContentType = new MediaTypeHeaderValue("application/xml");
        using var req = new HttpRequestMessage(HttpMethod.Post, completeUrl) { Content = content };
        req.Headers.TryAddWithoutValidation("X-Gua-Token", config.NormalizedAppToken);
        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        if (resp.StatusCode == System.Net.HttpStatusCode.NotFound)
        {
            throw new StaleMultipartUploadException("合并分片会话已失效 (404)");
        }
        if (!resp.IsSuccessStatusCode)
        {
            throw new InvalidOperationException($"合并分片失败 ({(int)resp.StatusCode})");
        }
    }

    private async Task AbortMultipartAsync(CloudConfig config, string storagePath, string uploadId)
    {
        try
        {
            using var abortCts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            var abortUrl = $"{config.NormalizedBaseUrl}/storage/{storagePath}?uploadId={Uri.EscapeDataString(uploadId)}";
            using var req = new HttpRequestMessage(HttpMethod.Delete, abortUrl);
            req.Headers.TryAddWithoutValidation("X-Gua-Token", config.NormalizedAppToken);
            using var _ = await _http.SendAsync(req, abortCts.Token).ConfigureAwait(false);
        }
        catch
        {
            // ignore cleanup error or timeout
        }
    }

    private Dictionary<string, UploadCheckpoint> LoadAllCheckpointsLocked()
    {
        try
        {
            if (!File.Exists(_checkpointFilePath)) return [];
            var raw = File.ReadAllText(_checkpointFilePath);
            var all = JsonSerializer.Deserialize<Dictionary<string, UploadCheckpoint>>(raw) ?? [];
            var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var valid = new Dictionary<string, UploadCheckpoint>(StringComparer.Ordinal);
            foreach (var kv in all)
            {
                if (kv.Value is null ||
                    kv.Value.ChunkSize <= 0 ||
                    string.IsNullOrWhiteSpace(kv.Value.ObjectKey) ||
                    now - kv.Value.UpdatedAt > CheckpointTtlMs)
                {
                    continue;
                }
                kv.Value.CompletedParts ??= [];
                valid[kv.Key] = kv.Value;
            }
            return valid;
        }
        catch
        {
            return [];
        }
    }

    private UploadCheckpoint? TryLoadCheckpoint(string fingerprint)
    {
        lock (_checkpointGate)
        {
            return LoadAllCheckpointsLocked().TryGetValue(fingerprint, out var cp) ? cp : null;
        }
    }

    private void WriteCheckpointsAtomicLocked(Dictionary<string, UploadCheckpoint> all)
    {
        var dir = Path.GetDirectoryName(_checkpointFilePath);
        if (!string.IsNullOrWhiteSpace(dir)) Directory.CreateDirectory(dir);
        var tmpPath = $"{_checkpointFilePath}.{Guid.NewGuid():N}.tmp";
        try
        {
            File.WriteAllText(tmpPath, JsonSerializer.Serialize(all));
            File.Move(tmpPath, _checkpointFilePath, overwrite: true);
        }
        catch
        {
            try { if (File.Exists(tmpPath)) File.Delete(tmpPath); } catch { /* ignore */ }
            throw;
        }
    }

    private void SaveCheckpoint(string fingerprint, UploadCheckpoint cp)
    {
        lock (_checkpointGate)
        {
            try
            {
                var all = LoadAllCheckpointsLocked();
                cp.UpdatedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                all[fingerprint] = cp;
                WriteCheckpointsAtomicLocked(all);
            }
            catch
            {
                // ignore
            }
        }
    }

    private void RemoveCheckpoint(string fingerprint)
    {
        lock (_checkpointGate)
        {
            try
            {
                var all = LoadAllCheckpointsLocked();
                if (all.Remove(fingerprint))
                {
                    WriteCheckpointsAtomicLocked(all);
                }
            }
            catch
            {
                // ignore
            }
        }
    }

    private static MediaTypeHeaderValue ParseContentTypeOrFallback(string contentType) =>
        MediaTypeHeaderValue.TryParse(contentType, out var parsed)
            ? parsed
            : new MediaTypeHeaderValue("application/octet-stream");

    private static string RandomHex12() =>
        Convert.ToHexString(RandomNumberGenerator.GetBytes(6)).ToLowerInvariant();

    private sealed class ProgressStreamContent : HttpContent
    {
        private const int BufferSize = 64 * 1024;
        private readonly Stream _stream;
        private readonly long _length;
        private readonly Action<long> _onProgress;

        public ProgressStreamContent(Stream stream, long length, string contentType, Action<long> onProgress)
        {
            _stream = stream;
            _length = length;
            _onProgress = onProgress;
            // 必须在构造期就写入 Content-Type，确保 HttpClient 发送请求头前即可携带且与 V1 签名完全一致
            Headers.ContentType = ParseContentTypeOrFallback(contentType);
        }

        protected override bool TryComputeLength(out long computedLength)
        {
            computedLength = _length;
            return true;
        }

        protected override Task SerializeToStreamAsync(Stream target, System.Net.TransportContext? context)
            => SerializeToStreamAsync(target, context, CancellationToken.None);

        protected override async Task SerializeToStreamAsync(
            Stream target,
            System.Net.TransportContext? context,
            CancellationToken cancellationToken)
        {
            var buffer = new byte[BufferSize];
            long totalRead = 0;
            int read;
            while ((read = await _stream.ReadAsync(buffer.AsMemory(0, buffer.Length), cancellationToken).ConfigureAwait(false)) > 0)
            {
                await target.WriteAsync(buffer.AsMemory(0, read), cancellationToken).ConfigureAwait(false);
                totalRead += read;
                _onProgress(totalRead);
            }
        }
    }
}
