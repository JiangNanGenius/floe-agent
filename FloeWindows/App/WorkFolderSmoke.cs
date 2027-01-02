// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.VisualTree;
using Floe.Windows.Host;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckWorkFolder(Action<string,Window?> capture)
    {
        if (!Program.Smoke) throw new InvalidOperationException();
        string language = Environment.GetEnvironmentVariable("FLOE_TEST_WORK_FOLDER")!;
        prefs.Chinese = language == "zh";
        var log = Path.Combine(db.DirectoryPath,"work.log");
        void Check(bool ok, string name)
        {
            if (!ok) throw new InvalidOperationException(name);
            File.AppendAllText(log,"PASS "+name+"\n");
        }
        async Task Wait(string name,Func<bool> condition)
        {
            for (int i=0; !condition();i++)
            {
                if (i>250) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(100);
        }

        var projectPath = Directory.CreateDirectory(Path.Combine(db.DirectoryPath,"项目 甲")).FullName;
        var file = Path.Combine(projectPath,"结果.txt");
        File.WriteAllText(file,"测试结果");
        var path = new WorkDirectory(Path.Combine(db.DirectoryPath,"FloeAgent"));
        var target = Path.Combine(db.DirectoryPath,"新位置 (一)","Floe Data");
        Directory.CreateDirectory(Path.GetDirectoryName(target)!);
        using (var source = new Store(path.Default))
        {
            var task = source.New("历史记录",projectPath,"chat");
            source.Append(task.Id,new("user","已保存",["AQID"],new("附件",["图.png"])));
            source.RememberLocalRoot(projectPath);
            source.RememberPreview(new WorkspaceFolder(projectPath),"结果.txt");
        }
        var nested = Path.Combine("Tasks","会话 1","工作.txt");
        foreach (var name in new[] { nested, Path.Combine("Cache","pip","包.zip") })
        {
            var local = Path.Combine(path.Default,name);
            Directory.CreateDirectory(Path.GetDirectoryName(local)!);
            File.WriteAllText(local,"保留");
        }
        path.Request(target,[projectPath]);
        Check(path.Open(false)==path.Default && path.Pending==target,"health launch defers move");
        Directory.CreateDirectory(target);
        File.WriteAllText(Path.Combine(target,"external"),"original");
        Check(path.Open(true)==path.Default && path.MoveFailed && path.Pending==null &&
            File.ReadAllText(Path.Combine(target,"external"))=="original","occupied destination preserved");
        target += " 2";
        path.Request(target,[projectPath]);
        var reopened = new WorkDirectory(Path.Combine(db.DirectoryPath,"FloeAgent"));
        Check(reopened.Open(true)==target && !reopened.CleanupPending && !Directory.Exists(path.Default) &&
            File.ReadAllText(Path.Combine(target,nested))=="保留" &&
            File.ReadAllText(Path.Combine(target,"Cache","pip","包.zip"))=="保留","move verified before cleanup");
        using (var copy = new Store(path.Open(true)))
        {
            var saved = copy.Threads().Single();
            Check(saved.Root==projectPath && copy.History(saved.Id,true).Single().Images?.Single()=="AQID" &&
                copy.RecentFiles(copy.LocalRoots()).Single().Relative=="结果.txt" &&
                File.ReadAllText(file)=="测试结果","database, attachment, project and recent file preserved");
        }
        Directory.Move(target,target+".offline");
        bool unavailable=false;
        try { path.Open(true); } catch (IOException) { unavailable=true; }
        Check(unavailable && !Directory.Exists(path.Default),"missing volume never creates a blank profile");

        Width=740; Height=670;
        var running = new Conversation(Store.Uuid(),"中文目录",projectPath,"agent",Store.Now,Store.Uuid(),"running");
        db.StartRun(running,new("user","生成文件"),null);
        var step=db.BeginStep(running,"workspace.createFile");
        db.EndStep(running,step,"completed");
        new UndoLog(Path.Combine(db.DirectoryPath,"Tasks",running.Id),projectPath)
            .Push("结果.txt","create",null,File.ReadAllBytes(file));
        var done = running with { Outcome="completed" };
        db.Put(done);
        Select(done,projectPath);
        await Wait("file result button",()=>fileResults.IsEffectivelyVisible && input.Bounds.Width>0);
        Check(input.Bounds.Width>320 && send.Bounds.Width>0 && send.IsEffectivelyVisible &&
            input.Bounds.Bottom <= send.Bounds.Top,"narrow composer");
        capture(language+"-results",this);
        await PressDesktopButton(fileResults);
        ListBox? List() => this.GetVisualDescendants().OfType<ListBox>()
            .FirstOrDefault(v => AutomationProperties.GetAutomationId(v)=="workspace.entries");
        await Wait("journal",()=>List()?.ItemCount==1);
        Check(List()!.Items[0] is WorkspaceFolder.Item { Relative: "结果.txt" },"task result opens its own journal");
        HideInspector();
        await ShowSpace(projectPath);
        await Wait("files",()=>List()?.ItemCount==1);
        List()!.SelectedIndex=0;
        await Wait("recent",()=>db.RecentFiles([projectPath]).Count==1);
        var button=this.GetVisualDescendants().OfType<Button>().Single(b=>AutomationProperties.GetAutomationId(b)=="space.recent");
        var menu=(MenuFlyout)button.Flyout!;
        menu.ShowAt(button);
        await Wait("recent menu",()=>menu.IsOpen && menu.Items.Count>=3);
        var entry=(MenuItem)menu.Items[0]!;
        Check(entry.Header?.ToString()?.Contains("结果.txt")==true,"recent menu contains the previewed file");
        var old=List();
        menu.Hide();
        entry.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        await Wait("reopen",()=>List()!=old && List()?.SelectedIndex==0);
        Check(File.ReadAllText(file)=="测试结果","recent file reopens without a write");
        ReturnToTask();
        var settings=SettingsDialog();
        await Wait("settings",()=>OwnedWindows.Count==1);
        var dialog=OwnedWindows.Single();
        OpenSettingsCategory(dialog,T("数据与存储","Data and storage"));
        await Wait("storage",()=>dialog.GetVisualDescendants().Any(c=>AutomationProperties.GetAutomationId(c)=="settings.workFolder"));
        capture(language+"-storage",dialog);
        await PressDesktopButton((Button)SettingsTarget(dialog,"diagnose")!);
        await Wait("diagnostics",()=>SettingsTarget(dialog,"report") is TextBlock report &&
            report.Text?.Contains(T("数据库检查通过","Database check passed"))==true);
        Check(true,"local diagnostics");
        capture(language+"-diagnostics",dialog);
        if (SettingsTarget(dialog,"back") is Button { IsEffectivelyVisible:true } back)
            await PressDesktopButton(back);
        OpenSettingsCategory(dialog,T("设备 Beta","Devices Beta"));
        await Task.Delay(300);

        await Wait("connection",()=>dialog.GetVisualDescendants().OfType<TextBlock>().Any(c=>
            AutomationProperties.GetAutomationId(c)=="settings.device.status" && !string.IsNullOrEmpty(c.Text)));
        capture(language+"-devices",dialog);
        dialog.Close();
        await settings;
        Check(true,"storage and connection settings");
    }
}
#endif
