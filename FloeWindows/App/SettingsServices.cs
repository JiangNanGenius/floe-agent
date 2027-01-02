// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Floe.Windows.Host;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Control SearchConfiguration(Window owner, TextBox endpoint)
    {
        var state = Text("",13);
        CancellationTokenSource? pending = null;
        Button test = null!;
        void Reset()
        {
            var old = pending;
            pending = null;
            old?.Cancel();
            test.Content = T("测试搜索","Test search");
            state.Text = "";
        }
        test = ButtonOf("",async () =>
        {
            if (pending != null) { Reset(); return; }
            var address = endpoint.Text?.Trim() ?? "";
            try
            {
                if (Endpoint(address).Scheme != Uri.UriSchemeHttps) throw new InvalidDataException();
            }
            catch
            {
                state.Text = T("请输入 HTTPS 地址，不含密钥或查询参数。","Enter an HTTPS URL without credentials or query parameters.");
                return;
            }
            using var source = new CancellationTokenSource(TimeSpan.FromSeconds(15));
            pending = source;
            test.Content = T("取消测试","Cancel test");
            state.Text = T("正在搜索…","Searching…");
            string message;
            try
            {
                var web = new WebTools(_=>{},new BackgroundJobRegistry());
                var result = await web.SearchAsync(new JsonArgs(new() {
                    ["endpoint"]=address, ["query"]="Floe", ["maxResults"]=1 }),source.Token);
                source.Token.ThrowIfCancellationRequested();
                message = result.StartsWith("query=Floe hits=1 ",StringComparison.Ordinal)
                    ? T("搜索成功，已收到有效链接。","Search returned a valid link.")
                    : T("未找到有效链接，请核对服务返回格式。","No valid links. Check the response format.");
            }
            catch (OperationCanceledException) { message = T("搜索超时，请重试。","Search timed out. Try again."); }
            catch { message = T("搜索失败，请检查网络、地址和服务格式。","Search failed. Check the network, URL and service format."); }
            if (pending != source) return;
            pending = null;
            Reset();
            state.Text = message;
        });
        Reset();
        AutomationProperties.SetAutomationId(test,"settings.searchTest");
        endpoint.PropertyChanged += (_,e)=> { if (e.Property==TextBox.TextProperty) Reset(); };
        owner.Closed += (_,_)=>Reset();
        endpoint.DetachedFromVisualTree += (_,_)=>Reset();
        return Group(new StackPanel { Spacing=10, Children = {
            Text(T("搜索服务","Search provider"),15,true), endpoint,
            Caption(T("留空关闭搜索。使用公开 HTTPS 接口，支持 q 和 count 参数，返回包含标题和 HTTPS 链接的 JSON 结果。",
                "Leave blank to disable. Use a public HTTPS endpoint accepting q and count and returning JSON with titles and HTTPS links.")),
            new WrapPanel { Children = { test, Do(T("清除地址","Clear URL"),()=>endpoint.Clear()) } },
            Caption(T("测试仅发送搜索词「Floe」，不发送聊天内容。","Testing sends only the query “Floe” without chat content.")), state
        }});
    }

    private Control LocalDiagnostics(Window owner)
    {
        var report = Plain("");
        var path = Path.Combine(db.DirectoryPath,"desktop.sqlite");
        Button run = null!;
        run = ButtonOf(T("运行检查","Run checks"),async () =>
        {
            if (!run.IsEnabled) return;
            run.IsEnabled = false;
            report.Text = T("正在检查…","Checking…");
            try
            {
                var (ok,chats,failed) = await Task.Run(() =>
                {
                    using var copy = new SqliteConnection(new SqliteConnectionStringBuilder {
                        DataSource=path, Mode=SqliteOpenMode.ReadOnly, Pooling=false, DefaultTimeout=3
                    }.ToString());
                    copy.Open();
                    using var cmd = copy.CreateCommand();
                    cmd.CommandText="PRAGMA quick_check(1)";
                    bool valid = cmd.ExecuteScalar() as string == "ok";
                    cmd.CommandText="SELECT COUNT(*),COUNT(CASE WHEN outcome IN ('failed','interrupted') THEN 1 END) FROM threads";
                    using var rows = cmd.ExecuteReader();
                    rows.Read();
                    return (valid,rows.GetInt64(0),rows.GetInt64(1));
                });
                if (!owner.IsVisible) return;
                var disk = new DriveInfo(Path.GetPathRoot(path)!);
                var free = disk.AvailableFreeSpace / 1073741824d;
                var core = File.Exists(EffortBinding.Host);
                report.Text = (ok ? T("数据库检查通过","Database check passed") : T("数据库异常，请先备份。","Database issue. Back up first.")) +
                    "\n" + T($"会话 {chats} · 失败或中断 {failed} · 可用空间 {free:N1} GiB",
                        $"Chats {chats} · Failed or interrupted {failed} · Free {free:N1} GiB") +
                    "\n" + (core ? T("已找到任务引擎","Task engine found") : T("缺少任务引擎，请检查安装。","Task engine missing. Check the installation.")) +
                    "\n" + T($"已配置 {prefs.Models.Count} 个模型","{prefs.Models.Count} configured models");
            }
            catch { report.Text=T("无法完成检查，请检查磁盘和工作目录权限。","Check the drive and work folder permissions."); }
            finally { run.IsEnabled=true; }
        });
        AutomationProperties.SetAutomationId(run,"settings.diagnose");
        AutomationProperties.SetAutomationId(report,"settings.report");
        return Group(Text(T("本机诊断","Local diagnostics"),15,true),
            Caption(T("只检查本机数据和安装文件，不上传聊天或密钥。","Checks local data and files. No chats or keys are uploaded.")),
            run, report);
    }
}
