// SPDX-License-Identifier: MPL-2.0
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;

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
                { Indented = action == TextOperation.Format, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping });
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
}
