// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.LogicalTree;
using Avalonia.Automation;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckApprovalModel(int port, Action<string,Window?> capture)
    {
        if (!Program.Smoke || prefs.Models.Count!=0 || port is <1 or >65535) throw new InvalidOperationException();
        string language = Environment.GetEnvironmentVariable("FLOE_TEST_WORK_FOLDER")!;
        prefs.Chinese = language=="zh";
        prefs.Notifications=false;
        var root=Directory.CreateDirectory(Path.Combine(db.DirectoryPath,"测试 项目")).FullName;
        var url=$"http://127.0.0.1:{port}/v1";
        prefs.Models.Add(new("main","Main",url,"main","chat"));
        prefs.Models.Add(new("reviewer","Reviewer",url,"reviewer","chat"));
        prefs.Selected="main";
        db.Save(prefs);
        void Check(bool condition,string name)
        {
            if (!condition) throw new InvalidOperationException(name);
            File.AppendAllText(Path.Combine(db.DirectoryPath,"work.log"),"PASS "+name+"\n");
        }
        async Task Wait(string name,Func<bool> ready)
        {
            for(int i=0;!ready();i++)
            {
                if (i>350) throw new TimeoutException(name);
                await Task.Delay(30);
            }
            await Task.Delay(140);
        }
        Button Named(ILogical owner,string name) => owner.GetLogicalDescendants().OfType<Button>().Single(b=>b.Content as string==name);
        var grant=db.Grant("fixture",root,true);
        LayoutApp();
        var settings=SettingsDialog();
        await Wait("open",()=>OwnedWindows.Count==1);
        var w=OwnedWindows.Single();
        if (SettingsTarget(w,"auto") is ToggleSwitch updates)
        {
            var before=prefs.AutoCheckUpdates;
            updates.IsChecked=!before;
            Check(db.Load().AutoCheckUpdates!=before,"general switch applies immediately");
            updates.IsChecked=before;
        }
        OpenSettingsCategory(w,T("审批与权限","Approvals"));
        await Wait("permissions",()=>SettingsTarget(w,"mode.Model")?.Bounds.Width>0);
        async Task Full(bool confirm)
        {
            var choice=PressDesktopButton((Button)SettingsTarget(w,"mode.FullAccess")!);
            await Wait("confirm full access",()=>w.OwnedWindows.Count==1);
            var dialog=w.OwnedWindows.Single();
            await PressDesktopButton(Named(dialog,confirm ? T("确认","Confirm") : T("取消","Cancel")));
            await choice;
            await Wait("confirm closed",()=>w.OwnedWindows.Count==0);
        }
        await Full(false);
        Check(db.Load().DefaultFilePolicy==FilePolicy.Ask,"full access cancellation");
        await Full(true);
        Check(db.Load().DefaultFilePolicy==FilePolicy.FullAccess,"confirmed full access");
        await PressDesktopButton((Button)SettingsTarget(w,"mode.Model")!);
        ((ToggleSwitch)SettingsTarget(w,"approvalThinking")!).IsChecked=true;
        ((ComboBox)SettingsTarget(w,"approvalModel")!).SelectedIndex=2;
        await Task.Delay(200);
        capture(language+"-approval-settings",w);
        var revoke=PressDesktopButton(Named(w,T("撤销","Revoke")));
        await Wait("confirm revoke",()=>w.OwnedWindows.Count==1);
        await PressDesktopButton(Named(w.OwnedWindows.Single(),T("确认","Confirm")));
        await revoke;
        await Wait("revoked",()=>!db.Authorized(grant));
        Check(db.GrantedProjects().Count==0,"revoked project access");
        w.Close();
        await settings;
        Check(db.Load().ApprovalThinking && db.Load().ApprovalModel=="reviewer" && db.ReviewPolicy(null,root)==FilePolicy.Model,"saved approval settings");
        Directory.CreateDirectory(Path.Combine(root,".git"));
        foreach (var scenario in new[]{"allow","deny","uncertain","failure","high","manual","missing","stop","routine"})
        {
            if (scenario=="manual") db.ChoosePolicy(null,root,FilePolicy.Ask);
            if (scenario=="missing") { prefs.ApprovalModel=null; db.Save(prefs); }
            if (scenario=="stop") { prefs.ApprovalModel="reviewer"; db.Save(prefs); }
            if (scenario=="routine") Directory.Delete(Path.Combine(root,".git"));
            Select(null,root);
            input.Text=scenario;
            await Task.Delay(150);
            await PressDesktopButton(send);
            await Wait("start "+scenario,()=>app.Active!=null || selected?.Outcome=="completed");
            if (scenario is not ("allow" or "deny" or "routine"))
            {
                await Wait("manual review "+scenario,()=>app.Pending is { LocalOnly:true,File:not null });
                Check(db.ReviewPolicy(app.Active!.Id,root)==(scenario=="manual" ? FilePolicy.Ask : FilePolicy.Model),
                    "task policy "+scenario);
                if (scenario=="uncertain") capture(language+"-fallback",this);
                await PressDesktopButton(Named(review,scenario=="stop" ? T("停止任务","Stop task") :
                    scenario=="manual" ? T("仅允许一次","Allow once") : T("拒绝","Decline")));
            }
            await Wait("finish "+scenario,()=>app.Active==null && app.Pending==null);
            var target=Path.Combine(root,scenario+(scenario=="high" ? ".ps1" : ".txt"));
            Check(scenario is "allow" or "manual" or "routine" ? File.ReadAllText(target)=="sample" : !File.Exists(target),
                "verified file outcome "+scenario);
        }
        await app.CheckCommandReview(selected!,Check);
    }
}

internal sealed partial class Runtime
{
    internal async Task CheckCommandReview(Conversation owner,Action<bool,string> check)
    {
        if (!Program.Smoke || Active!=null || Pending!=null) throw new InvalidOperationException();
        Active=owner;
        try
        {
            async Task Test(string name, FilePolicy policy,string command,bool expected,bool ask=false)
            {
                Db.ChoosePolicy(owner.Id,owner.Root,policy);
                var request=new Host.ShellTools.ShellRequest { Command=command, Host="cmd", Background=false,
                    WorkingDirectory=owner.Root, DisplayCwd=".", Stdin=null, Environment=new(), MaxOutputBytes=1024 };
                using var token=new CancellationTokenSource(TimeSpan.FromSeconds(10));
                var result=ReviewShell(owner,request,policy,ProjectGrant.RootStamp(owner.Root),name,"",token.Token);
                if (ask)
                {
                    while (!result.IsCompleted && Pending==null) await Task.Delay(20,token.Token);
                    check(Pending is { LocalOnly:true,File:null },"local fallback "+name);
                    Pending!.Answer.TrySetResult("deny");
                }
                check(await result==expected,name);
            }
            await Test("shell-full",FilePolicy.FullAccess,"echo hello",true);
            await Test("shell-block",FilePolicy.FullAccess,"echo Clear-Disk",false);
            await Test("shell-routine",FilePolicy.Model,"ver",true);
            await Test("shell-allow",FilePolicy.Model,"echo hello",true);
            await Test("shell-deny",FilePolicy.Model,"echo hello",false);
            await Test("shell-uncertain",FilePolicy.Model,"echo hello",false,true);
            await Test("shell-manual",FilePolicy.Ask,"ver",false,true);
        }
        finally { Active=null; }
    }
}
#endif
