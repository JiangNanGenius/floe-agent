// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Platform.Storage;
using System.Text;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private sealed partial class ToolboxPane
    {
        private Action? timerPageChanged;
        private bool timerLeaving;

        private void Timers(StackPanel body)
        {
            var session = new TimerSession(w.db.DirectoryPath);
            var tick = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
            TimerSession.Frame? frame = null;
            Task operation = Task.CompletedTask;
            bool busy = false, uncertain = false, allowClose = false, opened = false;
            int page = 0;
            bool Visible() => !closed && !timerLeaving && content.Content == body;
            var intro = w.Text(L("静音计时，关闭工具箱后仍会计时。重新打开可查看记录。",
                "Timers are silent and continue when the toolbox closes. Reopen to view your records."),13);
            intro.Foreground=w.Muted;
            body.Children.Add(intro);
            var note=Note(body);
            var review=w.Text(L("系统时钟发生变化，请检查计时结果。","The system clock changed. Check your timers."),13);
            var panel=new StackPanel { Spacing=12 };
            var value=Named(w.Text("",29,true),"timer.elapsed",L("已用时间","Elapsed time"));
            var laps=new StackPanel { Spacing=4 };
            var lapList=new ScrollViewer { MaxHeight=128, Content=laps };
            var timers=new StackPanel { Spacing=8 };
            var displays=new List<TextBlock>();
            Button retry=null!, toggle=null!, lap=null!;
            retry=Action("timer.read",L("重新读取","Reload"),()=>Send("read"));
            body.Children.Add(retry);
            body.Children.Add(review);

            body.Children.Add(panel);
            var top=GridOf("*,Auto");
            Place(top,w.Text(L("秒表","Stopwatch"),16,true));
            Place(top,Action("timer.csv",L("导出记录","Export"),()=>Send("csv")),1);
            panel.Children.Add(top);
            panel.Children.Add(value);
            toggle=Action("timer.toggle","",()=>Send(Running() ? "pause" : "start"),true);
            lap=Action("timer.lap",L("分段","Lap"),()=>Send("lap"));
            var reset=Action("timer.reset",L("重置","Reset"),()=>Send("reset"));
            panel.Children.Add(Row(toggle,lap,reset));
            panel.Children.Add(lapList);

            panel.Children.Add(w.Text(L("倒计时","Timers"),16,true));
            var fields=GridOf("*,Auto,Auto,Auto");
            var name=Place(fields,Editor("timer.label",L("倒计时名称","Timer name")));
            name.MaxLength=256;
            var minutes=Place(fields,Named(new NumericUpDown { Minimum=1, Maximum=1440, Value=5,
                FormatString="0", Increment=1, Width=108, Margin=new(6,0) },"timer.minutes",L("分钟","Minutes")),1);
            Place(fields,w.Text(L("分钟","min")),2);
            var add=Place(fields,Action("timer.add",L("添加","Add"),()=>
            {
                if (minutes.Value is { } count && count==decimal.Truncate(count) && !string.IsNullOrWhiteSpace(name.Text))
                    Send("add",label:name.Text.Trim(),duration:(int)count*60);
            }),3);
            panel.Children.Add(fields);
            panel.Children.Add(timers);
            void CanAdd() => add.IsEnabled = !string.IsNullOrWhiteSpace(name.Text) && minutes.Value is >=1 and <=1440;
            Watch(name,CanAdd);
            minutes.PropertyChanged+=(_,e)=>{ if (e.Property==NumericUpDown.ValueProperty) CanAdd(); };
            CanAdd();
            bool Running() => frame?.Archive.Stopwatch.Started != null;
            void Controls()
            {
                panel.IsVisible = frame != null;
                panel.IsEnabled = !busy && !timerLeaving;
                retry.IsVisible = frame == null && !busy;
                review.IsVisible = frame?.Archive.ClockReview == true;
                tick.Stop();
                if (Visible() && !busy && (Running() || frame?.Archive.Timers.Any(t=>t.Phase=="running")==true))
                    tick.Start();
            }
            void Display(TimerSession.Frame next)
            {
                bool rebuild = frame?.Archive.Revision != next.Archive.Revision;
                frame=next;
                value.Text=next.ElapsedText;
                if (rebuild)
                {
                    toggle.Content=Running() ? L("暂停","Pause") : L("开始","Start");
                    AutomationProperties.SetName(toggle,(string)toggle.Content);
                    lap.IsEnabled=Running();
                    laps.Children.Clear();
                    foreach (var line in next.LapText) laps.Children.Add(w.Text(line,13));
                    lapList.IsVisible=laps.Children.Count>0;
                    timers.Children.Clear();
                    displays.Clear();
                    foreach (var item in next.Archive.Timers)
                    {
                        var row=GridOf("*,Auto,Auto");
                        var left=Place(row,new StackPanel());
                        left.Children.Add(w.Text(item.Label));
                        var remaining=w.Text("",17,true);
                        left.Children.Add(remaining);
                        displays.Add(remaining);
                        void Act(string op)
                        {
                            if (frame?.Archive.Revision==next.Archive.Revision && row.Parent==timers)
                                Send(op,item.Id);
                        }
                        if (item.Phase=="finished") Place(row,w.Text(L("已结束","Finished"),13),1);
                        else
                        {
                            bool active=item.Phase=="running";
                            Place(row,Action("timer.phase."+item.Id,active ? L("暂停","Pause") : L("继续","Resume"),
                                ()=>Act(active ? "pauseTimer" : "resumeTimer")),1);
                        }
                        Place(row,Action("timer.remove."+item.Id,L("删除","Delete"),()=>Act("remove")),2);
                        timers.Children.Add(row);
                    }
                }
                for(int i=0;i<displays.Count;i++) displays[i].Text=next.RemainingText[i];
            }
            async Task Execute(string op, Guid? id, string? label, int? duration, int origin)
            {
                bool read=op=="read", writing=!read && op!="csv";
                if (!read || frame==null) { busy=true; Controls(); }
                try
                {
                    var next=await session.Request(op,frame?.Archive.Revision,id,label,duration);
                    uncertain=false;
                    if (closed || origin!=page || !Visible()) return;
                    Display(next);
                    if (!read) note.Text="";
                    if (next.Csv!=null)
                    {
                        try
                        {
                            if (await ExportTimers(next.Csv,()=>Visible() && origin==page))
                                note.Text=L("已导出记录","Records exported");
                        }
                        catch { if (Visible() && origin==page) note.Text=L("请选择新的本地 CSV 文件名。","Choose a new local CSV filename."); }
                    }
                }
                catch (Exception ex)
                {
                    string reason=ex is TimerSession.Failure failure ? failure.Reason : "storage";
                    if (writing && reason=="storage") uncertain=true;
                    if (read || reason is not ("limit" or "invalid")) frame=null;
                    note.Text=reason switch
                    {
                        "busy"=>L("另一窗口正在计时，请关闭后重新读取。","Close the other timer window and reload."),
                        "stale"=>L("计时记录已变化，请重新读取。","Timer records changed. Reload to continue."),
                        "limit"=>L("已达到计时或分段上限。","Timer or lap limit reached."),
                        "invalid" when !read=>L("请检查倒计时名称和时长。","Check the timer name and duration."),
                        _ when uncertain=>L("更改未确认保存，请重新读取后核对。","Save not confirmed. Reload to check your records."),
                        _=>L("无法读取计时记录，原文件已保留。","Could not load timers. The original file was preserved.")
                    };
                }
                finally { busy=false; Controls(); }
            }
            void Send(string op,Guid? id=null,string? label=null,int? duration=null)
            {
                if (!Visible() || busy || (op!="read" && frame==null)) return;
                if (!operation.IsCompleted)
                {
                    if (op=="read") return;
                    var prior=operation;
                    var revision=frame?.Archive.Revision;
                    int origin=page;
                    busy=true;
                    Controls();
                    async Task AfterRead()
                    {
                        await prior;
                        if (origin==page && Visible() && frame!=null && revision==frame.Archive.Revision)
                            await Execute(op,id,label,duration,origin);
                    }
                    operation=AfterRead();
                    return;
                }
                operation=Execute(op,id,label,duration,page);
            }
            tick.Tick+=(_,_)=>Send("read");
            timerPageChanged=()=>
            {
                page++;
                tick.Stop();
                if (!Visible()) return;
                opened=true;
                frame=null;
                panel.IsVisible=false;
                note.Text="";
                int origin=page;
                async Task Enter()
                {
                    await operation;
                    if (origin==page && Visible()) Send("read");
                }
                _=Enter();
            };
            Window.Closing+=async (_,e)=>
            {
                if ((!opened && scanCanClose==null) || allowClose || e.Cancel) return;
                e.Cancel=true;
                if (timerLeaving) return;
                timerLeaving=true;
                Controls();
                await Task.Yield();
                await operation;
                if ((uncertain && !await w.ConfirmIn(Window,L("保存尚未确认，仍要关闭工具箱吗？",
                    "Saving is unconfirmed. Close the toolbox anyway?"))) ||
                    scanCanClose!=null && !await scanCanClose())
                {
                    timerLeaving=false;
                    scanResume?.Invoke();
                    Controls();
                    return;
                }
                await session.DisposeAsync();
                allowClose=true;
                Window.Close();
            };
            Window.Closed+=(_,_)=>tick.Stop();
            Controls();
        }

        private Task<bool> ExportTimers(string csv,Func<bool> current) =>
            ExportToolFile(Encoding.UTF8.GetBytes(csv),"Floe-Timers","csv",current);

        private async Task<bool> ExportToolFile(byte[] bytes,string name,string extension,Func<bool> current,Func<Task>? claim=null)
        {
            string? staging=null;
            try
            {
                var picked=await Window.StorageProvider.SaveFilePickerAsync(new()
                {
                    SuggestedFileName=name+"."+extension, DefaultExtension=extension, ShowOverwritePrompt=false,
                    FileTypeChoices=[new FilePickerFileType(extension.ToUpperInvariant()) { Patterns=["*."+extension] }]
                });
                if (picked==null || !current()) return false;
                string? path=picked.TryGetLocalPath();
                if (path==null || !Path.IsPathFullyQualified(path) || path.StartsWith(@"\\") || path.StartsWith("//") ||
                    OperatingSystem.IsWindows() && (new DriveInfo(Path.GetPathRoot(path)!).DriveType==DriveType.Network ||
                        path.AsSpan(2).Contains(':')) ||
                    !("."+extension).Equals(Path.GetExtension(path),StringComparison.OrdinalIgnoreCase)) throw new IOException();
                var dest=new FileInfo(path);
                for (var parent=dest.Directory;parent!=null;parent=parent.Parent)
                    if ((parent.Attributes & FileAttributes.ReparsePoint)!=0 ||
                        parent.FullName.Equals(Path.Combine(w.db.DirectoryPath,"Timekeeping"),StringComparison.OrdinalIgnoreCase))
                        throw new IOException();
                if (claim!=null) return await ScanExport.Publish(dest,bytes,current,claim);
                var temp=Path.Combine(dest.DirectoryName!,".floe-"+Guid.NewGuid().ToString("N")+".tmp");
                await using (var file=new FileStream(temp,FileMode.CreateNew,FileAccess.Write,FileShare.None,65536,true))
                {
                    staging=temp;
                    await file.WriteAsync(bytes);
                    await file.FlushAsync();
                }
                if (!current()) return false;
                File.Move(temp,path,false);
                staging=null;
                return true;
            }
            finally
            {
                if (staging!=null) try { File.Delete(staging); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            }
        }
    }
}
