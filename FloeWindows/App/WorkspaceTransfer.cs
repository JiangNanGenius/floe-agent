// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Host;
using Microsoft.Win32.SafeHandles;
using System.Runtime.InteropServices;
using System.Text;

namespace Floe.Windows;

// The preview digest is mandatory. No cross-volume copy/delete and no replacement.
internal static partial class WorkspaceTransfer
{
    internal enum Status { Moved, Recycled, Conflict, Changed, Invalid, Unsupported, Cancelled, Failed, Uncertain, Created }
    internal sealed record Result(Status State, string? Relative = null);
    internal sealed record Target(string Relative, long Stamp);
    private const FileAttributes Excluded = FileAttributes.ReparsePoint | FileAttributes.Device |
        FileAttributes.System | FileAttributes.Offline | FileAttributes.Hidden;
    private static readonly SemaphoreSlim Gate = new(1,1);

    internal static Target Destination(WorkspaceFolder folder, string directory)
    {
        var parent = directory=="." ? folder.Root : Resolve(folder,directory,true);
        return new(directory,ProjectGrant.RootStamp(parent));
    }

    static string Resolve(WorkspaceFolder folder, string relative, bool directory)
    {
        if (folder.Version != ProjectGrant.RootStamp(folder.Root) || string.IsNullOrWhiteSpace(relative) ||
            Path.IsPathRooted(relative) || relative.Length > 4096 || relative.Contains('\0') ||
            (OperatingSystem.IsWindows() && new DriveInfo(Path.GetPathRoot(folder.Root)!).DriveType != DriveType.Fixed))
            throw new IOException();
        var parts = relative.Split('/','\\');
        if (parts.Length > 64 || parts.Any(p=>p is "" or "." or ".." || p.StartsWith('.') || p.EndsWith('.') ||
            p.EndsWith(' ') || p.Any(char.IsControl) || p.IndexOfAny([':', '*', '?', '"', '<', '>', '|']) >= 0))
            throw new IOException();
        var guard = new WorkspaceGuard(folder.Root);
        string full = folder.Root;
        for (int i = 0; i < parts.Length; ++i)
        {
            full = Path.Combine(full,parts[i]);
            var flags = File.GetAttributes(full);
            if ((flags & Excluded) != 0 || flags.HasFlag(FileAttributes.Directory) != (directory || i < parts.Length-1))
                throw new IOException();
        }
        if (!WorkspaceFolder.Paths.Equals(full,guard.Resolve(relative,false))) throw new IOException();
        return full;
    }

    internal static bool Drawing(string relative) =>
        Path.GetExtension(relative).ToLowerInvariant() is ".dwg" or ".dxf" or ".step" or ".stp";

    // File type only. The live local preview and its explicit Open action authorize the handoff.
    internal static bool PdfPreview(WorkspaceFolder.Document? preview) =>
        preview is { External: true, Image: false, Text: null } &&
        string.Equals(Path.GetExtension(preview.Path), ".pdf", StringComparison.OrdinalIgnoreCase);

    // Recognition only. No CAD parser, attachment, renderer or shell fallback.
    private static bool DrawingHeader(string path, ReadOnlySpan<byte> bytes)
    {
        string ext = Path.GetExtension(path).ToLowerInvariant();
        if (ext == ".dwg")
            return bytes.Length >= 6 && bytes.StartsWith("AC10"u8) &&
                bytes[4] is >= 48 and <= 57 && bytes[5] is >= 48 and <= 57;
        if (ext == ".dxf" && bytes.StartsWith("AutoCAD Binary DXF\r\n\x1a\0"u8)) return true;
        if (bytes.StartsWith("\uFEFF"u8)) bytes = bytes[3..];
        var text = Encoding.ASCII.GetString(bytes).TrimStart();
        const string step = "ISO-10303-21;";
        if (ext is ".step" or ".stp") return text.StartsWith(step, StringComparison.Ordinal)
            && text[step.Length..].TrimStart().StartsWith("HEADER;", StringComparison.Ordinal);
        if (ext != ".dxf") return false;
        using var reader = new StringReader(text);
        while (reader.ReadLine()?.Trim() is { } code)
        {
            if (code == "999") { reader.ReadLine(); continue; }
            return code == "0" && reader.ReadLine()?.Trim() == "SECTION" && reader.ReadLine()?.Trim() == "2";
        }
        return false;
    }

    internal sealed record OpenVersion(string Path, (uint Volume, ulong Index) Id, long Created, long Modified,
        long Length, string? Header)
    {
        // An editor may change the contents in place. A replacement or a Save As
        // target requires an explicit new selection, even at the same timestamp.
        internal bool SameOriginal(OpenVersion other) => Id.Index != 0 && Id == other.Id &&
            Created == other.Created && Path == other.Path;

        internal bool MatchesPreview(OpenVersion other) => SameOriginal(other) &&
            Modified == other.Modified && Length == other.Length;
    }

    internal static WorkspaceFolder.Document PreviewOriginal(WorkspaceFolder folder, string relative, Target parent,
        CancellationToken token, OpenVersion? original, out OpenVersion? version)
    {
        version = null;
        token.ThrowIfCancellationRequested();
        string path = Resolve(folder,relative,false);
        using var directories = new DirectoryPins();
        directories.Hold(Path.GetDirectoryName(path)!);
        using var file = new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.Read);
        if (FolderIdentity(folder,parent.Relative) != parent || !Runtime.WorkspaceHandleMatches(file,path))
            throw new DocumentFlow.Changed();
        var current = new OpenVersion(path,Runtime.WorkspaceFileId(file),File.GetCreationTimeUtc(path).Ticks,
            File.GetLastWriteTimeUtc(path).Ticks,file.Length,null);
        if (original != null && !original.SameOriginal(current)) throw new DocumentFlow.Changed();
        // Binary/oversize drawings can still be offered to a viewer after header validation.
        version = current;
        return folder.Preview(relative,token,file);
    }

    // Preserve identity through dispatch. Share read/write with the associated app, never delete.
    internal sealed class OpenPin : IDisposable
    {
        readonly DirectoryPins directories = new();
        readonly FileStream held, check;
        readonly bool viewPdf;
        internal OpenVersion Version { get; }

        internal OpenPin(WorkspaceFolder folder, string relative, Target parent, CancellationToken token,
            OpenVersion? expected = null, WorkspaceFolder.Document? preview = null)
        {
            token.ThrowIfCancellationRequested();
            string path = Resolve(folder, relative, false);
            try
            {
                directories.Hold(Path.GetDirectoryName(path)!);
                held = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                if (!held.CanSeek || !Runtime.WorkspaceHandleMatches(held, path) ||
                    FolderIdentity(folder, parent.Relative) != parent ||
                    !WorkspaceFolder.Paths.Equals(Resolve(folder, relative, false), path)) throw new IOException();
                viewPdf = PdfPreview(preview) && preview?.Path == path;
                if (!viewPdf && (File.GetAttributes(path) & FileAttributes.ReadOnly) != 0) throw new UnauthorizedAccessException();
                // Keep writers out until the last access check on the UI thread.
                check = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
                if (!Runtime.WorkspaceHandleMatches(check, path)) throw new IOException();
                (uint, ulong) id = OperatingSystem.IsWindows() ? Runtime.WorkspaceFileId(held) :
                    Program.Smoke ? default : throw new PlatformNotSupportedException();
                string? header = null;
                if (Drawing(relative))
                {
                    var prefix = new byte[(int)Math.Min(4096,check.Length)];
                    check.ReadExactly(prefix);
                    if (!DrawingHeader(path,prefix)) throw new InvalidDataException();
                    header = Utf8Text.Sha256Hex(prefix);
                }
                Version = new(path,id,File.GetCreationTimeUtc(path).Ticks,File.GetLastWriteTimeUtc(path).Ticks,
                    check.Length,header);
                if (expected != null)
                {
                    if (Version != expected) throw new DocumentFlow.Changed();
                    if (header == null && preview?.External != true) throw new InvalidDataException();
                    if (preview != null)
                    {
                        if (preview.Path != path || check.Length > WorkspaceFolder.MaxBytes ||
                            check.Length != preview.Bytes.Length) throw new DocumentFlow.Changed();
                        check.Position = 0;
                        var bytes = new byte[preview.Bytes.Length];
                        check.ReadExactly(bytes);
                        if (!bytes.AsSpan().SequenceEqual(preview.Bytes)) throw new DocumentFlow.Changed();
                    }
                }
                token.ThrowIfCancellationRequested();
            }
            catch { Dispose(); throw; }
        }

        internal void Verify(WorkspaceFolder folder, string relative, Target parent)
        {
            string path = Resolve(folder,relative,false);
            if (path != Version.Path || FolderIdentity(folder,parent.Relative) != parent ||
                !Runtime.WorkspaceHandleMatches(held,path) || held.Length != Version.Length ||
                File.GetLastWriteTimeUtc(path).Ticks != Version.Modified ||
                File.GetCreationTimeUtc(path).Ticks != Version.Created) throw new DocumentFlow.Changed();
            if (!viewPdf && (File.GetAttributes(path) & FileAttributes.ReadOnly) != 0) throw new UnauthorizedAccessException();
            check.Dispose();
            // The existing PDF viewer handoff needs read access. This does not constrain the receiving app.
            using var access = new FileStream(path, FileMode.Open, viewPdf ? FileAccess.Read : FileAccess.ReadWrite, FileShare.Read);
            if (!Runtime.WorkspaceHandleMatches(access,path) || access.Length != Version.Length ||
                File.GetLastWriteTimeUtc(path).Ticks != Version.Modified) throw new DocumentFlow.Changed();
        }

        public void Dispose() { check?.Dispose(); held?.Dispose(); directories.Dispose(); }
    }

    private static bool Occupied(string full)
    {
        try { _ = File.GetAttributes(full); return true; }
        catch (FileNotFoundException) { return false; }
    }

    internal static Task<Result> MoveAsync(WorkspaceFolder folder, string source, Target target, string expectedHash,
        bool keepBoth, CancellationToken token, Func<bool> fresh) =>
        Execute(folder,source,target,expectedHash,keepBoth,token,fresh,null);

    // Renames stay in the captured parent and use the same exclusive move
    // as transfers. Do not turn an ordinary document into a launcher.
    internal static bool ValidRename(string source, string name) =>
        FolderName(name) && !WorkspaceFolder.Paths.Equals(name,Path.GetFileName(source)) &&
        Path.GetExtension(name).Equals(Path.GetExtension(source),StringComparison.OrdinalIgnoreCase);

    internal static Task<Result> RenameAsync(WorkspaceFolder folder,string source,Target parent,
        string expectedHash,string name,CancellationToken token,Func<bool> fresh) =>
        Execute(folder,source,parent,expectedHash,false,token,fresh,null,name);

    internal static Task<Result> RecycleAsync(WorkspaceFolder folder, string source, string expectedHash,
        CancellationToken token, Func<bool> fresh) =>
        Execute(folder,source,null,expectedHash,false,token,fresh,WorkspaceTransferShell.Recycle);

    internal static async Task<Result> Execute(WorkspaceFolder folder, string source, Target? target, string expectedHash,
        bool keepBoth, CancellationToken token, Func<bool> fresh, Func<string,Func<bool>,Status>? recycle, string? renameTo=null)
    {
        if (renameTo != null && (target == null || keepBoth || !ValidRename(source,renameTo)))
            return new(Status.Invalid);
        if (expectedHash is not {Length:64} || !expectedHash.All(char.IsAsciiHexDigit) || (target == null) != (recycle != null))
            return new(Status.Invalid);
        try
        {
            await Gate.WaitAsync(token).ConfigureAwait(false);
            try
            {
                return await Task.Run(() => Commit(folder,source,target,expectedHash,keepBoth,token,fresh,recycle,renameTo),token)
                    .ConfigureAwait(false);
            }
            finally { Gate.Release(); }
        }
        catch (OperationCanceledException) { return new(Status.Cancelled); }
        catch (Exception) { return new(Status.Failed); }
    }

    static Result Commit(WorkspaceFolder folder,string source,Target? target,string expectedHash,bool keepBoth,
                         CancellationToken token,Func<bool> fresh,Func<string,Func<bool>,Status>? recycle, string? renameTo=null)
    {
        bool started = false;
        try
        {
            token.ThrowIfCancellationRequested();
            string full = Resolve(folder,source,false);
            if (!Utf8Text.Sha256Hex(folder.Read(source, WorkspaceFolder.MaxBytes,token)).Equals(expectedHash,StringComparison.OrdinalIgnoreCase))
                return new(Status.Changed);
            var parent = Path.GetDirectoryName(full)!;
            string destination = target == null ? parent : target.Relative=="." ? folder.Root : Resolve(folder,target.Relative,true);
            if (target != null && WorkspaceFolder.Paths.Equals(parent,destination) != (renameTo!=null))
                return new(Status.Invalid);
            using var pins = new DirectoryPins();
            pins.Hold(parent);
            if (target!=null && renameTo==null) pins.Hold(destination);
            string file = renameTo ?? Path.GetFileName(full);
            string output = Path.Combine(destination,file);
            if (target != null && Occupied(output))
            {
                if (!keepBoth) return new(Status.Conflict);
                int i = 2;
                do
                {
                    if (i>256) return new(Status.Conflict);
                    token.ThrowIfCancellationRequested();
                    output = Path.Combine(destination,$"{Path.GetFileNameWithoutExtension(file)} ({i++}){Path.GetExtension(file)}");
                } while (Occupied(output));
            }
            string to = Path.GetRelativePath(folder.Root,output);
            var guard = new WorkspaceGuard(folder.Root);
            if (!WorkspaceFolder.Paths.Equals(output,guard.Resolve(to,true))) return new(Status.Invalid);
            using var held = Open(full, target!=null);
            bool Current()
            {
                if (token.IsCancellationRequested || !fresh() || token.IsCancellationRequested) return false;
                if (target!=null && Destination(folder,target.Relative)!=target) return false;
                if (!WorkspaceFolder.Paths.Equals(Resolve(folder,source,false),full) ||
                    !Runtime.WorkspaceHandleMatches(held,full) || held.Length>WorkspaceFolder.MaxBytes) return false;
                held.Position=0;
                var data=new byte[checked((int)held.Length)];
                held.ReadExactly(data);
                return !token.IsCancellationRequested && held.Length==data.Length &&
                    Utf8Text.Sha256Hex(data).Equals(expectedHash,StringComparison.OrdinalIgnoreCase);
            }
            if (!Current()) return new(token.IsCancellationRequested ? Status.Cancelled : Status.Changed);
            if (recycle!=null)
            {
                started = true;
                var state = recycle(full,Current);
                return new(state==Status.Recycled && Occupied(full) ? Status.Uncertain : state);
            }
            guard.EnsureChainCheckForCommit(output);
            if (Occupied(output)) return new(Status.Conflict);
            if (token.IsCancellationRequested || !fresh() || token.IsCancellationRequested) return new(Status.Cancelled);
            if (Destination(folder,target!.Relative)!=target || !WorkspaceFolder.Paths.Equals(Resolve(folder,source,false),full))
                return new(Status.Changed);
            token.ThrowIfCancellationRequested();
            if (!Rename(held,full,output)) return new(Occupied(output) ? Status.Conflict : Status.Failed);
            started = true;
            if (!Runtime.WorkspaceHandleMatches(held,output) || !WorkspaceFolder.Paths.Equals(Resolve(folder,to,false),output))
                return new(Status.Uncertain);
            return new(Status.Moved,to);
        }
        catch (OperationCanceledException) { return new(started ? Status.Uncertain : Status.Cancelled); }
        catch (Exception) { return new(started ? Status.Uncertain : Status.Failed); }
    }

    // Windows keeps the directory chain stable throughout a commit. The file
    // handle used for the final digest is also the handle passed to rename.
    sealed class DirectoryPins : IDisposable
    {
        readonly List<SafeFileHandle> handles = [];
        public void Hold(string parent)
        {
            if (!OperatingSystem.IsWindows()) return;
            for (var d=new DirectoryInfo(parent);d?.Parent!=null;d=d.Parent)
            {
                var h=CreateFileW(d.FullName,0x80,3,0,3,0x02200000,0);
                handles.Add(h);
                if (h.IsInvalid || (File.GetAttributes(d.FullName)&FileAttributes.ReparsePoint)!=0) throw new IOException();
            }
        }
        public void Dispose() { foreach(var h in handles) h.Dispose(); }
    }
    static FileStream Open(string path,bool move)
    {
        if (!OperatingSystem.IsWindows()) return File.OpenRead(path);
        var h=CreateFileW(path,move ? 0x80010000u : 0x80000000u,move ? 1u : 5u,0,3,0x00200000,0);
        try
        {
            if (h.IsInvalid) throw new IOException();
            return new FileStream(h,FileAccess.Read);
        }
        catch { h.Dispose(); throw; }
    }
    static bool Rename(FileStream file,string from,string to)
    {
        if (OperatingSystem.IsMacOS()) return renamex_np(from,to,4)==0; // RENAME_EXCL
        if (!OperatingSystem.IsWindows()) return false;
        var name=Encoding.Unicode.GetBytes(to);
        int offset=2*IntPtr.Size;
        var info=new byte[offset+4+name.Length+2]; // ReplaceIfExists = FALSE, RootDirectory = NULL
        BitConverter.TryWriteBytes(info.AsSpan(offset),name.Length);
        name.CopyTo(info,offset+4);
        return SetFileInformationByHandle(file.SafeFileHandle,3,info,(uint)info.Length);
    }
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
    static extern SafeFileHandle CreateFileW(string path,uint access,uint share,nint sa,uint mode,uint attrs,nint template);
    [DllImport("kernel32.dll",ExactSpelling=true)]
    static extern bool SetFileInformationByHandle(SafeFileHandle handle,int kind,byte[] data,uint size);
    [DllImport("libSystem.dylib",ExactSpelling=true)]
    static extern int renamex_np(string source,string dest,uint flags);

    // The displayed list and the click must identify the same directories, even
    // if a replacement inherited its predecessor's creation timestamp.
    internal sealed record TerminalPath(string Path, (uint,ulong) Root, (uint,ulong) Directory);

    internal static TerminalPath? TerminalIdentity(WorkspaceFolder folder, Target? target)
    {
        if (!OperatingSystem.IsWindows() || target == null) return null;
        try
        {
            if (FolderIdentity(folder,target.Relative) != target) return null;
            var path = target.Relative == "." ? folder.Root : Resolve(folder,target.Relative,true);
            if (path.Length >= 259 || !WorkspaceFolder.LocalName(path,out var clean) || clean != path) return null;
            (uint,ulong) Id(string name)
            {
                using var handle = CreateFileW(name,0x80,3,0,3,0x02200000,0);
                return Runtime.TerminalDirectoryId(handle,name);
            }
            var root = Id(folder.Root);
            return new(path,root,target.Relative == "." ? root : Id(path));
        }
        catch (Exception e) when (e is not OutOfMemoryException) { return null; }
    }

    // Use the OS command interpreter in a fresh console. /D disables AutoRun.
    // No /C or /K, shell association, PATH search, profile or user command.
    internal static bool OpenTerminal(WorkspaceFolder folder, Target target, TerminalPath expected, Func<bool> current)
    {
        if (!OperatingSystem.IsWindows() || Program.Smoke) return false;
        if (!current() || TerminalIdentity(folder,target) != expected) throw new IOException();
        using var pins = new DirectoryPins();
        pins.Hold(expected.Path);
        var system = Environment.SystemDirectory;
        if (string.IsNullOrEmpty(system) || !Path.IsPathFullyQualified(system) ||
            system.IndexOfAny([';', '\0']) >= 0 || Path.GetDirectoryName(system) is not { Length: > 0 } windows ||
            !string.Equals(Path.GetFileName(system),"System32",StringComparison.OrdinalIgnoreCase)) return false;
        string executable = Path.Combine(system,"cmd.exe");
        if (!File.Exists(executable) || (File.GetAttributes(executable) & FileAttributes.ReparsePoint) != 0) return false;
        using var binary = new FileStream(executable,FileMode.Open,FileAccess.Read,FileShare.Read);
        // Windows system binaries can be hard-linked into the component store.
        if (!Runtime.TerminalPathMatches(binary.SafeFileHandle,executable)) return false;
        if (TerminalIdentity(folder,target) != expected || !current()) throw new IOException();
        var startup = new ConsoleStartup { Size = (uint)Marshal.SizeOf<ConsoleStartup>() };
        // Handle inheritance and environment inheritance are independent. Supply a
        // sorted UTF-16LE block, never the app's environment or a null fallback.
        byte[] environment = Encoding.Unicode.GetBytes(
            $"ComSpec={executable}\0PATH={system}\0SystemRoot={windows}\0\0");
        const uint newConsole = 0x10, unicodeEnvironment = 0x400;
        if (!CreateProcessW(executable,new StringBuilder("cmd.exe /D"),0,0,false,
                            newConsole | unicodeEnvironment,environment,expected.Path,ref startup,out var child))
            return false;
        CloseHandle(child.Thread);
        CloseHandle(child.Process);
        return true; // launch accepted, not proof of the resulting prompt or cwd
    }

    [StructLayout(LayoutKind.Sequential)]
    struct ConsoleStartup
    {
        public uint Size;
        public nint Reserved, Desktop, Title;
        public uint X, Y, Width, Height, Columns, Rows, Fill, Flags;
        public ushort Show, ExtraSize;
        public nint Extra, Input, Output, Error;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct ConsoleProcess { public nint Process, Thread; public uint ProcessId, ThreadId; }

    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
    static extern bool CreateProcessW(string application,StringBuilder arguments,nint processSecurity,nint threadSecurity,
        bool inherit,uint flags,[In] byte[] environment,string directory,ref ConsoleStartup startup,out ConsoleProcess process);
    [DllImport("kernel32.dll",ExactSpelling=true)]
    static extern bool CloseHandle(nint handle);
}

internal sealed partial class Runtime
{
    internal static bool TerminalPathMatches(SafeFileHandle handle,string path)
    {
        if (handle.IsInvalid) return false;
        var resolved = new StringBuilder(32768);
        uint n = GetFinalPathNameByHandle(handle,resolved,(uint)resolved.Capacity,0);
        return n > 0 && n < resolved.Capacity &&
            string.Equals(resolved.ToString(),@"\\?\" + path,StringComparison.OrdinalIgnoreCase);
    }

    internal static (uint,ulong) TerminalDirectoryId(SafeFileHandle handle,string path)
    {
        if (!TerminalPathMatches(handle,path) || !GetFileInformationByHandle(handle,out var info) ||
            (info.IndexHigh | info.IndexLow) == 0 || !Directory.Exists(path) ||
            (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0) throw new IOException();
        return (info.Volume,((ulong)info.IndexHigh << 32) | info.IndexLow);
    }
}
