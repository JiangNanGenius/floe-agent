// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Link.Wire;

namespace Floe.Windows;

// Never derive a phone snapshot by parsing the desktop log. Tool output,
// arguments, call IDs, local drafts and guidance from other grants stay local.
internal sealed partial class Store
{
    private void InitializeProgress() => Exec("""
        CREATE TABLE IF NOT EXISTS run_steps(
            seq INTEGER PRIMARY KEY, owner TEXT NOT NULL, run TEXT NOT NULL,
            step TEXT NOT NULL, tool TEXT NOT NULL, state TEXT NOT NULL,
            grant_id TEXT REFERENCES device_grants(grant_id) ON DELETE CASCADE,
            preview TEXT, UNIQUE(owner,run,step),
            FOREIGN KEY(owner,run) REFERENCES device_runs(owner,run) ON DELETE CASCADE);
        CREATE INDEX IF NOT EXISTS progress_by_run ON run_steps(owner,run,seq);
        """);

    internal string? InitialPrompt(Conversation t)
    {
        using var cmd = Cmd("""
            SELECT content FROM messages m JOIN device_runs r ON m.seq=r.first_seq AND m.owner=r.owner
            WHERE r.owner=@p0 AND r.run=@p1 AND m.role='user'
            """, t.Id, t.Run);
        return cmd.ExecuteScalar() as string;
    }

    internal string BeginStep(Conversation t, string tool)
    {
        string id = Uuid();
        Exec("INSERT INTO run_steps(owner,run,step,tool,state) VALUES(@p0,@p1,@p2,@p3,'running')",
            t.Id, t.Run, id, tool);
        return id;
    }

    internal void EndStep(Conversation t, string id, string state) =>
        Exec("UPDATE run_steps SET state=@p0 WHERE owner=@p1 AND run=@p2 AND step=@p3", state, t.Id, t.Run, id);

    internal void QueueGuidance(Conversation t, string id, string text, ProjectGrant? grant) =>
        Exec("""
            INSERT INTO run_steps(owner,run,step,tool,state,grant_id,preview)
            VALUES(@p0,@p1,@p2,'','queued',@p3,@p4)
            """, t.Id, t.Run, id, grant?.Id, text);

    internal List<(string Id, string Tool, string State, string? Text)> Steps(Conversation t,
        ProjectGrant? grant, bool guidance)
    {
        using var cmd = Cmd("""
            SELECT step,tool,state,preview FROM run_steps
            WHERE owner=@p0 AND run=@p1 AND (preview IS NOT NULL)=@p2
              AND (@p2=0 OR @p3 IS NULL OR grant_id=@p3)
            ORDER BY seq DESC LIMIT @p4
            """, t.Id, t.Run, guidance, grant?.Id,
            guidance ? RemoteControlLimits.MaximumQueuedInputs : RemoteControlLimits.MaximumToolActivities);
        using var r = cmd.ExecuteReader();
        List<(string, string, string, string?)> items = [];
        while (r.Read()) items.Add((r.GetString(0), r.GetString(1), r.GetString(2), r.IsDBNull(3) ? null : r.GetString(3)));
        items.Reverse();
        return items;
    }
}

internal sealed partial class Runtime
{
    // Closed set. Even the tool name on a refused model call is untrusted.
    private static string PublicTool(string name) => name switch
    {
        "workspace.listDirectory" or "workspace.readFile" or "workspace.writeFile" or "workspace.createFile" or
        "workspace.applyPatch" or "web.search" or "web.fetch" or "user.ask" or "checklist.updatePlan" or
        "checklist.readPlan" or "plan.submit" or "delegate" or "delegate.wait" => name,
        _ => "action"
    };

    internal string ToolLabel(string tool) => tool switch
    {
        "workspace.listDirectory" => T("浏览项目", "List project files"),
        "workspace.readFile" => T("读取文件", "Read file"),
        "workspace.writeFile" => T("替换文件内容", "Replace file contents"),
        "workspace.createFile" => T("创建文件", "Create file"),
        "workspace.applyPatch" => T("应用补丁", "Apply patch"),
        "delegate" => T("委派子任务", "Delegate subtask"),
        "delegate.wait" => T("等待子任务", "Wait for subtask"),
        "user.ask" => T("询问用户", "Ask a question"),
        "web.search" => T("搜索网页", "Search the web"),
        "web.fetch" => T("读取网页", "Read web page"),
        "checklist.readPlan" => T("查看计划", "Read plan"),
        "checklist.updatePlan" => T("更新计划", "Update plan"),
        "plan.submit" => T("提交计划", "Submit plan"),
        _ => T("执行操作", "Task action")
    };

    internal string StepState(string state, bool live) => state switch
    {
        "completed" => T("已完成", "Completed"),
        "failed" => T("未完成", "Failed"),
        "declined" => T("已拒绝", "Declined"),
        "blocked" => T("受限", "Blocked"),
        _ when !live || Stopping => T("结果未确认", "Outcome unconfirmed"),
        _ when Pending is { Question: true } => T("待回答", "Needs an answer"),
        _ when Pending != null => T("待审批", "Needs approval"),
        _ => T("进行中", "In progress")
    };

    internal string Delivery(string state, bool live)
    {
        if (state == "sent") return T("已发往执行器，未确认采用", "Sent to engine, use unconfirmed");
        if (state == "queued" && live && !Stopping) return T("已收到，等待发送", "Received, waiting to send");
        return T("已收到，送达未确认", "Received, delivery unconfirmed");
    }
}
