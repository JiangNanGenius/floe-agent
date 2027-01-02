// SPDX-License-Identifier: MPL-2.0
using Floe.Windows;
using Floe.Windows.Host;
using System.Text.Json.Nodes;

internal static class WindowsAccessTests
{
    internal static async Task Verify()
    {
        static void Check(bool condition,string name)
        {
            if (!condition) throw new InvalidDataException(name);
            Console.WriteLine("PASS "+name);
        }
        Check(WindowsAccess.ShouldRequest([],false) && WindowsAccess.ShouldRequest(["--tray"],false),
            "normal and login launch request Windows consent");
        Check(!WindowsAccess.ShouldRequest([],true) && !WindowsAccess.ShouldRequest(["--tray"],true)
            && !WindowsAccess.ShouldRequest([],null),"no elevation loop or guessing");
        foreach(var arg in new[]{"--smoke-test","--verify-install","--floe-elevated","--floe-update-apply","--floe-update-health","other"})
            Check(!WindowsAccess.ShouldRequest([arg],false) && !WindowsAccess.ShouldRequest(["--tray",arg],false),
                "no prompt for "+arg);
        var ticket=Guid.NewGuid();
        var path=Path.Combine(Path.GetTempPath(),"安装 目录","FloeAgent.exe");
        var info=WindowsAccess.LaunchInfo(path,"fixture",ticket,true);
        Check(info.FileName==path && info.WorkingDirectory==Path.GetDirectoryName(path) &&
            info.UseShellExecute && info.Verb=="runas" &&
            info.ArgumentList.SequenceEqual(["--floe-elevated","fixture",ticket.ToString("N"),"--tray"]),
            "fixed application and arguments, preserve tray");
        Check(Runtime.RoutineCommand("cmd","VER") && Runtime.RoutineCommand("powershell","Get-Location") &&
            !Runtime.RoutineCommand("powershell","Get-Location; echo more") && !Runtime.RoutineCommand("cmd","ver > file")
            && !Runtime.RoutineCommand("wsl","ver"),"only exact native read operations are routine");
        var dir=Directory.CreateTempSubdirectory("floe-policy-");
        try
        {
            var root=dir.CreateSubdirectory("项目").FullName;
            var seen=new List<ShellTools.ShellRequest>();
            using var host=new ToolHost(root,dir.CreateSubdirectory("state").FullName,(_,_)=>throw new InvalidOperationException(),
                _=>{},approveShell: request=> { seen.Add(request);return Task.FromResult(false); });
            foreach (var job in new[]{false,true})
            {
                JsonObject input=new(){["command"]="echo hello",["host"]="cmd"};
                JsonObject args=job ? new(){["tool"]="exec.shell",["arguments"]=input.ToJsonString()} : input;
                try
                {
                    await host.ExecuteAsync(job ? "jobs.submit" : "exec.shell",args,"agent",default);
                    throw new InvalidDataException("Unexpected execution");
                }
                catch(HostToolException e) when (e.Code==HostErrorCode.Denied) { }
                Check(seen.Count==(job ? 2 : 1) && seen[^1].Background==job && seen[^1].Command=="echo hello" &&
                    seen[^1].Host=="cmd",job ? "background job gate" : "foreground gate");
            }
        }
        finally { dir.Delete(true); }
    }
}
