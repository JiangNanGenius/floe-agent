// SPDX-License-Identifier: MPL-2.0
using SkiaSharp;
using System.Security.Cryptography;

namespace Floe.Windows;

// One self-contained archive per canvas. The library never owns an imported path.
internal sealed record CreativeLayer(Guid Id, string Text, double X, double Y, double Width, double Height,
                                     byte[]? Picture = null, Guid? Asset = null, string? Title = null);
internal sealed record CreativeBoard(Guid Id, Guid Document, string Name, CreativeLayer[] Layers)
{
    internal const int Width = 1200, Height = 800, MaxLayers = 64;
    internal static CreativeBoard Create(string name) => new(Guid.NewGuid(), Guid.NewGuid(), CheckName(name), []);
    internal static string CheckName(string name)
    {
        name = name.Trim();
        if (name.Length is < 1 or > 100 || name.Any(char.IsControl)) throw new InvalidDataException();
        return name;
    }

    internal CreativeBoard Add(string text, byte[]? picture = null)
    {
        if (Layers.Length >= MaxLayers) throw new InvalidDataException();
        double w = 360, h = 144;
        if (picture != null)
        {
            var size = CreativeStorage.ImageSize(picture);
            var factor = Math.Min(540d / size.Width, 420d / size.Height);
            w = Math.Max(1, Math.Round(size.Width * factor));
            h = Math.Max(1, Math.Round(size.Height * factor));
        }
        else if (string.IsNullOrWhiteSpace(text) || text.Length > 2048) throw new InvalidDataException();
        var offset = 44 + Layers.Length % 10 * 28;
        double x = offset, y = offset;
        int index = Layers.Length;
        // Give new text the same free-space search as images. Never move existing layers.
        var positions = from top in Layers.Select(l => l.Y + l.Height + 12).Prepend(44d)
                        from left in Layers.Select(l => l.X + l.Width + 12).Prepend(44d)
                        where left + w <= Width && top + h <= Height &&
                              !Layers.Any(l => left < l.X + l.Width && left + w > l.X &&
                                              top < l.Y + l.Height && top + h > l.Y)
                        select (left, top);
        if (positions.FirstOrDefault() is { left: > 0 } free) (x, y) = free;
        if (picture != null)
        {
            // Keep pictures behind text even when only the fallback position fits.
            int firstText = Array.FindIndex(Layers, l => l.Picture == null);
            if (firstText >= 0) index = firstText;
        }
        var added = new CreativeLayer(Guid.NewGuid(), text, x, y, w, h,
                                      picture, picture == null ? null : Guid.NewGuid());
        return this with { Layers = [..Layers[..index], added, ..Layers[index..]] };
    }

    internal CreativeBoard Move(Guid id, double x, double y)
    {
        if (!double.IsFinite(x) || !double.IsFinite(y)) throw new InvalidDataException();
        var layer = Layers.Single(l => l.Id == id);
        var replacement = layer with { X = Math.Clamp(x, 0, Width - layer.Width), Y = Math.Clamp(y, 0, Height - layer.Height) };
        return this with { Layers = Layers.Select(l => l.Id == id ? replacement : l).ToArray() };
    }
}

internal sealed class CreativeStorage
{
    internal const int MaxBytes = 8 * 1024 * 1024;
    internal sealed record Entry(Guid Id, string Name, bool Deleted, string Hash, string Text, DateTime Updated);
    internal sealed record Snapshot(CreativeBoard Board, string Hash);
    private readonly string root;
    private readonly long stamp;
    private static readonly object Gate = new();
    internal CreativeStorage(string parent)
    {
        Local(parent);
        ProjectGrant.RootStamp(parent);
        root = Path.Combine(parent, "Creative");
        Directory.CreateDirectory(root);
        stamp = ProjectGrant.RootStamp(root);
    }
    private static void Local(string path)
    {
        if (!WorkspaceFolder.LocalName(path, out var full) || !WorkspaceFolder.Paths.Equals(path, full) ||
            path.StartsWith('\\') || path.StartsWith("//", StringComparison.Ordinal) ||
            OperatingSystem.IsWindows() && (new DriveInfo(Path.GetPathRoot(path)!).DriveType == DriveType.Network ||
                path.AsSpan(2).Contains(':'))) throw new IOException();
    }
    private string FileOf(Guid id, bool deleted = false)
    {
        if (stamp != ProjectGrant.RootStamp(root)) throw new IOException();
        return Path.Combine(root, id.ToString("N") + (deleted ? ".trash" : ".board"));
    }

    internal static (int Width, int Height, string Extension) ImageSize(byte[] picture)
    {
        if (picture.Length is 0 or > MaxBytes) throw new InvalidDataException();
        using var stream = new MemoryStream(picture, false);
        using var codec = SKCodec.Create(stream) ?? throw new InvalidDataException();
        var info = codec.Info;
        if (info.Width is < 1 or > 8192 || info.Height is < 1 or > 8192 ||
            (long)info.Width * info.Height > 12_000_000 ||
            codec.EncodedOrigin != SKEncodedOrigin.TopLeft ||
            codec.EncodedFormat is not (SKEncodedImageFormat.Png or SKEncodedImageFormat.Jpeg) ||
            codec.FrameCount > 1) throw new InvalidDataException();
        using var pixels = new SKBitmap(new SKImageInfo(info.Width, info.Height));
        if (pixels.GetPixels() == IntPtr.Zero || codec.GetPixels(pixels.Info, pixels.GetPixels()) != SKCodecResult.Success)
            throw new InvalidDataException();
        return (info.Width, info.Height, codec.EncodedFormat == SKEncodedImageFormat.Png ? "png" : "jpg");
    }
    internal static byte[] Read(string path, CancellationToken ct)
    {
        Local(path);
        ct.ThrowIfCancellationRequested();
        return new WorkspaceFolder(Path.GetDirectoryName(path)!).Read(Path.GetFileName(path), MaxBytes, ct);
    }
    internal static string Hash(byte[] data) => Convert.ToHexStringLower(SHA256.HashData(data));
    internal (List<Entry> Entries, int Failed) List(CancellationToken ct)
    {
        var entries = new List<Entry>();
        int failed = 0;
        _ = FileOf(Guid.Empty);
        foreach (var path in Directory.EnumerateFiles(root))
        {
            ct.ThrowIfCancellationRequested();
            var ext = Path.GetExtension(path);
            if (ext is not (".board" or ".trash")) continue;
            if (entries.Count + failed >= 256) throw new InvalidDataException();
            try
            {
                var id = Guid.ParseExact(Path.GetFileNameWithoutExtension(path), "N");
                var bytes = Read(FileOf(id, ext == ".trash"), ct);
                var (name, text) = CreativeArchive.ReadSummary(bytes, id);
                entries.Add(new(id, name, ext == ".trash", Hash(bytes), text, File.GetLastWriteTimeUtc(path)));
            }
            catch (Exception e) when (e is not OperationCanceledException) { failed++; }
        }
        return (entries.OrderByDescending(e=>e.Updated).ThenBy(e => e.Name, StringComparer.CurrentCultureIgnoreCase).ToList(), failed);
    }
    internal Snapshot Open(Entry entry, CancellationToken ct)
    {
        if (entry.Deleted) throw new InvalidOperationException();
        var bytes = Read(FileOf(entry.Id), ct);
        var board = CreativeArchive.Load(bytes, ct);
        if (board.Id != entry.Id || Hash(bytes) != entry.Hash) throw new IOException();
        return new(board, entry.Hash);
    }
    internal void ToggleTrash(Entry entry, CancellationToken ct) =>
        MoveArchive(entry.Id,entry.Hash,entry.Deleted,ct);

    internal void MoveToTrash(Snapshot snapshot, CancellationToken ct) =>
        MoveArchive(snapshot.Board.Id,snapshot.Hash,false,ct);

    void MoveArchive(Guid id, string expected, bool deleted, CancellationToken ct)
    {
        lock (Gate)
        {
            string path = FileOf(id,deleted);
            if (Hash(Read(path, ct)) != expected) throw new IOException();
            ct.ThrowIfCancellationRequested();
            File.Move(path,FileOf(id,!deleted),false);
        }
    }
    internal Snapshot Save(CreativeBoard value, string? expected, CancellationToken ct)
    {
        byte[] bytes = CreativeArchive.Encode(value, ct);
        lock (Gate)
        {
            var path = FileOf(value.Id);
            if (expected == null && Directory.EnumerateFiles(root).Take(256).Count() >= 256)
                throw new InvalidDataException();
            if (File.Exists(FileOf(value.Id, true))) throw new IOException();
            Write(path, bytes, ct, expected);
        }
        return new(value, Hash(bytes));
    }
    internal static void Export(string path, byte[] data, string extension, CancellationToken ct)
    {
        if (extension is not (".png" or ".floeCanvas") || !Path.GetExtension(path).Equals(extension, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException();
        Write(path, data, ct, null);
    }
    private static void Write(string path, byte[] bytes, CancellationToken ct, string? expected)
    {
        Local(path);
        var folder = Path.GetDirectoryName(path)!;
        var identity = ProjectGrant.RootStamp(folder);
        if (bytes.Length is < 1 or > MaxBytes) throw new InvalidDataException();
        var temp = Path.Combine(folder, "floe-" + Guid.NewGuid().ToString("N") + ".tmp");
        ct.ThrowIfCancellationRequested();
        bool staged = false;
        try
        {
            using (var io = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                staged = true;
                io.Write(bytes);
                io.Flush(true);
            }
            if (identity != ProjectGrant.RootStamp(folder) || !Read(temp, ct).AsSpan().SequenceEqual(bytes) ||
                expected != null && Hash(Read(path, ct)) != expected) throw new IOException();
            ct.ThrowIfCancellationRequested();
            File.Move(temp, path, expected != null);
            staged = false;
        }
        finally
        {
            if (staged && ProjectGrant.RootStamp(folder) == identity) File.Delete(temp);
        }
    }
}
