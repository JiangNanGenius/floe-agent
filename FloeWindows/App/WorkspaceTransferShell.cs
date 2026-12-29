// SPDX-License-Identifier: MPL-2.0
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
#if WINDOWS
using Forms = System.Windows.Forms;
#endif
using Status = Floe.Windows.WorkspaceTransfer.Status;

namespace Floe.Windows;

// No File.Delete fallback. Only accept one exact filesystem item, require
// recycle semantics before the operation and a receipt from the shell after.
public static class WorkspaceTransferShell
{
    internal static Status Recycle(string path,Func<bool> current)
    {
        if (!OperatingSystem.IsWindowsVersionAtLeast(10) || path.Length>=260) return Status.Unsupported;
        var result = Status.Unsupported;
        var thread = new Thread(() =>
        {
            if (OperatingSystem.IsWindowsVersionAtLeast(10)) result = RecycleOnSta(path,current);
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        return result;
    }

    [SupportedOSPlatform("windows10.0")]
    static Status RecycleOnSta(string path,Func<bool> current)
    {
        var sink = new Sink(path,current);
        IFileOperation? operation=null;
        nint item=0;
        try
        {
            var cls = Type.GetTypeFromCLSID(new Guid("3AD05575-8857-4850-9277-11B85BDB8E09"),true)!;
            operation=(IFileOperation)Activator.CreateInstance(cls)!;
            var iid=new Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE");
            if (SHCreateItemFromParsingName(path,0,ref iid,out item)<0 || item==0) return Status.Unsupported;
            // FOFX_RECYCLEONDELETE | FOFX_EARLYFAILURE | FOF_NOERRORUI |
            // FOF_SILENT | FOF_ALLOWUNDO | FOF_WANTNUKEWARNING. No auto-yes.
            if (operation.SetOperationFlags(0x80000|0x100000|0x400|4|0x40|0x4000)<0 ||
                operation.DeleteItem(item,sink)<0) return Status.Unsupported;
            if (!current()) return Status.Changed;
            int hr=operation.PerformOperations();
            if (sink.Refused) return sink.Reason;
            if (operation.GetAnyOperationsAborted(out bool aborted)<0 || hr<0 || aborted)
                return sink.Accepted ? Status.Uncertain : Status.Cancelled;
            return sink.Accepted && sink.Receipt ? Status.Recycled : Status.Uncertain;
        }
        catch { return sink.Accepted ? Status.Uncertain : Status.Unsupported; }
        finally
        {
            if (item!=0) Marshal.Release(item);
            if (operation!=null) Marshal.ReleaseComObject(operation);
        }
    }

    [DllImport("shell32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
    static extern int SHCreateItemFromParsingName(string path,nint context,ref Guid iid,out nint item);
    [DllImport("shell32.dll",ExactSpelling=true)]
    static extern int SHGetNameFromIDList(nint id,uint form,out nint name);
    [DllImport("shell32.dll",ExactSpelling=true)]
    static extern int SHGetIDListFromObject(nint item,out nint id);

    static bool Exact(nint item,string path)
    {
        nint id=0,name=0;
        try
        {
            return item!=0 && SHGetIDListFromObject(item,out id)>=0 && id!=0 &&
                SHGetNameFromIDList(id,0x80058000,out name)>=0 && name!=0 &&
                WorkspaceFolder.Paths.Equals(path,Marshal.PtrToStringUni(name));
        }
        finally { Marshal.FreeCoTaskMem(name); Marshal.FreeCoTaskMem(id); }
    }

    // Split selection from invocation so the workspace can revalidate after the modal choice.
    internal sealed class OpenChoice : IDisposable
    {
        internal static bool Available(Window owner)
        {
#if WINDOWS
            return OperatingSystem.IsWindowsVersionAtLeast(10) && !Program.Smoke && owner.IsVisible &&
                owner.OwnedWindows.Count==0 && Thread.CurrentThread.GetApartmentState()==ApartmentState.STA &&
                owner.TryGetPlatformHandle() is { HandleDescriptor:"HWND" } hwnd && hwnd.Handle!=0;
#else
            return false;
#endif
        }

#if WINDOWS
        [DllImport("shell32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
        static extern int SHAssocEnumHandlers(string extension,uint filter,out IEnumAssocHandlers? handlers);

        [ComImport,Guid("973810AE-9599-4B88-9E4D-6EE98C9552DA"),InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IEnumAssocHandlers
        {
            [PreserveSig] int Next(uint count,out IAssocHandler? handler,out uint fetched);
        }

        [ComImport,Guid("F04061AC-1659-4A3F-A954-775AA57FC083"),InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IAssocHandler
        {
            [PreserveSig] int GetName(out nint name);
            [PreserveSig] int GetUIName(out nint name);
            [PreserveSig] int GetIconLocation(out nint path,out int index);
            [PreserveSig] int IsRecommended();
            [PreserveSig] int UnusedRegistrationSlot([MarshalAs(UnmanagedType.LPWStr)] string description);
            [PreserveSig] int Invoke(nint dataObject);
        }

        [ComImport,Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"),InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IShellItem
        {
            [PreserveSig] int BindToHandler(nint context,ref Guid handler,ref Guid iid,out nint instance);
        }

        readonly string file, program;
        readonly (uint,ulong) identity;
        IAssocHandler? handler;

        OpenChoice(string path,string app,(uint,ulong) id,IAssocHandler selected)
            => (file,program,identity,handler)=(path,app,id,selected);

        static string Name(IAssocHandler app,bool display)
        {
            nint value=0;
            try
            {
                int hr=display ? app.GetUIName(out value) : app.GetName(out value);
                var name=hr==0 ? Marshal.PtrToStringUni(value) : null;
                if (string.IsNullOrWhiteSpace(name) || name.Length>260 || name.Any(c=>char.IsControl(c) ||
                    char.GetUnicodeCategory(c)==System.Globalization.UnicodeCategory.Format)) throw new IOException();
                return name;
            }
            finally { Marshal.FreeCoTaskMem(value); }
        }

        // Offer only registered, identifiable local executables. Never run a path or parse a command.
        static FileStream Hold(string app)
        {
            if (!WorkspaceFolder.LocalName(app,out var path) || app!=path ||
                !app.EndsWith(".exe",StringComparison.OrdinalIgnoreCase) || app.AsSpan(2).Contains(':') ||
                new DriveInfo(Path.GetPathRoot(app)!).DriveType!=DriveType.Fixed) throw new IOException();
            var part=Path.GetPathRoot(app)!;
            foreach (var name in app[part.Length..].Split(Path.DirectorySeparatorChar))
            {
                part=Path.Combine(part,name);
                if ((File.GetAttributes(part)&(FileAttributes.ReparsePoint|FileAttributes.Offline|FileAttributes.Device))!=0)
                    throw new IOException();
            }
            var stream=new FileStream(app,FileMode.Open,FileAccess.Read,FileShare.Read);
            try
            {
                if (!Runtime.WorkspaceHandleMatches(stream,app)) throw new IOException();
                return stream;
            }
            catch { stream.Dispose(); throw; }
        }

        internal static OpenChoice? Pick(Window owner,string path,string caption,string hint,Func<bool> current)
        {
            if (!Available(owner) || owner.TryGetPlatformHandle() is not { HandleDescriptor:"HWND" } hwnd || hwnd.Handle==0)
                throw new NotSupportedException();
            string ext=Path.GetExtension(path).ToLowerInvariant();
            if (ext!=".pdf" && !WorkspaceTransfer.Drawing(path)) throw new NotSupportedException();
            var cancel=Forms.TaskDialogButton.Cancel;
            var page=new Forms.TaskDialogPage { Caption=caption,Heading=Path.GetFileName(path),Text=hint,AllowCancel=true };
            page.Buttons.Add(cancel);
            page.DefaultButton=cancel;
            var offered=new List<(Forms.TaskDialogButton Button,OpenChoice App)>();
            OpenChoice? choice=null;
            IEnumAssocHandlers? handlers=null;
            try
            {
                // ASSOC_FILTER_RECOMMENDED. Never register an association.
                if (SHAssocEnumHandlers(ext,1,out handlers)!=0 || handlers==null) throw new NotSupportedException();
                for (int i=0;i<64 && offered.Count<8;i++)
                {
                    IAssocHandler? app=null;
                    try
                    {
                        int hr=handlers.Next(1,out app,out var count);
                        if (hr==1 && count==0) break;
                        if (hr!=0 || count!=1 || app==null) throw new NotSupportedException();
                        string program=Name(app,false);
                        if (offered.Any(pair=>WorkspaceFolder.Paths.Equals(pair.App.program,program))) continue;
                        using var executable=Hold(program);
                        var id=Runtime.WorkspaceFileId(executable);
                        var button=new Forms.TaskDialogCommandLinkButton(Name(app,true).Replace("&","&&"),
                            program.Replace("&","&&"),true,true);
                        page.Buttons.Add(button);
                        offered.Add((button,new OpenChoice(path,program,id,app)));
                        app=null;
                    }
                    catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException) { }
                    finally { if (app!=null) Marshal.ReleaseComObject(app); }
                }
                if (offered.Count==0) throw new NotSupportedException();
                if (!current() || !Available(owner) || owner.TryGetPlatformHandle()?.Handle!=hwnd.Handle) return null;
                var picked=Forms.TaskDialog.ShowDialog(hwnd.Handle,page,Forms.TaskDialogStartupLocation.CenterOwner);
                if (!current() || !Available(owner) || owner.TryGetPlatformHandle()?.Handle!=hwnd.Handle) return null;
                foreach (var pair in offered)
                    if (ReferenceEquals(pair.Button,picked)) choice=pair.App;
                return choice;
            }
            finally
            {
                if (handlers!=null) Marshal.ReleaseComObject(handlers);
                foreach (var pair in offered) if (pair.App!=choice) pair.App.Dispose();
            }
        }

        bool used;
        internal bool Send(Action verify)
        {
            if (used || handler is not { } app || Program.Smoke ||
                Thread.CurrentThread.GetApartmentState()!=ApartmentState.STA) return false;
            used=true;
            nint item=0,data=0;
            object? shell=null;
            try
            {
                var iid=typeof(IShellItem).GUID;
                if (SHCreateItemFromParsingName(file,0,ref iid,out item)!=0 || !Exact(item,file)) return false;
                shell=Marshal.GetUniqueObjectForIUnknown(item);
                var binding=new Guid("B8C0BD9F-ED24-455C-83E6-D5390C4FE8C4"); // BHID_DataObject
                var dataId=typeof(System.Runtime.InteropServices.ComTypes.IDataObject).GUID;
                if (((IShellItem)shell).BindToHandler(0,ref binding,ref dataId,out data)!=0 || data==0 ||
                    Name(app,false)!=program) return false;
                using var executable=Hold(program);
                if (Runtime.WorkspaceFileId(executable)!=identity) return false;
                verify();
                return app.Invoke(data)==0;
            }
            finally
            {
                if (data!=0) Marshal.Release(data);
                if (shell!=null) Marshal.ReleaseComObject(shell);
                if (item!=0) Marshal.Release(item);
            }
        }

        public void Dispose()
        {
            if (Interlocked.Exchange(ref handler,null) is { } app) Marshal.ReleaseComObject(app);
        }
#else
        private OpenChoice() { }
        internal static OpenChoice? Pick(Window owner,string path,string caption,string hint,Func<bool> current) => throw new NotSupportedException();
        internal bool Send(Action verify) => throw new NotSupportedException();
        public void Dispose() { }
#endif
    }

    [ComImport,Guid("947AAB5F-0A5C-4C13-B4D6-4BF7836FC9F8"),InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IFileOperation
    {
        void Advise(); void Unadvise();
        [PreserveSig] int SetOperationFlags(uint flags);
        void SetProgressMessage(); void SetProgressDialog(); void SetProperties(); void SetOwnerWindow();
        void ApplyPropertiesToItem(); void ApplyPropertiesToItems();
        void RenameItem(); void RenameItems(); void MoveItem(); void MoveItems(); void CopyItem(); void CopyItems();
        [PreserveSig] int DeleteItem(nint item, [MarshalAs(UnmanagedType.Interface)] IFileOperationProgressSink sink);
        void DeleteItems(); void NewItem();
        [PreserveSig] int PerformOperations();
        [PreserveSig] int GetAnyOperationsAborted([MarshalAs(UnmanagedType.Bool)] out bool aborted);
    }

    [ComVisible(true),Guid("04B0F1A7-9490-44BC-96E1-4296A31252E2"),InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IFileOperationProgressSink
    {
        [PreserveSig] int StartOperations();
        [PreserveSig] int FinishOperations(int result);
        [PreserveSig] int PreRenameItem(uint flags,nint item,nint name);
        [PreserveSig] int PostRenameItem(uint flags,nint item,nint name,int result,nint created);
        [PreserveSig] int PreMoveItem(uint flags,nint item,nint folder,nint name);
        [PreserveSig] int PostMoveItem(uint flags,nint item,nint folder,nint name,int result,nint created);
        [PreserveSig] int PreCopyItem(uint flags,nint item,nint folder,nint name);
        [PreserveSig] int PostCopyItem(uint flags,nint item,nint folder,nint name,int result,nint created);
        [PreserveSig] int PreDeleteItem(uint flags,nint item);
        [PreserveSig] int PostDeleteItem(uint flags,nint item,int result,nint created);
        [PreserveSig] int PreNewItem(uint flags,nint folder,nint name);
        [PreserveSig] int PostNewItem(uint flags,nint folder,nint name,nint template,uint attrs,int result,nint created);
        [PreserveSig] int UpdateProgress(uint total,uint done);
        [PreserveSig] int ResetTimer();
        [PreserveSig] int PauseTimer();
        [PreserveSig] int ResumeTimer();
    }

    [ComVisible(true),ClassInterface(ClassInterfaceType.None)]
    public sealed class Sink(string path,Func<bool> current) : IFileOperationProgressSink
    {
        const int Abort=unchecked((int)0x80004004);
        internal bool Accepted, Refused, Receipt;
        internal Status Reason = Status.Unsupported;
        public int PreDeleteItem(uint flags,nint item)
        {
            try
            {
                if (!Accepted && !Refused && (flags & 0x80)!=0 && Exact(item,path))
                {
                    if (current()) { Accepted=true; return 0; }
                    Reason=Status.Changed;
                }
            }
            catch { Reason=Status.Failed; }
            Refused=true;
            return Abort;
        }
        public int PostDeleteItem(uint flags,nint item,int result,nint created)
        {
            Receipt=Accepted && (flags & 0x80)!=0 && result==0 && created!=0;
            return 0;
        }
        public int StartOperations()=>0;
        public int FinishOperations(int result)=>0;
        public int PreRenameItem(uint flags,nint item,nint name)=>Abort;
        public int PostRenameItem(uint flags,nint item,nint name,int result,nint created)=>Abort;
        public int PreMoveItem(uint flags,nint item,nint folder,nint name)=>Abort;
        public int PostMoveItem(uint flags,nint item,nint folder,nint name,int result,nint created)=>Abort;
        public int PreCopyItem(uint flags,nint item,nint folder,nint name)=>Abort;
        public int PostCopyItem(uint flags,nint item,nint folder,nint name,int result,nint created)=>Abort;
        public int PreNewItem(uint flags,nint folder,nint name)=>Abort;
        public int PostNewItem(uint flags,nint folder,nint name,nint template,uint attrs,int result,nint created)=>Abort;
        public int UpdateProgress(uint total,uint done)=>0;
        public int ResetTimer()=>0;
        public int PauseTimer()=>0;
        public int ResumeTimer()=>0;
    }
}
