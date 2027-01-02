// SPDX-License-Identifier: MPL-2.0
using System.Security.Cryptography;
using Avalonia.Automation;

namespace Floe.Windows;

internal sealed partial class Store
{
    internal List<ProjectGrant> GrantedProjects()
    {
        using var cmd = Cmd("SELECT * FROM device_grants ORDER BY peer,root");
        using var rows = cmd.ExecuteReader();
        List<ProjectGrant> grants = [];
        while (rows.Read()) grants.Add(new(rows.GetString(0),rows.GetString(1),rows.GetString(2),
            rows.GetString(3),rows.GetInt64(4),rows.GetBoolean(5)));
        return grants;
    }
}

internal sealed partial class Workbench
{
    private const string AccessVerifier = "full-access-lock";
    private static byte[] DerivePassword(string password,byte[] salt) =>
        Rfc2898DeriveBytes.Pbkdf2(password,salt,600000,HashAlgorithmName.SHA256,32);

    private async Task<bool> VerifyPassword(Window owner,bool change)
    {
        bool locked = db.HasKey(AccessVerifier);
        if (!locked && !change) return true;
        var current = new TextBox { IsVisible=locked, PasswordChar='●', IsUndoEnabled=false,
            Watermark=T("当前密码","Current password") };
        var next = new TextBox { IsVisible=change, PasswordChar='●', IsUndoEnabled=false,
            Watermark=T("新密码，至少 8 位","New password, at least 8 characters") };
        var again = new TextBox { IsVisible=change, PasswordChar='●', IsUndoEnabled=false,
            Watermark=T("再次输入新密码","Repeat new password") };
        var error = Text("",13);
        var panel = new StackPanel { Spacing=12, Children={ current,next,again,error } };
        var w = Dialog(T("完全访问密码","Full access password"),panel,445,330);
        var cancel = Do(T("取消","Cancel"),()=>w.Close(false));
        BindConfirmationCancel(w,cancel,false);
        bool busy=false;
        async Task Finish(bool remove)
        {
            if (busy) return;
            busy=true;
            try
            {
                var prior=current.Text ?? "";
                var password=next.Text ?? "";
                if (locked)
                {
                    var bytes=Convert.FromBase64String(db.Key(AccessVerifier));
                    if (bytes.Length!=48 || !CryptographicOperations.FixedTimeEquals(
                        await Task.Run(()=>DerivePassword(prior,bytes[..16])),bytes[16..]))
                    {
                        error.Text=T("密码不正确。","Incorrect password.");
                        current.Clear();
                        return;
                    }
                }
                if (change && !remove)
                {
                    if (password.Length<8 || string.IsNullOrWhiteSpace(password) || password!=again.Text)
                    {
                        error.Text=T("请输入至少 8 位的相同密码。","Enter matching passwords of at least 8 characters.");
                        return;
                    }
                    byte[] salt=RandomNumberGenerator.GetBytes(16);
                    byte[] hash=await Task.Run(()=>DerivePassword(password,salt));
                    if (!w.IsVisible || !owner.IsVisible) return;
                    db.SaveKey(AccessVerifier,Convert.ToBase64String([..salt,..hash]));
                }
                if (!w.IsVisible || !owner.IsVisible) return;
                if (remove) db.SaveKey(AccessVerifier,null);
                w.Close(true);
            }
            catch { error.Text=T("无法验证或保存密码。","Could not verify or save the password."); }
            finally { busy=false; }
        }
        var buttons=new WrapPanel { Children={cancel,ButtonOf(T("确认","Confirm"),()=>Finish(false),true)} };
        if (change && locked) buttons.Children.Add(ButtonOf(T("移除密码","Remove password"),()=>Finish(true)));
        panel.Children.Add(buttons);
        w.Opened+=(_,_)=>(locked ? current : next).Focus();
        w.Closed+=(_,_)=> { current.Clear(); next.Clear(); again.Clear(); };
        return await w.ShowDialog<bool>(owner);
    }

    private async Task<bool> ConfirmFullAccess(Window owner,bool asDefault)
    {
        var message = asDefault ? T("将完全访问设为新任务的默认模式？","Make Full access the default for new tasks?") :
            T("为此任务开启完全访问？","Enable Full access for this task?");
        try
        {
            return await ConfirmIn(owner,message+"\n"+T("本机命令将以 Floe 当前的 Windows 权限直接运行，可更改项目外的文件和系统设置。仍拦截已识别的破坏性命令。",
                "Local commands run with Floe’s Windows permissions and can change files outside the project and system settings. Known destructive commands stay blocked."),true)
                && owner.IsVisible && await VerifyPassword(owner,false);
        }
        catch { return false; }
    }

    private Control ApprovalPreferences(Window owner,out Action reload)
    {
        var note=Text("",13);
        var tabs=GridOf("*,*,*");
        var reviewer=new ComboBox { MaxDropDownHeight=245,MaxWidth=290 };
        var thinking=Switch(prefs.ApprovalThinking);
        var grants=new StackPanel { Spacing=8 };
        var gate=Text(T("正在检查安全规则…","Checking safety rules…"),13);
        var access=Text(WindowsAccess.IsAdministrator() switch
        {
            true => T("Floe 正以管理员权限运行。","Floe is running as administrator."),
            false => T("Floe 正以普通权限运行。","Floe is running with standard permissions."),
            null => T("无法确认当前 Windows 权限。","Unable to check Windows permissions.")
        },13);
        access.Focusable=true;
        AutomationProperties.SetAutomationId(access,"settings.windowsAccess");
        bool binding=false;
        void Bind()
        {
            binding=true;
            var entries=new List<ReviewerChoice>{new(null,T("未配置，中风险询问我","None · Ask on medium risk"))};
            entries.AddRange(prefs.Models.Where(m=>m.Enabled).Select(m=>new ReviewerChoice(m,m.Name+" · "+m.Model)));
            reviewer.ItemsSource=entries;
            reviewer.SelectedIndex=Math.Max(0,entries.FindIndex(m=>m.Profile?.Id==prefs.ApprovalModel));
            thinking.IsChecked=prefs.ApprovalThinking;
            foreach (var button in tabs.Children.OfType<Button>())
            {
                bool active=Equals(button.Tag,prefs.DefaultFilePolicy);
                button.Background=active ? Blue : Brushes.Transparent;
                button.Foreground=active ? Brushes.White : Ink;
            }
            binding=false;
        }
        reload=Bind;
        void Apply(Action<Preferences> change)
        {
            if (binding || !owner.IsVisible || !tabs.IsEffectivelyVisible) return;
            try
            {
                var candidate=prefs.CopyForSettings();
                change(candidate);
                db.Save(candidate);
                change(prefs);
                note.Text="";
            }
            catch { note.Text=T("未能保存审批设置。","Could not save approval settings."); }
            Bind();
        }
        void Add(int column,FilePolicy policy,string title)
        {
            var button=Place(tabs,ButtonOf(title,async () =>
            {
                if (policy==prefs.DefaultFilePolicy || !tabs.IsEffectivelyVisible) return;
                if (policy==FilePolicy.FullAccess && !await ConfirmFullAccess(owner,true)) return;
                Apply(p=>p.DefaultFilePolicy=policy);
            }),column);
            button.Tag=policy;
            button.HorizontalAlignment=HorizontalAlignment.Stretch;
            button.HorizontalContentAlignment=HorizontalAlignment.Center;
            AutomationProperties.SetAutomationId(button,"settings.mode."+policy);
        }
        Add(0,FilePolicy.Ask,T("询问","Ask"));
        Add(1,FilePolicy.Model,T("自动审批","Auto approval"));
        Add(2,FilePolicy.FullAccess,T("完全访问","Full access"));
        AutomationProperties.SetAutomationId(tabs,"settings.approvalMode");
        AutomationProperties.SetAutomationId(reviewer,"settings.approvalModel");
        AutomationProperties.SetAutomationId(thinking,"settings.approvalThinking");
        Bind();
        reviewer.SelectionChanged+=(_,_)=>
        {
            if (!binding && reviewer.SelectedItem is ReviewerChoice item) Apply(p=>p.ApprovalModel=item.Profile?.Id);
        };
        thinking.IsCheckedChanged+=(_,_)=> Apply(p=>p.ApprovalThinking=thinking.IsChecked==true);
        var password=ButtonOf(T("管理完全访问密码","Manage full access password"),async () => { await VerifyPassword(owner,true); });
        void Grants()
        {
            grants.Children.Clear();
            foreach (var grant in db.GrantedProjects())
            {
                var row=GridOf("*,Auto");
                Place(row,Plain(grant.Root+"\n"+grant.Peer+" · "+(grant.Files ? T("文件访问","File access") : T("仅任务","Tasks only"))));
                Place(row,ButtonOf(T("撤销","Revoke"),async () =>
                {
                    if (!await ConfirmIn(owner,T("撤销此设备的项目授权？","Revoke this device’s project grant?")+"\n"+grant.Root,true)) return;
                    if (!owner.IsVisible || !db.Grants(grant.Peer).Contains(grant)) return;
                    try
                    {
                        app.Link?.InvalidateAccess();
                        db.Withdraw(grant.Peer,grant.Project);
                        Grants();
                        if (app.Link!=null) await app.ApplyNetwork();
                    }
                    catch { note.Text=T("请检查设备授权状态。","Check device permissions."); }
                }),1);
                grants.Children.Add(row);
            }
            if (grants.Children.Count==0) grants.Children.Add(Text(T("暂无已保存的项目授权","No saved project grants"),13));
        }
        var page=new StackPanel { Spacing=10, Children={
            Caption(T("默认审批模式","Default approval mode")), Group(tabs),
            Text(T("更改立即生效，只影响新任务。可在任务中单独调整。","Changes apply immediately to new tasks. Override per task."),13),
            Group(Field(T("审批模型","Approval model"),reviewer),Field(T("审批时思考","Reasoning during review"),thinking)),
            Text(T("自动审批会跳过低风险操作。审批模型可能收到任务指令、相对路径、命令或拟写入内容，可能产生费用。涉及敏感信息、判断不明或模型不可用时询问你。",
                "Auto approval skips low-risk actions. The reviewer may receive instructions, relative paths, commands or proposed changes. Charges may apply. Sensitive, uncertain or unavailable reviews come back to you."),13),
            note,
            Group(Text(T("完全访问","Full access"),15,true),Text(T("本机项目文件和命令无需逐次确认。命令可影响项目外的文件和系统设置。远程和网页写入仍需确认。",
                "Local project changes and commands run without individual approval. Commands can affect files outside the project and system settings. Remote and web writes still need approval."),13),password),
            Caption(T("Windows 权限","Windows permissions")),
            Group(access,Text(T("切换审批模式不会改变 Windows 权限。","Changing approval modes does not change Windows permissions."),13)),
            Caption(T("危险操作拦截","Destructive action protection")),Group(gate),
            Caption(T("已保存的授权","Saved grants")),Group(grants)
        }};
        page.AttachedToVisualTree+=async (_,_) =>
        {
            Grants();
            bool ready=false;
            try
            {
                using var timeout=new CancellationTokenSource(TimeSpan.FromSeconds(5));
                ready=await ApprovalReviewer.Query("",db.DirectoryPath,timeout.Token)=="clear";
            }
            catch { }
            gate.Text=ready ? T("命令安全检查已启用。","Command protection is active.") :
                T("安全规则不可用，已禁止执行命令。","Protection unavailable. Commands are blocked.");
        };
        return page;
    }
}
