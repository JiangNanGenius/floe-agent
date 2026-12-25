// SPDX-License-Identifier: MPL-2.0
using System.Text;
using System.Text.Json;

namespace Floe.Windows;

// Each result belongs to one live Swift pipe. Only approved byte ranges leave
// the reader. No selected path or manifest entry is opened by the child.
internal sealed class ChecksumSession : IAsyncDisposable
{
    internal static readonly ToolboxCapability Capability = new("checksum");
    private static readonly UTF8Encoding Utf8 = new(false, true);
    private readonly ToolboxPipe pipe = new(AppContext.BaseDirectory, "checksum");
    private readonly SemaphoreSlim gate = new(1);
    private readonly CancellationTokenSource lifetime = new();
    internal sealed record Result(string Algorithm, long Size, string Hex, string Name);
    private Result? last;

    // Keep the handle pinned through delivery, including the dispatch back to
    // the UI. On Windows FileShare.Read excludes replacement and writers.
    internal sealed class Input(string? path, string text) : IDisposable
    {
        private FileInfo? file;
        private DateTime modified;
        private Stream? opened;
        internal string Name => file?.Name ?? "";
        internal long Size { get; private set; }
        internal Stream Open()
        {
            if (opened != null) throw new InvalidOperationException();
            if (path == null)
            {
                if (text.Length > 1048576 || Utf8.GetByteCount(text) > 1048576)
                    throw new ToolboxError("文本不能超过 1 MiB。", "Text cannot exceed 1 MiB.");
                var bytes = Utf8.GetBytes(text);
                Size = bytes.Length;
                return opened = new MemoryStream(bytes, false);
            }
            if (!Path.IsPathFullyQualified(path) || path.StartsWith(@"\\") || path.StartsWith("//") ||
                OperatingSystem.IsWindows() && new DriveInfo(Path.GetPathRoot(path)!).DriveType == DriveType.Network)
                throw new IOException();
            file = new FileInfo(path);
            CheckAttributes();
            Size = file.Length;
            if (Size > 32L << 30) throw new ToolboxError("文件不能超过 32 GiB。", "File cannot exceed 32 GiB.");
            modified = file.LastWriteTimeUtc;
            opened = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 65536,
                FileOptions.Asynchronous | FileOptions.SequentialScan);
            Verify();
            return opened;
        }
        private void CheckAttributes()
        {
            if (file == null || !file.Exists ||
                (file.Attributes & (FileAttributes.Offline | FileAttributes.ReparsePoint | FileAttributes.Device)) != 0)
                throw new IOException();
        }
        internal void Verify()
        {
            if (file == null) return;
            file.Refresh();
            CheckAttributes();
            if (opened is not FileStream stream || !stream.CanSeek || stream.Length != Size ||
                file.Length != Size || modified != file.LastWriteTimeUtc ||
                !Runtime.WorkspaceHandleMatches(stream, file.FullName))
                throw new ToolboxError("文件已变化，请重新选择。", "The file changed. Choose it again.");
        }
        public void Dispose() => opened?.Dispose();
    }

    private static int Digits(string key) => key switch
    {
        "sha256" => 64, "sha512" => 128, "sha1" => 40, "md5" => 32, "crc32" => 8, _ => 0
    };

    private async Task<JsonDocument> Send(object request, bool connect, CancellationToken token)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(10));
        return await pipe.Exchange(JsonSerializer.Serialize(request), connect, deadline.Token);
    }

    private async Task<T> Exclusive<T>(Func<CancellationToken, Task<T>> action, CancellationToken token)
    {
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(token, lifetime.Token);
        await gate.WaitAsync(stop.Token);
        try
        {
            return await action(stop.Token);
        }
        catch
        {
            last = null;
            await pipe.Stop();
            throw;
        }
        finally { gate.Release(); }
    }

    internal Task<string[]> Algorithms(CancellationToken token) => Exclusive(async ct =>
    {
        using var doc = await Send(new { op = "algorithms" }, true, ct);
        var keys = doc.RootElement.GetProperty("algorithms").Deserialize<string[]>();
        if (keys is not { Length: 5 } || keys[0] != "sha256" || keys.Any(k => Digits(k) == 0) ||
            keys.Distinct().Count() != keys.Length) throw new InvalidDataException();
        return keys;
    }, token);

    internal Task<Result> Calculate(Input input, string algorithm, Action<int> progress, CancellationToken token) =>
        Exclusive(async ct =>
        {
            ct.ThrowIfCancellationRequested();
            last = null;
            if (Digits(algorithm) == 0) throw new InvalidDataException();
            var stream = input.Open();
            string kind = input.Name == "" ? "text" : "file";
            long offset = 0, size = input.Size;
            object request = new { op = "begin", algorithm, kind, byteCount = size };
            byte[] bytes = new byte[65536];
            bool eof = false;
            int previous = -1;
            while (true)
            {
                ct.ThrowIfCancellationRequested();
                using var response = await Send(request, request is not Chunk, ct);
                ct.ThrowIfCancellationRequested();
                var frame = response.RootElement;
                if (frame.TryGetProperty("error", out _)) throw new InvalidDataException();
                if (eof)
                {
                    if (frame.GetProperty("byteCount").GetInt64() != size ||
                        frame.GetProperty("algorithm").GetString() != algorithm ||
                        frame.GetProperty("hexadecimal").GetString() is not { } hex ||
                        hex.Length != Digits(algorithm) || !hex.All(Uri.IsHexDigit)) throw new InvalidDataException();
                    input.Verify();
                    return last = new Result(algorithm, size, hex, input.Name);
                }
                int maximum = frame.GetProperty("maximumBytes").GetInt32();
                if (frame.GetProperty("op").GetString() != "read" || frame.GetProperty("offset").GetInt64() != offset ||
                    maximum != Math.Min(bytes.Length, size - offset)) throw new InvalidDataException();
                int percent = size == 0 ? 100 : (int)(offset * 100 / size);
                if (percent != previous) progress(previous = percent);
                ct.ThrowIfCancellationRequested();
                int count = await stream.ReadAsync(bytes.AsMemory(0, Math.Max(1, maximum)), ct);
                eof = maximum == 0;
                if (eof != (count == 0)) throw new IOException();
                if (eof) input.Verify();
                request = new Chunk(offset, bytes.AsMemory(0, count));
                offset += count;
            }
        }, token);

    private sealed record Chunk(long offset, ReadOnlyMemory<byte> data)
    {
        public string op => "chunk";
    }

    internal Task<CheckResult> Compare(Result result, string candidate, CancellationToken token)
    {
        if (candidate.Length > 131072 || Utf8.GetByteCount(candidate) > 131072)
            return Task.FromResult(CheckResult.Invalid);
        if (string.IsNullOrWhiteSpace(candidate)) return Task.FromResult(CheckResult.None);
        return Exclusive(async _ =>
        {
            if (last == null) throw new IOException();
            if (!ReferenceEquals(last, result)) return CheckResult.None;
            // Let an in-flight comparison drain when the next edit arrives.
            using var doc = await Send(new { op = "compare", filename = result.Name, candidate }, false, lifetime.Token);
            return doc.RootElement.GetProperty("comparison").GetString() switch
            {
                "match" => CheckResult.Match, "mismatch" => CheckResult.Different,
                "missing" => CheckResult.Missing, "ambiguous" => CheckResult.Ambiguous,
                "invalid" => CheckResult.Invalid, _ => throw new InvalidDataException()
            };
        }, token);
    }

    public async ValueTask DisposeAsync()
    {
        lifetime.Cancel();
        await gate.WaitAsync();
        try { last = null; await pipe.Stop(); }
        finally { gate.Release(); lifetime.Dispose(); }
    }
}
