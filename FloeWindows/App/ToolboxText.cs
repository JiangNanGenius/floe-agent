// SPDX-License-Identifier: MPL-2.0
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Security.Cryptography;

namespace Floe.Windows;

internal enum TextOperation { Format, Compact, Sort, Base64, Decode64, Url, Unescape }
internal enum CheckResult { None, Match, Different, Invalid, Missing, Ambiguous }

internal static class ToolboxText
{
    internal const int Limit = 256 * 1024;
    private static readonly UTF8Encoding Utf8 = new(false, true);

    internal static string Transform(string text, TextOperation action, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (text.Length == 0) throw new ToolboxError("请输入内容。", "Enter text.");
        try
        {
            if (text.Length > Limit || Utf8.GetByteCount(text) > Limit) throw ToolboxError.Limit();
            return action switch
            {
                TextOperation.Base64 => Convert.ToBase64String(Utf8.GetBytes(text)),
                TextOperation.Decode64 => Decode64(text),
                TextOperation.Url => Uri.EscapeDataString(text),
                TextOperation.Unescape => Unescape(text),
                _ => Json(text, action, token)
            };
        }
        catch (Exception e) when (e is FormatException or ArgumentException)
        {
            throw new ToolboxError("编码无效，请检查输入。", "Invalid encoding. Check the input.");
        }
    }

    private static string Decode64(string text)
    {
        var bytes = Convert.FromBase64String(text);
        if (bytes.Length == 0) throw new FormatException();
        return Utf8.GetString(bytes);
    }

    // RFC 3986 component encoding, not form encoding. A literal plus stays a plus.
    private static string Unescape(string text)
    {
        var bytes = Utf8.GetBytes(text);
        int at = 0;
        for (int n = 0; n < bytes.Length; n++)
        {
            if (bytes[n] != '%') { bytes[at++] = bytes[n]; continue; }
            if (n + 2 >= bytes.Length || !Uri.IsHexDigit((char)bytes[n + 1]) || !Uri.IsHexDigit((char)bytes[n + 2]))
                throw new FormatException();
            bytes[at++] = (byte)(Uri.FromHex((char)bytes[n + 1]) * 16 + Uri.FromHex((char)bytes[n + 2]));
            n += 2;
        }
        return Utf8.GetString(bytes, 0, at);
    }

    private static string Json(string text, TextOperation action, CancellationToken token)
    {
        var input = Utf8.GetBytes(text);
        try
        {
            using var doc = JsonDocument.Parse(input, new JsonDocumentOptions { MaxDepth = 64, AllowDuplicateProperties = false });
            using var buffer = new MemoryStream();
            using var writer = new Utf8JsonWriter(buffer, new JsonWriterOptions
                { Indented = action != TextOperation.Compact, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping });
            void Write(JsonElement value)
            {
                token.ThrowIfCancellationRequested();
                if (writer.BytesCommitted + writer.BytesPending > Limit * 4) throw ToolboxError.Limit();
                if (value.ValueKind == JsonValueKind.Object)
                {
                    writer.WriteStartObject();
                    IEnumerable<JsonProperty> items = value.EnumerateObject();
                    if (action == TextOperation.Sort) items = items.OrderBy(p => p.Name, StringComparer.Ordinal);
                    foreach (var property in items)
                    {
                        writer.WritePropertyName(property.Name);
                        Write(property.Value);
                    }
                    writer.WriteEndObject();
                }
                else if (value.ValueKind == JsonValueKind.Array)
                {
                    writer.WriteStartArray();
                    foreach (var item in value.EnumerateArray()) Write(item);
                    writer.WriteEndArray();
                }
                else value.WriteTo(writer);
            }
            Write(doc.RootElement);
            writer.Flush();
            if (buffer.Length > Limit * 4) throw ToolboxError.Limit();
            return Utf8.GetString(buffer.GetBuffer(), 0, (int)buffer.Length);
        }
        catch (JsonException ex) when (ex.LineNumber is long line && ex.BytePositionInLine is long position)
        {
            int start = 0;
            for (int n = 0; n < line; n++) start = Array.IndexOf(input, (byte)'\n', start) + 1;
            int length = (int)Math.Clamp(position, 0, input.Length - start);
            int column = Encoding.UTF8.GetString(input, start, length).EnumerateRunes().Count() + 1;
            throw new ToolboxError($"JSON 有误，第 {line + 1} 行，第 {column} 列。", $"Invalid JSON at line {line + 1}, column {column}.");
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException)
        {
            throw new ToolboxError("JSON 无效，请检查重复键和字符。", "Invalid JSON. Check duplicate keys and characters.");
        }
    }

    private static bool Hex(string s) => s.Length == 64 && s.All(Uri.IsHexDigit);
    internal static CheckResult Compare(string hash, string name, string list)
    {
        if (string.IsNullOrWhiteSpace(list)) return CheckResult.None;
        if (list.Length > Limit) return CheckResult.Invalid;
        list = list.Trim().TrimStart('\uFEFF');
        string? found = Hex(list) ? list : null;
        if (found == null)
        {
            using var lines = new StringReader(list);
            while (lines.ReadLine() is { } row)
            {
                if (string.IsNullOrWhiteSpace(row)) continue;
                string digest, path;
                if (row.Length > 66 && row[64] == ' ' && row[65] is '*' or ' ')
                    (digest, path) = (row[..64], row[66..]);
                else if (row.StartsWith("SHA256 (", StringComparison.OrdinalIgnoreCase) && row.LastIndexOf(") = ", StringComparison.Ordinal) is int end && end > 8)
                    (digest, path) = (row[(end + 4)..], row[8..end]);
                else return CheckResult.Invalid;
                if (!Hex(digest) || string.IsNullOrWhiteSpace(path) || path.Any(char.IsControl)) return CheckResult.Invalid;
                // A list is text, never permission to open other entries.
                if (!string.Equals(path.Replace('\\', '/').Split('/')[^1], name, StringComparison.OrdinalIgnoreCase)) continue;
                if (found != null) return CheckResult.Ambiguous;
                found = digest;
            }
        }
        if (found == null) return CheckResult.Missing;
        return string.Equals(hash, found, StringComparison.OrdinalIgnoreCase) ? CheckResult.Match : CheckResult.Different;
    }

    internal static async Task<string> Hash(string path, Action<int> report, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (!Path.IsPathFullyQualified(path) || path.StartsWith(@"\\") || path.StartsWith("//") ||
            OperatingSystem.IsWindows() && new DriveInfo(Path.GetPathRoot(path)!).DriveType == DriveType.Network)
            throw new IOException();
        var file = new FileInfo(path);
        if (!file.Exists ||
            (file.Attributes & (FileAttributes.Offline | FileAttributes.ReparsePoint | FileAttributes.Device)) != 0)
            throw new IOException();
        long size = file.Length;
        var time = file.LastWriteTimeUtc;
        await using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 65536,
            FileOptions.Asynchronous | FileOptions.SequentialScan);
        if (!stream.CanSeek || stream.Length != size || !Runtime.WorkspaceHandleMatches(stream, file.FullName)) throw new IOException();
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        byte[] bytes = new byte[128 * 1024];
        long total = 0;
        int last = -1;
        for (;;)
        {
            token.ThrowIfCancellationRequested();
            int count = await stream.ReadAsync(bytes, token).ConfigureAwait(false);
            if (count == 0) break;
            total += count;
            if (total > size) throw new IOException();
            hash.AppendData(bytes, 0, count);
            int percent = (int)(100d * total / size);
            if (percent != last) report(last = percent);
        }
        token.ThrowIfCancellationRequested();
        file.Refresh();
        if (total != size || !file.Exists || file.Length != size || time != file.LastWriteTimeUtc ||
            !Runtime.WorkspaceHandleMatches(stream, file.FullName)) throw new IOException();
        return Convert.ToHexStringLower(hash.GetHashAndReset());
    }
}
