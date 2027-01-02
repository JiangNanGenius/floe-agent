// SPDX-License-Identifier: MPL-2.0
using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Avalonia.Threading;
using Floe.Windows.Extensions;
using Floe.Windows.Host;
using Floe.Windows.Link;
using Floe.Windows.Updates;

namespace Floe.Windows;

internal sealed record FileReview(string Tool, string Path, string Preview, bool Overwrite);
internal sealed record Prompt(string Id, string Title, string Text, bool Question, long Created, FileReview? File = null, QuestionCard? Card = null, bool LocalOnly = false)
{
    public TaskCompletionSource<string?> Answer { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
}
internal sealed partial class Runtime(Store store, Preferences settings) : IAsyncDisposable
{
    public readonly Store Db = store;
    public readonly Preferences Settings = settings;
    public readonly Updater Updates = new();
    public LinkService? Link { get; private set; }
    public Conversation? Active { get; private set; }
    private Func<bool>? revealRun;
    internal bool CanRevealRun(Conversation run) =>
        ReferenceEquals(run, Active) && !Stopping && revealRun?.Invoke() == true;
    public string Answer { get; private set; } = "";
    public Prompt? Pending { get; private set; }
    internal bool Recovering { get; private set; }
    public bool Stopping => cancel?.IsCancellationRequested == true;
    private long started;
    private CancellationTokenSource? cancel;
    private Process? core;
    private readonly SemaphoreSlim writing = new(1);
    private ToolHost? host;
    private ExtensionService? extensions;
    public event Action? Changed;
    public event Action<string>? Output;
    public event Action<string>? Finished;
    private string T(string zh, string en) => Settings.T(zh, en);
    public async Task Bridge(bool enable)
    {
        if (enable && Link == null)
        {
            var service = new LinkService(Path.Combine(Db.DirectoryPath, "DeviceLink"), Remote,
                new RelayPolicy(Settings.AcrossNetworks, Settings.AcrossNetworks ? Settings.CustomRelay : null));
            service.SetTaskHost(Settings.Executor,(peer,request)=>DispatchTask(service,peer,request));
            try
            {
                await service.StartAsync();
                Link=service;
                await ApplyNetwork();
            }
            catch { Link=null; await service.DisposeAsync(); throw; }
        }
        else if (!enable && Link is { } old) { Link = null; await old.DisposeAsync(); }
        Settings.Bridge = enable; Db.Save(Settings);
    }
    internal async Task ApplyNetwork()
    {
        Db.Save(Settings);
        RecheckFollowUp();
        FollowUpsChanged?.Invoke();
        if (Link is not {} service) return;
        service.SetTaskHost(Settings.Executor,(peer,request)=>DispatchTask(service,peer,request));
        await service.ConfigureNetworkAsync(new Floe.Windows.Link.NetworkPolicy(Environment.MachineName,Settings.Center,Settings.Executor,
            Settings.Forwarder,Settings.Primary,Settings.Backup,Settings.Members,Settings.ForwardPeers),
            service.Peers.Where(p=>Db.Grants(p.Id).Count!=0).Select(p=>p.Id));
    }

    internal void ForgetPermissions(string id)
    {
        Link?.InvalidateAccess();
        Db.Withdraw(id);
        RecheckFollowUp();
        FollowUpsChanged?.Invoke();
        Settings.Members.Remove(id);
        Settings.ForwardPeers.Remove(id);
        if(Settings.Primary==id) Settings.Primary=null;
        if(Settings.Backup==id) Settings.Backup=null;
        Db.Save(Settings);
    }
    private async Task<string?> Ask(string title, string text, bool question, CancellationToken token, FileReview? file = null, QuestionCard? card = null, bool localOnly = false)
    {
        token.ThrowIfCancellationRequested();
        if (Pending != null) throw new InvalidOperationException("A request is pending.");
        Pending = new(Guid.NewGuid().ToString(), title, text, question, Store.Now, file, card, localOnly || Active?.Mode == "goal" ||
            Active is { Run: { } run } active && Db.WebConversation(active.Id, run) != null);
        try
        {
            Changed?.Invoke();
            return await Pending.Answer.Task.WaitAsync(token);
        }
        finally { Pending = null; Changed?.Invoke(); }
    }
    private async Task<bool> Approve(string title, string text)
    {
        if (!Dispatcher.UIThread.CheckAccess())
            return await Dispatcher.UIThread.InvokeAsync(() => Approve(title, text));
        if (cancel == null) return false;
        var token = cancel.Token;
        if (title == "high")
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
            timeout.CancelAfter(TimeSpan.FromSeconds(5));
            try
            {
                if (await ApprovalReviewer.Query(text,Db.DirectoryPath,timeout.Token) != "clear")
                {
                    Activity(T("安全检查未通过，命令已停止。","Safety check did not pass. Command stopped."));
                    return false;
                }
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
                token.ThrowIfCancellationRequested();
                Activity(T("安全检查不可用，命令未执行。","Safety check unavailable. Command was not run."));
                return false;
            }
        }
        return await Ask(title, text, false, token) == "allow";
    }
    public void Stop()
    {
        if (cancel == null || Stopping) return;
        cancel.Cancel(); Changed?.Invoke();
    }
    private async Task Send(object payload, CancellationToken token, Action? beforeWrite = null)
    {
        var process = core ?? throw new InvalidOperationException("No active session.");
        string line = JsonSerializer.Serialize(payload);
        if (line.Length > 32 * 1024 * 1024) throw new InvalidDataException(T("上下文太长，请新建会话。", "Context too long. Start a new conversation."));
        await writing.WaitAsync(token);
        try
        {
            beforeWrite?.Invoke();
            await process.StandardInput.WriteLineAsync(line.AsMemory(), token);
            await process.StandardInput.FlushAsync(token);
        }
        finally { writing.Release(); }
    }
    public async Task Steer(string text, string? operation = null, ProjectGrant? grant = null, WaitingInput? queued = null)
    {
        if (Recovering || Active == null || cancel == null || core == null || Stopping) throw new InvalidOperationException("No active run.");
        var current = Active;
        string id = operation ?? Store.Uuid();
        if (queued != null && (grant != null || operation != null || Pending != null)) throw new InvalidOperationException();
        var held = queued == null ? null : Db.HoldForSteer(current,queued,text,id);
        Db.QueueGuidance(current, id, Clip(text, 500), grant);
        try
        {
            await Send(new { v = 1, op = "steer", id = current.Run, text }, cancel.Token, () =>
            {
                if (Active != current || Stopping || Pending != null) throw new InvalidOperationException("Run changed");
                if (held != null) Db.CheckQueuedSteer(current,held,text);
                if (grant != null && (!Settings.Executor || !Db.Authorized(grant) || !Db.Owns(current, grant)))
                    throw new DeviceFailure("notShared");
            });
            // A successful pipe flush says nothing about whether the engine
            // consumed the text, or whether a provider used it in its reply.
            if (held != null)
            {
                if (Active != current || Stopping) throw new InvalidOperationException();
                Db.FinishQueuedSteer(current,held,text);
            }
            else
            {
                Db.EndStep(current, id, "sent");
                if (Active == current) Db.Append(current.Id, new("user", text));
            }
        }
        catch { Db.EndStep(current, id, "uncertain"); throw; }
        Changed?.Invoke();
    }
    private static readonly JsonObject QuestionSchema = BuildQuestionSchema();
    private void Activity(string text)
    {
        if (!Dispatcher.UIThread.CheckAccess()) { Dispatcher.UIThread.Post(() => Activity(text)); return; }
        Output?.Invoke(text);
    }
    // Native shell, extensions and background jobs could read arbitrary host
    // files. A project grant cannot delegate those local privileges.
    internal static bool RemoteTool(ProjectGrant source,string name) =>
        name is "user.ask" or "web.fetch" or "web.search" or "checklist.readPlan" or "checklist.updatePlan" ||
        (source.Files && name is "workspace.listDirectory" or "workspace.readFile" or "workspace.createFile" or
            "workspace.writeFile" or "workspace.applyPatch");

    internal void CheckRemoteTool(ProjectGrant source,string name,JsonObject args)
    {
        if(!Settings.Executor || !Db.Authorized(source) || !RemoteTool(source,name)) throw new UnauthorizedAccessException();
        if(name.StartsWith("workspace.",StringComparison.Ordinal))
            GuardExport(source.Root,(string?)args["path"]??"",name=="workspace.listDirectory",name=="workspace.createFile");
    }

    public async Task Run(Conversation thread, Message prompt, string? reservedRun = null, ProjectGrant? source = null, string? creation = null, string? webOperation = null, ComposerDraft? consumedDraft = null,
        bool localPlan = false, PlanReview? confirmedPlan = null, GoalTurn? goal = null, WebProject? webProject = null,
        AnswerRecovery? recovery = null, RunEffort? effort = null, Action<bool>? goalReceipt = null,
        Action? onSubmitted = null)
    {
        if (Active != null) throw new InvalidOperationException(T("已有任务在运行。", "A task is running."));
        var model = Settings.Current() ?? throw new InvalidOperationException(T("请先添加模型。", "Add a model first."));
        if (thread.Root != "" && !Directory.Exists(thread.Root)) throw new DirectoryNotFoundException(thread.Root);
        var secret = Db.Key(model.Id);
        var profile = model;
        if (recovery != null)
        {
            if (recovery.Task != thread || reservedRun != null || source != null || creation != null ||
                webOperation != null || webProject != null || consumedDraft != null || localPlan ||
                confirmedPlan != null || goal != null || Db.RecoveryFor(thread,model) != recovery)
                throw new InvalidOperationException();
            effort = Db.PreviousEffort(thread);
            model = model with { Tools = false };
        }
        if (effort != null && (source != null || webOperation != null || creation != null || goal != null ||
            !effort.Matches(model,thread.Mode)))
            throw new InvalidOperationException(T("模型或模式已更改，请核对思考强度。","Model or mode changed. Check reasoning effort."));
        var modelEffort = effort == null && recovery == null && thread.Mode != "chat" && reservedRun == null
            ? Db.EffortLevel(null,"agent",EffortBinding.ModelKey(model)) : null;
        var history = Db.History(thread.Id, true, recovery?.Through).Where(m => m.Role is "user" or "assistant").ToList();
        long? planStamp = localPlan && thread.Mode == "plan" && source == null && webOperation == null
            ? Store.PlanStamp(thread.Root) : null;
        // The proposal stays model-authored. Only the desktop confirmation is a user instruction.
        if (confirmedPlan != null) history.Add(new("assistant", confirmedPlan.Body));
        // Keep execution guidance out of the user's stored message.
        if (recovery == null) history.Add(goal is { Verify: false } ? prompt with
        {
            Content = T("先检查现状，只处理未完成的部分，报告证据和阻碍。不要重复已完成的操作。\n\n",
                "Inspect current progress first. Work only on unmet criteria. Report evidence and blockers. Do not repeat completed actions.\n\n") + prompt.Content
        } : prompt);
        if (!model.Vision && history.Any(m => m.Images?.Length > 0)) throw new InvalidOperationException(T("请选择支持图片的模型。", "Choose a model with image support."));
        started = Store.Now;
        var current = thread with { Updated = started, Run = recovery?.Task.Run ?? reservedRun ?? Guid.NewGuid().ToString(), Outcome = "running" };
        if(source!=null && (!Settings.Executor || !Db.Authorized(source) || source.Root!=thread.Root))
            throw new UnauthorizedAccessException();
        bool webFiles = webProject?.Files == true;
        if (webProject != null && (webOperation == null || Web?.Tasks.Owns(webProject) != true) ||
            webOperation != null && (source != null || Web?.Enabled != true || history.Count != 1 ||
            thread.Root != (webProject?.Root ?? "") || thread.Mode != (webFiles ? "agent" : "chat")))
            throw new UnauthorizedAccessException();
        if (recovery != null) Db.ResumeAnswer(current,recovery,profile);
        else Db.StartRun(current, prompt, source, creation, webOperation, consumedDraft, confirmedPlan, goal, webProject,
            effort: effort, goalReceipt: goalReceipt, localEditor: consumedDraft != null && (secret.Length == 0 || !prompt.Content.Contains(secret, StringComparison.Ordinal)));
        // Closing the listener detaches the browser. An explicit project revocation
        // instead cancels the run and fences outstanding desktop approvals.
        bool ReceiptMatches() => webOperation == null || Db.WebRunMatches(current.Id, current.Run!, webOperation, webProject);
        void CheckWebRun()
        {
            if (webProject?.Current(Db) == false || !ReceiptMatches()) throw new UnauthorizedAccessException();
        }
        static bool WebFile(string tool) => tool is "workspace.readFile" or "workspace.createFile" or
            "workspace.writeFile" or "workspace.applyPatch";
        bool verifying = goal?.Verify == true;
        var executionMode = goal == null ? thread.Mode : verifying ? "chat" : "agent";
        bool DeviceCurrent() => source == null || Settings.Executor && Db.Authorized(source) && Db.Owns(current, source);
        void CheckStart()
        {
            CheckWebRun();
            if (!DeviceCurrent()) throw new UnauthorizedAccessException(T("项目授权已失效，任务未启动。",
                "Project access is no longer valid. The task did not start."));
        }
        // Navigation is local and read-only. Check the original grant and
        // receipt, without acquiring a new grant or changing a web session.
        revealRun = () => DeviceCurrent() &&
            (webProject == null || !webProject.Revoked && Db.WebStamp(webProject.Root) == webProject.Stamp) &&
            ReceiptMatches();
        bool limited = false;
        Recovering = recovery != null;
        Active = current; Answer = "";
        cancel = new(); var token = cancel.Token;
        bool editorSubmission = goalReceipt != null || onSubmitted != null;
        // A device receipt already owns this run. Even a failed first refresh
        // must close it, keeping the original operation and run identifiers.
        bool deviceRefresh = source != null;
        if (!editorSubmission && !deviceRefresh) Changed?.Invoke();
        string outcome = "failed";
        try
        {
            // StartRun has committed. Consume the submitted input before a refresh can
            // re-enter the editor. A failed refresh must still finalize this run.
            onSubmitted?.Invoke();
            if (editorSubmission || deviceRefresh) Changed?.Invoke();
            // A successful callback can also finish or replace this run. The
            // accepted receipt remains valid even when it no longer owns work.
            if (deviceRefresh && !Db.DeviceStartPending(current)) return;
            deviceRefresh = false;
            onSubmitted = null;
            if (source != null)
            {
                token.ThrowIfCancellationRequested();
                CheckStart();
            }
            bool localProject = source == null && webOperation == null && executionMode == "agent" && current.Root.Length != 0;
            var policy = localProject ? Db.ReviewPolicy(current.Id,current.Root) : null;
            bool askFiles = webFiles || localProject && policy != FilePolicy.FullAccess;
            var automatic = localProject && goal == null && !Recovering && policy == FilePolicy.Model ? current : null;
            long projectStamp = askFiles ? ProjectGrant.RootStamp(current.Root) : 0;
            var searchUrl = Settings.SearchEndpoint;
            JsonArray tools = [];
            if (model.Tools && !verifying)
            {
                tools.Add(QuestionSchema.DeepClone());
                if (webOperation == null && executionMode != "chat") foreach (var item in PlanningTools)
                    if (executionMode == "plan" || (string?)item!["name"] != "plan.submit") tools.Add(item!.DeepClone());
            }
            var state = Path.Combine(Db.DirectoryPath, "Tasks", thread.Id);
            Directory.CreateDirectory(state);
            if (model.Tools && (webOperation == null || webFiles))
            {
                var readStamp = thread.Root.Length == 0 ? null : Store.PlanStamp(thread.Root);
                void HostOutput(string line)
                {
                    if (token.IsCancellationRequested) return;
                    if (!Dispatcher.UIThread.CheckAccess())
                    {
                        Dispatcher.UIThread.Post(() => HostOutput(line));
                        return;
                    }
                    // A previous host can still be draining after another run starts.
                    if (!ReferenceEquals(Active, current) || Stopping) return;
                    Activity(secret.Length == 0 ? line : line.Replace(secret, "••••", StringComparison.Ordinal));
                }
                host = new ToolHost(thread.Root, state, Approve, HostOutput, (stream, full) =>
                {
                    token.ThrowIfCancellationRequested();
                    CheckWebRun();
                    if (readStamp == null || Store.PlanStamp(thread.Root) != readStamp ||
                        (source != null && (!Settings.Executor || !source.Files || !Db.Authorized(source) || !Db.Owns(current, source))) ||
                        !SameFile(stream, full)) throw new UnauthorizedAccessException();
                    return OperatingSystem.IsWindows() ? WorkspaceFileId(stream) : (0u, 0UL);
                }, dataRoot: Db.DirectoryPath);
                foreach (var item in host.Describe(executionMode))
                {
                    var descriptor = item!.DeepClone().AsObject();
                    var capability = (string)descriptor["name"]!;
                    if (webFiles && !WebFile(capability)) continue;
                    if (verifying && capability is not ("workspace.readFile" or "workspace.listDirectory")) continue;
                    if(source!=null && !RemoteTool(source,capability)) continue;
                    if (thread.Root.Length == 0 && capability is not ("web.search" or "web.fetch")) continue;
                    if (capability == "web.search")
                    {
                        if (searchUrl.Length == 0) continue;
                        descriptor["description"] = "Search the public web using the configured service.";
                        descriptor["parameters"]!["properties"]!.AsObject().Remove("endpoint");
                        descriptor["parameters"]!["required"] = new JsonArray("query");
                    }
                    tools.Add(descriptor);
                }
            }
            var extra = new HashSet<string>();
            if (webOperation == null && source==null && model.Tools && executionMode == "agent")
            {
                extensions = new ExtensionService(Path.Combine(Db.DirectoryPath, "Extensions"), Approve);
                await extensions.ConfigureAsync(Settings.Extensions, token);
                foreach (var item in extensions.Describe(executionMode))
                {
                    extra.Add(item!["name"]!.GetValue<string>()); tools.Add(item.DeepClone());
                }
            }
            if (!Recovering) AddDelegationTools(tools, current, model, source, webOperation);
            bool longSmoke = Program.Smoke && model.Id == "qa-long";
            if (longSmoke) PrepareLongFixture(host ?? throw new InvalidDataException(), tools, thread.Root, prompt.Content);
            var allowed = tools.Select(t => t!["name"]!.GetValue<string>()).ToHashSet();
            if (allowed.Count != tools.Count) throw new InvalidDataException("Tool name conflict");
            token.ThrowIfCancellationRequested();
            string exe = EffortBinding.Host;
            using var process = new Process
            {
                StartInfo = new ProcessStartInfo(exe)
                {
                    WorkingDirectory = state,
                    UseShellExecute = false,
                    RedirectStandardInput = true,
                    RedirectStandardOutput = true,
                    StandardInputEncoding = new UTF8Encoding(false),
                    StandardOutputEncoding = new UTF8Encoding(false, true),
                    CreateNoWindow = true
                }
            };
            TaskEnvironment.Apply(process.StartInfo, Db.DirectoryPath);
            if (!process.Start()) throw new InvalidOperationException("Core failed to launch");
            core = process;
            try
            {
                var messages = history.Select(m => new { role = m.Role, content = m.Content, images = m.Images ?? [] });
                var start = new Dictionary<string,object?>
                {
                    ["v"] = 1, ["op"] = "start", ["id"] = current.Run,
                    ["baseUrl"] = model.BaseUrl, ["key"] = secret, ["model"] = model.Model,
                    ["provider"] = model.Provider, ["mode"] = executionMode,
                    ["contextTokens"] = model.ContextTokens, ["maxOutputTokens"] = model.MaxOutputTokens,
                    ["omitReasoningParameters"] = model.OmitReasoningParameters, ["modelEffort"] = modelEffort,
                    ["answerRecovery"] = recovery == null ? null : recovery.Continue ? "resume" : "retry",
                    ["messages"] = messages, ["tools"] = tools,
                    ["db"] = Path.Combine(state, "engine.sqlite"), ["conversationId"] = thread.Id
                };
                if (effort != null) start["reasoningEffort"] = effort.Level;
                await Send(start, token, CheckStart);
                var calls = new HashSet<string>();
                for (; ; )
                {
                    var line = await process.StandardOutput.ReadLineAsync(token) ?? throw new EndOfStreamException(T("核心意外退出。", "The engine stopped unexpectedly."));
                    if (line.Length > 16 * 1024 * 1024) throw new InvalidDataException("Response too large");
                    var e = JsonNode.Parse(line)!.AsObject();
                    if ((int?)e["v"] != 1 || !string.Equals((string?)e["id"], current.Run, StringComparison.OrdinalIgnoreCase))
                        throw new InvalidDataException("Unexpected response");
                    var text = (string?)e["text"] ?? "";
                    if (webOperation != null) CheckWebRun();
                    switch ((string?)e["event"])
                    {
                        case "delta":
                            if (Answer.Length + text.Length > 4 * 1024 * 1024) throw new InvalidDataException("Response too large");
                            Answer += text; Changed?.Invoke(); break;
                        case "tool":
                            if (Recovering) throw new InvalidDataException();
                            var name = (string)e["name"]!;
                            var call = (string)e["callId"]!;
                            if (!calls.Add(call) || calls.Count > 128) throw new InvalidDataException("Repeated or excessive tool calls");
                            var args = e["arguments"]!.AsObject();
                            if (longSmoke && (calls.Count != 1 || call != "once" || !allowed.Contains(name) ||
                                args.Count != 1 || (name == "jobs.result" ? (string?)args["jobID"] != "synthetic" :
                                    name != "workspace.readFile" || (string?)args["path"] != "qa.txt")))
                                throw new InvalidDataException("Unexpected smoke operation");
                            var step = Db.BeginStep(current, PublicTool(name));
                            var actionName = allowed.Contains(name) ? name : PublicTool(name);
                            Activity(actionName);
                            string stepState = "completed";
                            bool error = false; string result;
                            try
                            {
                                if (goal != null && Store.PlanStamp(thread.Root) != goal.Stamp) throw new UnauthorizedAccessException();
                                if (!allowed.Contains(name)) throw new UnauthorizedAccessException(name);
                                string? version = null;
                                if (webOperation != null && name != "user.ask")
                                {
                                    if (!webFiles || !WebFile(name)) throw new UnauthorizedAccessException();
                                    version = await WebTarget(current.Root, name, args, token);
                                    CheckWebRun();
                                }
                                if(source!=null)
                                {
                                    CheckRemoteTool(source,name,args);
                                    if(name is "workspace.writeFile" or "workspace.applyPatch" or "workspace.createFile")
                                    {
                                        // A scoped, one-shot review never grants a standing tool permission.
                                        var review = new FileReview(name, (string)args["path"]!,
                                            (string)args[name == "workspace.applyPatch" ? "patch" : "content"]!,
                                            name == "workspace.createFile" && (bool?)args["overwrite"] == true);
                                        if (await Ask(T("更改项目文件", "Change project file"),
                                            name + "\n" + args.ToJsonString(), false, token, review) != "allow")
                                        {
                                            stepState = "declined";
                                            throw new UnauthorizedAccessException();
                                        }
                                        CheckRemoteTool(source,name,args);
                                    }
                                }
                                else if (askFiles && !await ReviewLocalFile(name, args, current.Root, projectStamp, token, automatic, prompt.Content))
                                {
                                    stepState = "declined";
                                    throw new UnauthorizedAccessException();
                                }
                                if (webOperation != null)
                                {
                                    if (version != null)
                                    {
                                        if (version != await WebTarget(current.Root, name, args, token))
                                            throw new UnauthorizedAccessException();
                                        if (name != "workspace.createFile" && args["expectedSHA256"] == null)
                                            args["expectedSHA256"] = version;
                                    }
                                    token.ThrowIfCancellationRequested();
                                    CheckWebRun();
                                }
                                if (name == "web.search") args["endpoint"] = searchUrl;
                                result = name is "delegate" or "delegate.wait"
                                    ? await RunDelegation(current, model, secret, source, webOperation, name, call, args, token)
                                    : name == "user.ask" ?
                                    await AskQuestions(args, token) :
                                    name is "checklist.updatePlan" or "checklist.readPlan" or "plan.submit" ? Plan(thread.Id, name, args, planStamp) :
                                    extra.Contains(name) ? await extensions!.ExecuteAsync(name, args, executionMode, token) :
                                    await host!.ExecuteAsync(name, args, executionMode, token, () => stepState = "failed");
                            }
                            catch (Exception ex) when (ex is not OperationCanceledException)
                            {
                                error = true;
                                if (webOperation != null) result = T("操作未执行。", "Operation unavailable.");
                                else if (name.StartsWith("mcp.", StringComparison.Ordinal))
                                    result = ex is ExtensionException { Code: ExtensionErrorCode.TooLarge }
                                        ? T("扩展结果超过上限，未保留，未自动重试。", "Extension result exceeded the limit. No copy retained or automatic retry.")
                                        : T("扩展未返回可核实的结果，未自动重试。", "No verified extension result. No automatic retry.");
                                else result = ex.Message;
                                if (stepState != "declined") stepState = ex switch
                                {
                                    UnauthorizedAccessException => "blocked",
                                    HostToolException { Code: HostErrorCode.Denied } or
                                    ExtensionException { Code: ExtensionErrorCode.Denied } => "declined",
                                    _ => "failed"
                                };
                            }
                            Db.EndStep(current, step, stepState);
                            token.ThrowIfCancellationRequested();
                            if (source != null && (!Settings.Executor || !Db.Authorized(source) || !Db.Owns(current, source)))
                                throw new UnauthorizedAccessException();
                            var activity = askFiles && stepState == "declined"
                                ? ToolLabel(name) + " · " + StepState(stepState, false)
                                : actionName + (stepState == "completed" ? "" : " · " + StepState(stepState, false));
                            Db.Append(thread.Id, new("activity", activity));
                            await Send(new { v = 1, op = "result", id = current.Run, callId = call, text = result, error }, token, () =>
                            {
                                token.ThrowIfCancellationRequested();
                                CheckWebRun();
                                if (source != null && (!Settings.Executor || !Db.Authorized(source) || !Db.Owns(current, source)))
                                    throw new UnauthorizedAccessException();
                            });
                            break;
                        case "done":
                            limited = (string?)e["stopReason"] == "maxTokens";
                            outcome = "completed"; return;
                        case "error": throw new InvalidOperationException(text);
                        case "cancelled": outcome = "cancelled"; return;
                        default: throw new InvalidDataException("Unknown core event");
                    }
                }
            }
            finally
            {
                try
                {
                    if (!process.HasExited)
                    {
                        using var grace = new CancellationTokenSource(1500);
                        if (token.IsCancellationRequested) await Send(new { v = 1, op = "cancel", id = current.Run }, grace.Token);
                        process.StandardInput.Close();
                        await process.WaitForExitAsync(grace.Token);
                    }
                }
                catch (Exception ex) when (ex is IOException or OperationCanceledException or InvalidOperationException) { }
                finally { core = null; if (!process.HasExited) process.Kill(true); }
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { outcome = "cancelled"; }
        catch (Exception ex)
        {
            if (!deviceRefresh)
            {
                var reason = secret.Length > 0 ? ex.Message.Replace(secret, "••••") : ex.Message;
                Db.Append(thread.Id, new("error", reason));
            }
            if (onSubmitted != null)
                throw new InvalidOperationException(T("消息已保存，任务未启动。请查看会话记录。",
                    "Message saved. The task could not start. Check the conversation."), ex);
        }
        finally
        {
            await EndDelegations(current);
            bool failedRefresh = deviceRefresh && outcome == "failed";
            bool notifyFinished = !failedRefresh;
            try
            {
                if (goal != null && token.IsCancellationRequested) outcome = "cancelled";
                var finished = current with { Updated = Store.Now, Outcome = outcome };
                if (failedRefresh)
                {
                    // A refresh can re-enter the workbench. Never relabel a completed
                    // result or a new local run, or expose an exception on the wire.
                    notifyFinished = Db.FailDeviceRefresh(finished, T(
                        "无法刷新任务。请求已保存，任务未启动。",
                        "Could not refresh the task. The request was saved but the task did not start."));
                }
                else if (!ReceiptMatches()) outcome = "failed";
                else if (goal != null) Db.FinishGoal(finished, Answer);
                else if (recovery != null || consumedDraft != null && source == null && webOperation == null)
                    Db.FinishAnswer(finished,Answer,profile,limited,recovery);
                else
                {
                    if (Answer.Length > 0) Db.Append(thread.Id, new("assistant", Answer));
                    Db.Put(finished);
                }
            }
            catch { outcome = "failed"; throw; }
            finally
            {
                try
                {
                    host?.Dispose();
                    if (extensions != null) await extensions.DisposeAsync();
                }
                finally
                {
                    host = null;
                    extensions = null;
                    cancel.Dispose(); cancel = null; revealRun = null; Recovering = false; Active = null; Answer = "";
                    Changed?.Invoke();
                    if (notifyFinished) Finished?.Invoke(outcome);
                }
            }
        }
    }
    public async ValueTask DisposeAsync()
    {
        await CloseFollowUps();
        await SetWeb(false);
        Stop();
        if (Link != null) await Link.DisposeAsync();
        Db.Dispose();
    }
}
