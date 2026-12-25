// SPDX-License-Identifier: MPL-2.0
using Avalonia.Media.Imaging;
using Avalonia.Platform.Storage;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private sealed partial class ToolboxPane
    {
        private Action? scanPageChanged;
        private Func<Task<bool>>? scanCanClose;
        private Action? scanResume;

        private void Scanner(StackPanel body)
        {
            var session=new ScanSession();
            var images=new Dictionary<Guid,PhotoDrawing>();
            var rows=new WrapPanel();
            var canvas=Named(new Image { Height=228,Stretch=Stretch.Uniform },
                "scan.image",L("所选页面","Selected page"));
            var caption=w.Text("",13);
            var help=w.Text(L("添加本机 PNG 或 JPEG 图片，按页序导出 PDF。关闭工具箱后不保留这些页面。",
                "Add local PNG or JPEG images in page order. Pages are cleared when you close the toolbox."),13);
            help.Foreground=w.Muted;
            body.Children.Add(help);
            var note=Note(body);
            Guid? selectedPage=null;
            int page=0;
            bool busy=false;
            Task operation=Task.CompletedTask;
            bool Visible()=> !closed && !timerLeaving && content.Content==body;
            bool Active()=> Visible() && !busy && !session.Interrupted;
            var menu=new WrapPanel();
            var edit=new WrapPanel();
            var interruption=L("页面处理已中断。已添加的图片仍可查看，请勿重复保存。",
                "Page processing stopped. You can still review your images. Check any previous save before trying again.");

            Button add=null!,pdf=null!,png=null!,up=null!,down=null!,remove=null!;
            add=Action("scan.add",L("添加图片…","Add image…"),()=>Begin(Add),true);
            pdf=Action("scan.pdf",L("导出 PDF…","Save PDF…"),()=>Begin(()=>Export("pdf")));
            png=Action("scan.png",L("本页存为 PNG…","Save page as PNG…"),()=>Begin(()=>Export("png")));
            up=Action("scan.up",L("上移","Move up"),()=>Begin(()=>Change(-1)));
            down=Action("scan.down",L("下移","Move down"),()=>Begin(()=>Change(1)));
            remove=Action("scan.remove",L("移除本页","Remove page"),()=>Begin(()=>Change(0)));
            foreach (var b in new[]{add,pdf,png}) menu.Children.Add(b);
            foreach (var b in new[]{up,down,remove}) edit.Children.Add(b);
            body.Children.Add(menu);
            body.Children.Add(rows);
            body.Children.Add(canvas);
            body.Children.Add(caption);
            body.Children.Add(edit);
            void Controls()
            {
                var pages=session.Current?.Pages??[];
                int pos=Array.FindIndex(pages,p=>p.Id==selectedPage);
                bool enabled=Active();
                add.IsEnabled=enabled && pages.Length<24;
                pdf.IsEnabled=png.IsEnabled=remove.IsEnabled=enabled && pos>=0;
                up.IsEnabled=enabled && pos>0;
                down.IsEnabled=enabled && pos>=0 && pos+1<pages.Length;
                rows.IsEnabled=Visible() && !busy;
                canvas.IsVisible=caption.IsVisible=edit.IsVisible=pos>=0;
                if (session.Interrupted) note.Text=interruption;
            }

            void ShowSelection()
            {
                var snapshot=session.Current;
                rows.Children.Clear();
                var previous=canvas.Source as Bitmap;
                canvas.Source=null;
                previous?.Dispose();
                int i=0;
                foreach (var item in snapshot?.Pages??[])
                {
                    int n=++i;
                    bool chosen=item.Id==selectedPage;
                    var b=Action("scan.page."+item.Id.ToString("N"),n.ToString(),()=>
                    {
                        if (!Visible() || busy || session.Current?.Revision!=snapshot?.Revision ||
                            !images.ContainsKey(item.Id)) return;
                        selectedPage=item.Id;
                        ShowSelection();
                    },chosen);
                    b.MinWidth=36;
                    rows.Children.Add(b);
                    if (!chosen) continue;
                    int count=images.Count;
                    caption.Text=L($"第 {n} 页，共 {count} 页", $"Page {n} of {count}")+
                        $"   ·   {item.Width} × {item.Height} px";
                    canvas.Source=images[item.Id].Thumbnail();
                }
                Controls();
            }

            void Begin(Func<Task> action)
            {
                if (!Active()) return;
                busy=true;
                note.Text="";
                Controls();
                operation=RunAction();
                async Task RunAction()
                {
                    try { await action(); }
                    catch (ScanExport.Unverified)
                    {
                        note.Text=L("文件已写入，未能确认内容。请先检查文件。","File written but not verified. Check it before saving again.");
                    }
                    catch (ScanSession.Rejected ex)
                    {
                        note.Text=ex.Reason=="limit"
                            ? L("页面或图片大小已达上限。请移除部分页面。","Page or image size limit reached. Remove some pages.")
                            : L("页面已变化，请重新选择。","Pages changed. Select the page again.");
                    }
                    catch (OperationCanceledException) { }
                    catch (Exception ex) when (ex is not OutOfMemoryException)
                    {
                        note.Text=L("操作未完成，请检查图片或选择新的文件名。","Could not finish. Check the image or choose a new filename.");
                    }
                    finally
                    {
                        busy=false;
                        if (!closed) Controls();
                    }
                }
            }

            async Task Add()
            {
                int origin=page;
                bool Current()=>Visible() && page==origin;
                var picked=await Window.StorageProvider.OpenFilePickerAsync(new()
                {
                    Title=L("添加图片","Add image"),AllowMultiple=false,
                    FileTypeFilter=[new FilePickerFileType("PNG / JPEG") { Patterns=["*.png","*.jpg","*.jpeg"] }]
                });
                if (!Current() || picked.Count==0) return;
                var path=picked.Single().TryGetLocalPath() ?? throw new IOException();
                using var token=pending=new CancellationTokenSource();
                PhotoDrawing? next=null;
                try
                {
                    var pair=await Task.Run(()=>
                    {
                        var bytes=CreativeStorage.Read(path,token.Token);
                        return (image:PhotoDrawing.Decode(bytes,true),length:bytes.Length);
                    },token.Token);
                    next=pair.image;
                    if (!Current()) return;
                    if (session.Current==null) await session.Send("read");
                    if (!Current()) return;
                    var reply=await session.Send("append",new { width=next.Width,height=next.Height,
                        bytesPerRow=next.RowBytes,inputBytes=pair.length });
                    var item=reply.Pages[^1];
                    images.Add(item.Id,next);
                    next=null;
                    selectedPage=item.Id;
                    if (!closed) ShowSelection();
                }
                finally
                {
                    next?.Dispose();
                    if (pending==token) pending=null;
                }
            }

            async Task Change(int delta)
            {
                if (selectedPage is not Guid id || !images.ContainsKey(id)) return;
                if (delta==0)
                {
                    var frame=await session.Send("remove",new { pageID=id });
                    if (images.Remove(id,out var image)) image.Dispose();
                    selectedPage=frame.Pages.LastOrDefault()?.Id;
                }
                else await session.Send("move",new { pageID=id,delta });
                if (!closed) ShowSelection();
            }

            async Task Export(string format)
            {
                if (selectedPage is not Guid id || session.Current is not { } snapshot) return;
                int origin=page;
                bool Current()=>Visible() && origin==page && selectedPage==id &&
                    session.Current?.Revision==snapshot.Revision;
                var reply=await session.Send("prepare",format=="png" ? new { format,pageID=id } : new { format });
                var ticket=reply.Export!;
                bool consumed=false;
                var request=new { requestID=ticket.RequestID };
                async Task Claim()
                {
                    if (!Current()) throw new OperationCanceledException();
                    await session.Send("claim",request);
                    consumed=true;
                }
                using var token=pending=new CancellationTokenSource();
                try
                {
                    if (!Current()) return;
                    if (ticket.Format!=format || format=="png" && ticket.PageIDs.Single()!=id) throw new IOException();
                    var bytes=await Task.Run(()=>ScanExport.Encode(reply,images,token.Token),token.Token);
                    if (!Current()) return;
                    if (await ExportToolFile(bytes,format=="pdf"?"Floe-Document":"Floe-Page",format,Current,Claim))
                        note.Text=L("已保存。","Saved.");
                }
                finally
                {
                    if (pending==token) pending=null;
                    if (!consumed && !session.Interrupted) await session.Send("cancel",request);
                }
            }

            scanPageChanged=()=> { page++; Controls(); };
            scanResume=Controls;
            scanCanClose=async ()=>
            {
                await operation;
                return images.Count==0 || await w.ConfirmIn(Window,
                    L("关闭工具箱将丢弃文档草稿。已导出的文件会保留。仍要关闭吗？",
                      "Close the toolbox and discard the document draft? Exported files will be kept."));
            };
            Window.Closed+=async (_,_) =>
            {
                page++;
                await operation;
                (canvas.Source as Bitmap)?.Dispose();
                foreach (var image in images.Values) image.Dispose();
                images.Clear();
                try { await session.DisposeAsync(); }
                catch (Exception ex) when (ex is IOException or InvalidOperationException or System.ComponentModel.Win32Exception) { }
            };
            Controls();
        }
    }
}
