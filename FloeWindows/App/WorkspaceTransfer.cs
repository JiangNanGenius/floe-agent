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
}
