// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Host;
using System.Runtime.InteropServices;
using System.Text;

namespace Floe.Windows;

internal static partial class WorkspaceTransfer
{
    // Create exactly one child. Directory.CreateDirectory silently reuses existing
    // names and can recreate missing ancestors, both wrong for this command.
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,ExactSpelling=true,SetLastError=true)]
    private static extern bool CreateDirectoryW(string path,nint security);
    [DllImport("libSystem.dylib",EntryPoint="mkdir",SetLastError=true)]
    private static extern int MakeLocalDirectory(string path,uint mode);

    internal static Target? FolderIdentity(WorkspaceFolder folder,string relative)
    {
        try
        {
            if ((!OperatingSystem.IsWindows() && !OperatingSystem.IsMacOS()) ||
                ProjectGrant.RootStamp(folder.Root)!=folder.Version ||
                OperatingSystem.IsWindows() && new DriveInfo(Path.GetPathRoot(folder.Root)!).DriveType != DriveType.Fixed)
                return null;
            return Destination(folder,relative);
        }
        catch (Exception e) when (e is not OutOfMemoryException) { return null; }
    }

    internal static bool FolderName(string name)
    {
        if (string.IsNullOrWhiteSpace(name) || name != name.Trim() || name[0] is '.' or '~' || name.EndsWith('.') ||
            name.Any(char.IsControl) || name.IndexOfAny(['/', '\\', ':', '*', '?', '"', '<', '>', '|']) >= 0 ||
            Encoding.UTF8.GetByteCount(name)>255) return false;
        string stem = name.Split('.',2)[0].TrimEnd().ToUpperInvariant();
        return stem is not ("CON" or "PRN" or "AUX" or "NUL" or "CONIN$" or "CONOUT$") &&
            !(stem.Length == 4 && (stem.StartsWith("COM") || stem.StartsWith("LPT")) &&
                "0123456789¹²³".Contains(stem[3]));
    }

    internal static async Task<Result> CreateFolderAsync(WorkspaceFolder folder,Target parent,string leaf,
        CancellationToken token,Func<bool> active)
    {
        if (!FolderName(leaf)) return new(Status.Invalid);
        bool created = false;
        try
        {
            await Gate.WaitAsync(token).ConfigureAwait(false);
            try
            {
                return await Task.Run(() =>
                {
                    if (!active() || token.IsCancellationRequested) return new Result(Status.Cancelled);
                    string path = parent.Relative=="." ? folder.Root : Resolve(folder,parent.Relative,true);
                    using var pins = new DirectoryPins();
                    pins.Hold(path);
                    string child = Path.Combine(path,leaf);
                    string relative = Path.GetRelativePath(folder.Root,child);
                    if (relative.Length>4096 || relative.Split('/','\\').Length>64 ||
                        OperatingSystem.IsWindows() && new DriveInfo(Path.GetPathRoot(path)!).DriveType!=DriveType.Fixed)
                        return new Result(Status.Invalid);
                    if (!active() || token.IsCancellationRequested) return new Result(Status.Cancelled);
                    if (ProjectGrant.RootStamp(folder.Root)!=folder.Version ||
                        Destination(folder,parent.Relative)!=parent) return new Result(Status.Changed);
                    var guard = new WorkspaceGuard(folder.Root);
                    if (Occupied(child)) return new Result(Status.Conflict);
                    if (!WorkspaceFolder.Paths.Equals(guard.Resolve(relative,true),child)) return new Result(Status.Invalid);
                    guard.EnsureChainCheckForCommit(child);
                    if (!active() || token.IsCancellationRequested) return new Result(Status.Cancelled);
                    if (ProjectGrant.RootStamp(folder.Root)!=folder.Version ||
                        Destination(folder,parent.Relative)!=parent) return new Result(Status.Changed);
                    if (OperatingSystem.IsWindows()) created=CreateDirectoryW(child,0);
                    else if (OperatingSystem.IsMacOS()) created=MakeLocalDirectory(child,448)==0; // 0700
                    else return new Result(Status.Unsupported);
                    if (!created)
                    {
                        int code = Marshal.GetLastPInvokeError();
                        return new Result((OperatingSystem.IsWindows() ? code is 80 or 183 : code == 17)
                            ? Status.Conflict : Status.Failed);
                    }
                    if (Destination(folder,parent.Relative)!=parent ||
                        !WorkspaceFolder.Paths.Equals(Resolve(folder,relative,true),child)) return new Result(Status.Uncertain);
                    return new Result(Status.Created,relative);
                },token).ConfigureAwait(false);
            }
            finally { Gate.Release(); }
        }
        catch (OperationCanceledException) { return new(created ? Status.Uncertain : Status.Cancelled); }
        catch (Exception e) when (e is not OutOfMemoryException) { return new(created ? Status.Uncertain : Status.Failed); }
    }
}
