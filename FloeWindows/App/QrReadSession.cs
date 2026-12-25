// SPDX-License-Identifier: MPL-2.0
using System.Text;
using System.Text.Json;

namespace Floe.Windows;

internal static class QrReadSession
{
    internal static readonly ToolboxCapability Capability = new("qrRead");

    internal static async Task<string[]> Read(string path, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        // Keep the same local-only snapshot, EXIF and white background as photo measurement.
        byte[] pixels;
        int width, height;
        using (var image = PhotoDrawing.Decode(CreativeStorage.Read(path, token)))
        {
            width = image.Width;
            height = image.Height;
            pixels = image.Luminance(token);
        }
        var pipe = new ToolboxPipe(AppContext.BaseDirectory, "qrRead");
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(TimeSpan.FromSeconds(15));
        var ct = timeout.Token;
        try
        {
            int offset = 0;
            bool eof = false;
            object request = new { op = "begin", width, height };
            while (true)
            {
                ct.ThrowIfCancellationRequested();
                using var doc = await pipe.Exchange(JsonSerializer.Serialize(request), offset == 0 && !eof, ct);
                ct.ThrowIfCancellationRequested();
                var frame = doc.RootElement;
                if (frame.TryGetProperty("error", out var error))
                {
                    if (error.GetString() == "limit")
                        throw new ToolboxError("二维码过多，请选择局部图片。", "Too many QR codes. Choose a cropped image.");
                    throw new InvalidDataException();
                }
                if (eof) return Results(frame);
                int count = Math.Min(65536, pixels.Length - offset);
                if (frame.EnumerateObject().Count() != 3 || frame.GetProperty("op").GetString() != "read" ||
                    frame.GetProperty("offset").GetInt32() != offset ||
                    frame.GetProperty("maximumBytes").GetInt32() != count) throw new InvalidDataException();
                request = new { op = "chunk", offset, data = pixels.AsMemory(offset, count) };
                eof = count == 0;
                offset += count;
            }
        }
        finally { await pipe.Stop(); }
    }

    internal static string[] Results(JsonElement frame)
    {
        if (frame.EnumerateObject().Count() != 1 || !frame.TryGetProperty("results", out var array) ||
            array.ValueKind != JsonValueKind.Array || array.GetArrayLength() > 64) throw new InvalidDataException();
        return array.EnumerateArray().Select(item =>
            item.GetString() is { } value && Encoding.UTF8.GetByteCount(value) <= 8192
                ? value : throw new InvalidDataException()).ToArray();
    }
}
