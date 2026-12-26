// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — bounded UTF-8 text policy.
//
// Mirrors the Floe workspace text contract: reads return exact UTF-8 byte
// pages (a leading BOM is preserved as U+FEFF so a later write reproduces the
// bytes), binary content (invalid UTF-8 or NUL bytes) is refused instead of
// being silently converted, and page boundaries never split a scalar.

using System.Text;

namespace Floe.Windows.Host;

public static class Utf8Text
{
    private static readonly UTF8Encoding StrictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    /// <summary>Decodes bytes that must be valid UTF-8 text; keeps a BOM.</summary>
    public static string DecodePage(byte[] data)
    {
        if (data.Length == 0)
        {
            return string.Empty;
        }
        if (data.Contains((byte)0))
        {
            throw HostToolException.Validation(
                "expected UTF-8 text; the file contains binary NUL bytes. Use a native viewer for this format");
        }
        try
        {
            return StrictUtf8.GetString(data);
        }
        catch (DecoderFallbackException)
        {
            throw HostToolException.Validation(
                "expected UTF-8 text; the file contains non-UTF-8 bytes. Use a native viewer for this format");
        }
    }

    /// <summary>Decodes full-file text for search (returns null for binary).</summary>
    public static string? TryDecodeFile(byte[] data)
    {
        if (data.Length == 0)
        {
            return string.Empty;
        }
        if (data.Contains((byte)0))
        {
            return null;
        }
        try
        {
            return StrictUtf8.GetString(data);
        }
        catch (DecoderFallbackException)
        {
            return null;
        }
    }

    /// <summary>Encodes model-supplied text to exact UTF-8 bytes (BOM only when supplied in the string).</summary>
    public static byte[] Encode(string text)
    {
        return StrictUtf8.GetBytes(text);
    }

    /// <summary>
    /// Trims a page at a UTF-8 scalar boundary so offset/limit paging never
    /// splits a character or silently skips bytes. Callers only invoke this
    /// when more bytes follow the page; at true EOF a partial scalar is left
    /// for the strict decode to refuse.
    /// </summary>
    public static int TrimToScalarBoundary(byte[] data, int count)
    {
        int limit = Math.Clamp(count, 0, data.Length);
        int last = limit - 1;
        while (last >= 0 && (data[last] & 0xC0) == 0x80) last--;
        if (last < 0) return limit; // invalid input remains visible to the strict decoder
        int width = data[last] switch
        {
            >= 0xF0 and <= 0xF4 => 4,
            >= 0xE0 and <= 0xEF => 3,
            >= 0xC2 and <= 0xDF => 2,
            _ => 1
        };
        return last + width > limit ? last : limit;
    }

    public static string Sha256Hex(byte[] data)
    {
        var hash = System.Security.Cryptography.SHA256.HashData(data);
        var builder = new StringBuilder(hash.Length * 2);
        foreach (var b in hash)
        {
            builder.Append(b.ToString("x2", System.Globalization.CultureInfo.InvariantCulture));
        }
        return builder.ToString();
    }
}
