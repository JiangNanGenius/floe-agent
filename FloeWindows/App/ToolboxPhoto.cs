// SPDX-License-Identifier: MPL-2.0
using Avalonia.Input;
using Avalonia.Media.Imaging;
using Avalonia.Platform.Storage;
using System.Globalization;
using System.Text;
using SkiaSharp;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private sealed partial class ToolboxPane
    {
        private Action? photoPageChanged;
        // During the one irreversible in-memory image swap, finish the
        // acknowledged binding before navigating. Picker and decode can cancel.
        private bool bindingImage;
        private int? afterImage;

        private void Photos(StackPanel body)
        {
            var session=new PhotoSession();
            PhotoDrawing? picture=null;
            PhotoSession.Frame? frame=null;
            WriteableBitmap? preview=null;
            int page=0;
            bool busy=false, updating=false, ready=false;
            bool Visible() => !closed && !timerLeaving && content.Content==body;
            var top=GridOf("Auto,*,Auto,Auto");
            body.Children.Add(top);
            var guidance=w.Text("",13);
            guidance.Foreground=w.Muted;
            body.Children.Add(guidance);
            var note=Note(body);
            var panel=new StackPanel { Spacing=9 };
            body.Children.Add(panel);

            var image=Named(new Image { Stretch=Stretch.Fill, Height=266, HorizontalAlignment=HorizontalAlignment.Stretch },
                "photo.image",L("测量图片","Measurement image"));
            // Keep the viewport stable while the first image is being bound.
            var surface=Named(new Border { Height=266, ClipToBounds=true, Background=Brushes.Transparent, Child=image,
                Focusable=true },"photo.canvas",L("图片测量区","Measurement surface"));
            panel.Children.Add(surface);
            var mode=Named(new ComboBox { ItemsSource=new[]{L("长度","Length"),L("面积","Area"),L("角度","Angle")},
                SelectedIndex=0,MinWidth=102 },"photo.mode",L("方式","Mode"));
            string[] modes=["length","area","angle"];
            string[] units=["millimeter","centimeter","meter","inch"];
            var unit=Named(new ComboBox { ItemsSource=new[]{"mm","cm","m","in"},
                SelectedIndex=RegionInfo.CurrentRegion.IsMetric ? 1 : 3,MinWidth=74 },"photo.unit",L("单位","Unit"));
            var scale=Editor("photo.length",L("参照长度","Reference length"));
            scale.MaxLength=32;
            var fields=GridOf("Auto,*,Auto,Auto");
            Place(fields,mode);
            Place(fields,scale,1).Margin=new(6,0);
            Place(fields,unit,2);
            panel.Children.Add(fields);
            var details=w.Text("",13);
            var result=Named(w.Text("",16,true),"photo.result",L("测量结果","Measurements"));
            panel.Children.Add(details);
            panel.Children.Add(result);
            var segments=w.Text("",13);
            segments.Foreground=w.Muted;
            panel.Children.Add(segments);

            var tools=new WrapPanel();
            panel.Children.Add(tools);

            IPointer? pointer=null;
            TaskCompletionSource? motion=null;
            Point? move=null;
            Point? end=null;
            bool dragging=false, cancel=false, resize=false;
            Size viewport=default;
            Size View() => new(Math.Max(1,surface.Bounds.Width),Math.Max(1,surface.Bounds.Height));
            var idle=L("选择本机 PNG 或 JPEG 图片。","Choose a local PNG or JPEG.");
            var failed=L("测量中断，请重新选择图片。","Measurement interrupted. Choose an image again.");

            Button open=null!,png=null!,csv=null!,apply=null!,undo=null!,clear=null!,reset=null!;
            open=Action("photo.open",L("选择图片…","Choose image…"),()=>_=Choose(),true);
            Place(top,open);
            png=Place(top,Action("photo.png",L("导出图片…","Save PNG…"),()=>_=Export(false)),2);
            csv=Place(top,Action("photo.csv",L("导出表格…","Save CSV…"),()=>_=Export(true)),3);
            apply=Action("photo.apply",L("应用","Apply"),Apply,true);
            OnEnter(scale,Apply);
            Place(fields,apply,3);
            undo=Action("photo.undo",L("撤销","Undo"),()=>Send("undo"));
            clear=Action("photo.clear",L("清除测量","Clear points"),()=>Send("clear"));
            reset=Action("photo.recalibrate",L("重新标定","Recalibrate"),()=>Send("recalibrate"));
            var minus=Action("photo.zoomOut","−",()=>Zoom(0.8));
            var plus=Action("photo.zoomIn","+",()=>Zoom(1.25));
            var fit=Action("photo.fit",L("适应","Fit"),()=>Send("fit"));
            foreach (var tool in new[]{minus,plus,fit,undo,clear,reset}) tools.Children.Add(tool);

            void Controls()
            {
                updating=true;
                bool active=ready && frame!=null && !busy && !dragging;
                open.IsEnabled=!busy && !dragging;
                panel.IsVisible=picture!=null;
                png.IsEnabled=active && frame!.CanExportPNG;
                csv.IsEnabled=active && frame!.CanExportCSV;
                mode.IsEnabled=unit.IsEnabled=fields.IsEnabled=tools.IsEnabled=active;
                apply.IsEnabled=active && frame!.ReferencePoints.Length==2 && !string.IsNullOrWhiteSpace(scale.Text);
                undo.IsEnabled=reset.IsEnabled=active && frame!.ReferencePoints.Length>0;
                clear.IsEnabled=active && frame!.Vertices.Length>0;
                if (frame is { } f)
                {
                    mode.SelectedIndex=Array.IndexOf(modes,f.Mode);
                    unit.SelectedIndex=Array.IndexOf(units,f.Unit);
                    details.Text=f.HasCalibration
                        ? L($"参照长度 {f.Labels.LengthMeters}   每像素 {f.Labels.MetersPerPixel}",
                            $"Reference length {f.Labels.LengthMeters}   Per pixel {f.Labels.MetersPerPixel}") : "";
                    details.IsVisible=details.Text.Length>0;
                    result.Text=f.Mode switch {
                        "area"=>f.Labels.Area,
                        "angle"=>string.Join("   ",f.Labels.Angles??[]),
                        _=>f.Labels.Total
                    };
                    result.IsVisible=!string.IsNullOrEmpty(result.Text);
                    segments.IsVisible=f.Mode=="length" && f.Labels.SegmentLengths is { Length:>1 };
                    segments.Text=segments.IsVisible
                        ? string.Join("   ",f.Labels.SegmentLengths!.Select((v,i)=>$"{i+1}. {v}")) : "";
                    guidance.Text=!f.HasCalibration ? f.ReferencePoints.Length<2
                        ? L("在同一平面上选两个参照点。","Mark two reference points on the same plane.")
                        : L("输入已知长度并应用，或拖动参照点。","Enter the known length and apply, or adjust the points.")
                        : f.Mode switch {
                            "area"=>L("依次标出区域边界，避免相交。","Mark a boundary in order without crossing edges."),
                            "angle"=>L("每三个点测一个角，中间点为顶点。","Mark three points per angle, with the vertex second."),
                            _=>L("轻点添加测量点，拖动点调整，拖动空白平移。","Click to measure. Drag a point to adjust it or drag empty space to pan.")
                        };
                }
                else guidance.Text=idle;
                updating=false;
            }
            void Paint()
            {
                if (!Visible() || picture==null || frame==null || surface.Bounds.Width<1) return;
                var next=picture.Preview(frame,View(),Window.RenderScaling);
                image.Source=next;
                preview?.Dispose();
                preview=next;
            }
            void Release()
            {
                var old=pointer;
                pointer=null;
                old?.Capture(null);
                move=end=null;
            }
            void Abort()
            {
                // A released gesture belongs to this image even if the page is
                // hidden while its down or last move is still in flight.
                if (!dragging || end!=null) return;
                cancel=true;
                Release();
                motion?.TrySetResult();
            }
            void ClearImage()
            {
                Release();
                frame=null;
                image.Source=null;
                preview?.Dispose();
                preview=null;
                picture?.Dispose();
                picture=null;
                ready=false;
            }
            void Error(Exception ex)
            {
                if (closed) return;
                if (ex is PhotoSession.Rejected e)
                {
                    note.Text=e.Reason=="tooManyPoints" ? L("已达到点数上限，请先撤销。","Point limit reached. Undo a point first.")
                        : L("请检查参照点、单位和长度。","Check the reference points, unit and length.");
                }
                else
                {
                    ClearImage();
                    note.Text=failed;
                }
            }

            // All updates, including pointer releases, use a single in-flight
            // request. Coalesce only intermediate pointer positions.
            async Task Update(string op,object? args)
            {
                if (picture==null || !Visible() || busy) return;
                var original=picture;
                busy=true;
                note.Text="";
                if (op=="down") dragging=true;
                Controls();
                try
                {
                    do
                    {
                        var next=await session.Send(op,original.Id,args);
                        if (closed || picture!=original) return;
                        frame=next;
                        if (op=="recalibrate") scale.Text="";
                        if (!dragging || op is "cancel" or "up") break;
                        if (Visible() && !cancel) Paint();
                        if (!closed && !cancel && move==null && end==null)
                        {
                            motion=new(TaskCreationOptions.RunContinuationsAsynchronously);
                            await motion.Task;
                            motion=null;
                        }
                        if (closed) return;
                        if (cancel || (!Visible() && end==null)) { op="cancel"; args=null; }
                        else if (move is Point m) { move=null; op="move"; args=new { x=m.X,y=m.Y }; }
                        else if (end is Point last) { end=null; op="up"; args=new { x=last.X,y=last.Y }; }
                    } while (true);
                    Paint();
                }
                catch (Exception ex) when (ex is not OutOfMemoryException) { Error(ex); }
                finally
                {
                    if (dragging) Release();
                    dragging=cancel=busy=false;
                    if (!closed) { Controls(); Resize(); }
                }
            }
            void Resize()
            {
                if (!ready || !Visible() || surface.Bounds.Width<1) return;
                var view=View();
                if (viewport==view && !resize && preview!=null) return;
                if (busy) { resize=true; Abort(); return; }
                resize=false;
                viewport=view;
                _=Update("viewport",new { viewWidth=view.Width,viewHeight=view.Height });
            }
            void Send(string op,object? args=null)
            {
                if (Visible() && ready && !busy) _=Update(op,args);
            }
            void Apply()
            {
                if (apply.IsEnabled) Send("apply",new { value=scale.Text });
            }
            void Zoom(double factor,Point? at=null)
            {
                Point pt=at ?? new Point(viewport.Width/2,viewport.Height/2);
                Send("zoom",new { x=pt.X,y=pt.Y,factor });
            }
            Watch(scale,()=> { if (!updating) Controls(); });
            mode.SelectionChanged+=(_,_)=> {
                if (!updating && mode.SelectedIndex>=0) Send("mode",new { mode=modes[mode.SelectedIndex] });
            };
            unit.SelectionChanged+=(_,_)=> {
                if (!updating && unit.SelectedIndex>=0) Send("unit",new { unit=units[unit.SelectedIndex] });
            };
            surface.SizeChanged+=(_,_)=>Resize();
            surface.PointerPressed+=(_,e)=>
            {
                if (!ready || busy || !Visible() || !e.GetCurrentPoint(surface).Properties.IsLeftButtonPressed) return;
                pointer=e.Pointer;
                pointer.Capture(surface);
                surface.Focus();
                var at=e.GetPosition(surface);
                Send("down",new { x=at.X,y=at.Y });
                e.Handled=true;
            };
            surface.PointerMoved+=(_,e)=>
            {
                if (e.Pointer==pointer)
                {
                    move=e.GetPosition(surface);
                    motion?.TrySetResult();
                    e.Handled=true;
                }
            };
            surface.PointerReleased+=(_,e)=>
            {
                if (e.Pointer!=pointer) return;
                end=e.GetPosition(surface);
                motion?.TrySetResult();
                pointer=null;
                e.Pointer.Capture(null);
                e.Handled=true;
            };
            surface.PointerCaptureLost+=(_,_)=> { if (pointer!=null) Abort(); };
            surface.PointerWheelChanged+=(_,e)=>
            {
                if (!ready || !Visible()) return;
                if (e.Delta.Y!=0) Zoom(e.Delta.Y>0 ? 1.15 : 1/1.15,e.GetPosition(surface));
                e.Handled=true;
            };
            surface.KeyDown+=(_,e)=>
            {
                if (e.Key==Key.Escape && dragging) { Abort(); e.Handled=true; }
            };

            async Task Choose()
            {
                if (busy || !Visible()) return;
                int origin=page;
                bool Current() => Visible() && origin==page;
                busy=true;
                Controls();
                note.Text="";
                PhotoDrawing? next=null;
                try
                {
                    var items=await Window.StorageProvider.OpenFilePickerAsync(new()
                    {
                        Title=L("选择图片","Choose image"),AllowMultiple=false,
                        FileTypeFilter=[new FilePickerFileType("PNG / JPEG") { Patterns=["*.png","*.jpg","*.jpeg"] }]
                    });
                    if (!Current() || items.Count==0) return;
                    string path=items.Single().TryGetLocalPath() ?? throw new IOException();
                    using var token=pending=new CancellationTokenSource();
                    try
                    {
                        next=await Task.Run(()=>PhotoDrawing.Decode(CreativeStorage.Read(path,token.Token)),token.Token);
                    }
                    finally { if (pending==token) pending=null; }
                    if (!Current()) return;
                    var view=new Size(Math.Max(1,body.Bounds.Width),surface.Height);
                    PhotoSession.Frame initial;
                    try
                    {
                        bindingImage=true;
                        initial=await session.Send("image",next.Id,new
                        {
                            width=next.Width,height=next.Height,viewWidth=view.Width,viewHeight=view.Height,
                            mode=modes[mode.SelectedIndex],unit=units[unit.SelectedIndex]
                        });
                    }
                    catch (Exception ex) when (ex is not OutOfMemoryException) { Error(ex); return; }
                    if (closed) return;
                    if (origin!=page) return;
                    ClearImage();
                    picture=next;
                    next=null;
                    scale.Text="";
                    viewport=view;
                    frame=initial;
                    ready=true;
                    if (Current()) Paint();
                }
                catch (Exception ex) when (ex is not OutOfMemoryException)
                {
                    if (Current()) note.Text=L("无法读取图片，请选择较小的单张 PNG 或 JPEG。",
                        "Could not read the image. Choose a smaller single-frame PNG or JPEG.");
                }
                finally
                {
                    next?.Dispose();
                    bindingImage=busy=false;
                    var destination=afterImage;
                    afterImage=null;
                    if (!closed)
                    {
                        if (destination is int index) Navigate(index);
                        Controls();
                        Resize();
                    }
                }
            }
            async Task Export(bool table)
            {
                if (busy || !Visible() || picture is not { } source || frame is not { } snapshot ||
                    !(table ? snapshot.CanExportCSV : snapshot.CanExportPNG)) return;
                int origin=page;
                bool Current() => Visible() && page==origin && source==picture && ReferenceEquals(snapshot,frame);
                busy=true;
                Controls();
                note.Text="";
                try
                {
                    byte[] bytes;
                    if (table)
                    {
                        PhotoSession.Frame report;
                        try { report=await session.Send("csv",source.Id); }
                        catch (Exception ex) when (ex is not OutOfMemoryException) { Error(ex); return; }
                        if (!Current() || snapshot.Mode!=report.Mode || snapshot.Unit!=report.Unit ||
                            !snapshot.ReferencePoints.SequenceEqual(report.ReferencePoints) ||
                            !snapshot.Vertices.SequenceEqual(report.Vertices) ||
                            snapshot.Labels.LengthMeters!=report.Labels.LengthMeters) return;
                        bytes=Encoding.UTF8.GetBytes(report.Csv!);
                    }
                    else
                    {
                        using var drawn=source.Annotated(snapshot);
                        bytes=await Task.Run(()=>
                        {
                            using var output=SKImage.FromBitmap(drawn);
                            using var encoded=output.Encode(SKEncodedImageFormat.Png,100);
                            return encoded.ToArray();
                        });
                    }
                    if (!Current()) return;
                    if (await ExportToolFile(bytes,"Floe-Measurements",table?"csv":"png",Current) && Current())
                        note.Text=L("已保存。","Saved.");
                }
                catch (Exception ex) when (ex is not OutOfMemoryException)
                {
                    if (Current()) note.Text=L("未保存，请选择新的本机文件名。","Not saved. Choose a new local file name.");
                }
                finally
                {
                    busy=false;
                    if (!closed) { Controls(); Resize(); }
                }
            }
            photoPageChanged=()=>
            {
                page++;
                if (!Visible()) { Abort(); return; }
                Controls();
                resize=true;
                Resize();
            };
            Window.Closed+=async (_,_) =>
            {
                page++;
                Abort();
                ClearImage();
                try { await session.DisposeAsync(); }
                catch (Exception ex) when (ex is IOException or InvalidOperationException or System.ComponentModel.Win32Exception) { }
            };
            Controls();
        }
    }
}
