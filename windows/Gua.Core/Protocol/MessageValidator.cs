using System.Text;
using System.Text.RegularExpressions;

namespace Gua.Core.Protocol;

public enum TextValidationError
{
    None = 0,
    Empty = 1,
    TooLong = 2,
}

public readonly record struct TextValidationResult(bool Ok, TextValidationError Error, int ByteLength);

public abstract record RichTextSegment;
public sealed record PlainTextSegment(string Value) : RichTextSegment;
public sealed record EmojiSegment(string Code, string Raw) : RichTextSegment;

/// <summary>
/// 严格按 UTF-8 字节长度校验单条文本（<= 680B）与整包体积（<= 900B），
/// 并解析行内 ::code:: 自定义表情语法（遵守 specs/protocol.md）。
/// </summary>
public static partial class MessageValidator
{
    public const int MaxTextUtf8Bytes = 680;
    public const int MaxGameChatUtf8Bytes = 500;
    public const int SilentCounterThresholdBytes = 500;
    public const int MaxPacketUtf8Bytes = 900;

    [GeneratedRegex(@"::([a-zA-Z0-9_-]{1,24})::", RegexOptions.Compiled)]
    private static partial Regex InlineEmojiRegex();

    [GeneratedRegex(@"^::([a-zA-Z0-9_-]{1,24})::$", RegexOptions.Compiled)]
    private static partial Regex SingleEmojiRegex();

    public static int GetUtf8ByteLength(string? text)
    {
        if (string.IsNullOrEmpty(text)) return 0;
        return Encoding.UTF8.GetByteCount(text);
    }

    /// <summary>
    /// 按完整 Unicode 标量值（Rune）安全截断至指定 UTF-8 字节上限，避免截断多字节字符或 UTF-16 代理对。
    /// </summary>
    public static string TrimToUtf8Bytes(string text, int maxBytes = MaxTextUtf8Bytes)
    {
        if (string.IsNullOrEmpty(text) || maxBytes <= 0) return string.Empty;
        if (Encoding.UTF8.GetByteCount(text) <= maxBytes) return text;

        var sb = new StringBuilder(text.Length);
        var used = 0;
        foreach (var rune in text.EnumerateRunes())
        {
            var runeBytes = rune.Utf8SequenceLength;
            if (used + runeBytes > maxBytes) break;
            sb.Append(rune);
            used += runeBytes;
        }
        return sb.ToString();
    }

    public static TextValidationResult ValidateTextMessage(string? text) =>
        ValidateWithLimit(text, MaxTextUtf8Bytes);

    public static TextValidationResult ValidateGameChatMessage(string? text) =>
        ValidateWithLimit(text, MaxGameChatUtf8Bytes);

    private static TextValidationResult ValidateWithLimit(string? text, int maxBytes)
    {
        if (string.IsNullOrWhiteSpace(text))
        {
            return new TextValidationResult(false, TextValidationError.Empty, 0);
        }

        var trimmed = text.Trim();
        var byteLen = GetUtf8ByteLength(trimmed);
        if (byteLen > maxBytes)
        {
            return new TextValidationResult(false, TextValidationError.TooLong, byteLen);
        }

        return new TextValidationResult(true, TextValidationError.None, byteLen);
    }

    public static string? ExtractSingleEmojiCode(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return null;
        var match = SingleEmojiRegex().Match(text.Trim());
        return match.Success ? match.Groups[1].Value : null;
    }

    public static IReadOnlyList<RichTextSegment> TokenizeEmojiText(string text)
    {
        var segments = new List<RichTextSegment>();
        if (string.IsNullOrEmpty(text)) return segments;

        var lastIndex = 0;
        foreach (Match match in InlineEmojiRegex().Matches(text))
        {
            if (match.Index > lastIndex)
            {
                segments.Add(new PlainTextSegment(text[lastIndex..match.Index]));
            }
            segments.Add(new EmojiSegment(match.Groups[1].Value, match.Value));
            lastIndex = match.Index + match.Length;
        }

        if (lastIndex < text.Length)
        {
            segments.Add(new PlainTextSegment(text[lastIndex..]));
        }
        return segments;
    }

    /// <summary>
    /// 按实际 JSON 编码后的整包字节数收缩 FileBody.FileName，确保 <= 900B：
    /// - 扩展名 UTF-8 字节上限 16B，防止超长后缀挤占空间
    /// - 按完整 Unicode 标量值（Rune）二分收缩文件名主体并逐次校验实际编码体积（自动覆盖 JSON 转义膨胀）
    /// - 若无剩余空间，依次回退 "file" + ext -> "file"，绝不反向放大
    /// </summary>
    public static FileBody FitFileBodyToPacketLimit(FileBody body, Func<FileBody, int> measurePacketBytes)
    {
        var originalBytes = measurePacketBytes(body);
        if (originalBytes <= MaxPacketUtf8Bytes)
        {
            return body;
        }

        var name = body.FileName ?? string.Empty;
        var dotIdx = name.LastIndexOf('.');
        var ext = string.Empty;
        var stem = name;
        if (dotIdx > 0 && dotIdx < name.Length - 1)
        {
            var candidateExt = name[dotIdx..];
            if (GetUtf8ByteLength(candidateExt) <= 16)
            {
                ext = candidateExt;
                stem = name[..dotIdx];
            }
        }

        var runes = stem.EnumerateRunes().ToArray();
        var low = 1;
        var high = runes.Length;
        var best = 0;

        static string BuildPrefix(Rune[] src, int count)
        {
            var sb = new StringBuilder(count * 2);
            for (var i = 0; i < count; i++)
            {
                sb.Append(src[i]);
            }
            return sb.ToString();
        }

        while (low <= high)
        {
            var mid = low + ((high - low) / 2);
            var candidate = body with { FileName = BuildPrefix(runes, mid) + ext };
            if (measurePacketBytes(candidate) <= MaxPacketUtf8Bytes)
            {
                best = mid;
                low = mid + 1;
            }
            else
            {
                high = mid - 1;
            }
        }

        if (best > 0)
        {
            var stemPrefix = BuildPrefix(runes, best);
            if (!string.IsNullOrWhiteSpace(stemPrefix))
            {
                return body with { FileName = stemPrefix + ext };
            }
        }

        if (!string.IsNullOrEmpty(ext))
        {
            var withExt = body with { FileName = "file" + ext };
            if (measurePacketBytes(withExt) <= MaxPacketUtf8Bytes)
            {
                return withExt;
            }
        }

        var fileFallback = body with { FileName = "file" };
        if (measurePacketBytes(fileFallback) <= MaxPacketUtf8Bytes ||
            measurePacketBytes(fileFallback) <= originalBytes)
        {
            return fileFallback;
        }

        return body;
    }
}
