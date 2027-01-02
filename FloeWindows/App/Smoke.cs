// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using System.Text.Json.Nodes;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private static TextBox[] ModelEditorFields(Window settings) =>
        new[] {"modelName","endpoint","modelID","key"}.Select(id =>
            SettingsTarget(settings,id) as TextBox ?? throw new InvalidDataException("Missing model editor field")).ToArray();

    private static void OpenSettingsCategory(Window window, string name)
    {
        var item = window.GetLogicalDescendants().OfType<Button>()
            .Single(b => AutomationProperties.GetName(b) == name);
        item.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
    }

    async Task SmokeTest()
    {
        // Isolated store selected before creating the main window. No network or real credentials.
        try
        {
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
            if (!IsVisible || Bounds.Width <= 0 || input.Bounds.Width <= 0) throw new InvalidOperationException("Window layout");
            void Screenshot(string name, Window? window=null)
            {
                if (Environment.GetEnvironmentVariable("FLOE_TEST_IMAGES") is not { } folder) return;
                window ??= this;
                using var image = new Avalonia.Media.Imaging.RenderTargetBitmap(new PixelSize((int)window.Bounds.Width, (int)window.Bounds.Height));
                image.Render(window); image.Save(Path.Combine(folder, name + ".png"));
            }
#if DEBUG
            if (int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_APPROVAL_PORT"),out int approvalPort))
            {
                await CheckApprovalModel(approvalPort,Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_WORK_FOLDER") is "zh" or "en")
            {
                await CheckWorkFolder(Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_EFFORT") is { } effortStage &&
                int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_EFFORT_PORT"),out int effortPort))
            {
                await CheckReasoning(effortStage,effortPort,Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_EXTENSION_EDITOR") is "zh" or "en")
            {
                await CheckExtensionEditor(Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_PROVIDER_CHOICES") is "zh" or "en")
            {
                await CheckProviderChoices(Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_TEXT_EDIT") is "zh" or "en")
            {
                await CheckTextEdit(Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_RENAME") is "zh" or "en")
            {
                await CheckFileRename(Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_HOLIDAYS") is "zh" or "en")
            {
                await CheckHolidays(Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_NEW_FOLDER") is "zh" or "en")
            {
                await CheckNewFolder(Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_DUPLICATE") is "zh" or "en")
            {
                await CheckFileDuplicate(Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_OFFICE_GUARD") is "zh" or "en")
            {
                await CheckOfficeGuard(Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_OFFICE_COPY") is "zh" or "en")
            {
                await CheckOfficeCopy(Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_TEXT_QUOTE") is "zh" or "en")
            {
                await CheckTextQuote(Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_OFFICE_QUOTE") is "zh" or "en")
            {
                await CheckOfficeQuote(Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_ATTACHMENT_REVIEW") is "zh" or "en")
            {
                await CheckAttachmentReview(Screenshot);
                return;
            }
            if (int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_MULTI_PORT"),out int multiPort) &&
                multiPort is > 1023 and <= 65535)
            {
                await CheckMultiAttachments(multiPort,Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_FOLDER_FILTER") is "zh" or "en")
            {
                await CheckFolderFilter(Screenshot);
                return;
            }
            if (int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_PENDING_RETURN"),out int pendingPort) &&
                pendingPort is > 1023 and <= 65535)
            {
                await CheckPendingReturn(pendingPort,Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_SCHEDULE_RUNS") is { } runStage &&
                int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_SCHEDULE_PORT"),out int runPort) &&
                runPort is > 1023 and <= 65535)
            {
                await CheckScheduleRuns(runStage,runPort,Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_QUEUE_ORDER") is { } orderStage &&
                int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_QUEUE_PORT"),out int orderPort) &&
                orderPort is > 1023 and <= 65535)
            {
                await CheckQueueOrder(orderStage,orderPort,Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_RECOVERY") is { } recoveryStage &&
                int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_RECOVERY_PORT"),out int recoveryPort) &&
                recoveryPort is > 1023 and <= 65535)
            {
                await CheckAnswerRecovery(recoveryStage,recoveryPort,Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_MESSAGE_LINKS") is "zh" or "en")
            {
                await CheckMessageLinks(Screenshot);
                return;
            }
            if (int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_HISTORY_PORT"), out int historyPort)
                && historyPort is > 1023 and <= 65535)
            {
                await CheckHistoryAttachments(historyPort, Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_SETTINGS_SEARCH") is "zh" or "en")
            {
                await CheckSettingsSearch(Screenshot);
                return;
            }
            if (int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_UPDATE_PORT"), out int updatePort)
                && updatePort is > 1023 and <= 65535)
            {
                await CheckUpdateHighlights(updatePort, Screenshot);
                return;
            }
#endif
            if (int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_CHANGES"), out int changesPort)
                && changesPort is > 1023 and <= 65535)
            {
                await CheckChanges(changesPort, Screenshot);
                return;
            }
            if (int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_INSPECTOR"), out int inspectorPort)
                && inspectorPort is > 1023 and <= 65535)
            {
                await CheckInspector(inspectorPort, Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_UNSENT") is { } draftStage)
            {
                await CheckUnsent(draftStage, Screenshot);
                return;
            }
            if (int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_RETURN_PORT"), out int returnPort) &&
                returnPort is > 1023 and <= 65535)
            {
                await CheckActiveReturn(returnPort, Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_FAILED_PROMPT") is { } promptStage &&
                int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_PROMPT_PORT"), out int promptPort) && promptPort is > 1023 and <= 65535)
            {
                await CheckFailedPrompt(promptStage, promptPort, Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_GOAL_STAGE") is { } goalStage &&
                int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_GOAL_PORT"), out int goalPort) && goalPort is > 1023 and <= 65535)
            {
                await CheckGoals(goalStage, goalPort, Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_PLAN_STAGE") is { } planStage &&
                int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_PLAN_PORT"), out int planPort) && planPort is > 1023 and <= 65535)
            {
                await CheckPlans(planStage, planPort, Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_DESKTOP") is { } stageName)
            {
                await DesktopNavigation(stageName, Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_TOOLBOX") is { } language)
            {
                await CheckToolbox(language == "zh", Screenshot);
                return;
            }
            if (Environment.GetEnvironmentVariable("FLOE_TEST_DRAFT_STAGE") is { } stage)
            {
                await CheckDraftRestart(stage, Screenshot);
                return;
            }
            bool compare = Environment.GetEnvironmentVariable("FLOE_TEST_TASK_PORT") != null;
            if (compare)
            {
                prefs.Chinese = true;
                prefs.Theme = "Light";
                Program.ApplyTheme(prefs);
                LayoutApp();
                await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
            }
            Screenshot("welcome");
            var sampleId = new string('a', 64);
            if (ShortDeviceId("abc") != "abc" || ShortDeviceId("") != "" || RosterKey("abc") != null ||
                ShortDeviceId(sampleId) != "aaaaaaaaaaaaaaaa…aaaaaa" || RosterKey(sampleId) != sampleId)
                throw new InvalidOperationException("Device ID display");
            var showDevices = SettingsDialog();
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
            var devices = OwnedWindows.Single();
            try
            {
                OpenSettingsCategory(devices, T("设备 Beta", "Devices Beta"));
                await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
                if (!devices.IsVisible || devices.Bounds.Width <= 0 || app.Link != null)
                    throw new InvalidOperationException("Device network dialog");
                if (compare) await Task.Delay(400);
                Screenshot("devices",devices);
                if (compare)
                {
                    var advanced = Avalonia.LogicalTree.LogicalExtensions.GetLogicalDescendants(devices).OfType<Expander>().First();
                    advanced.IsExpanded = true;
                    await Task.Delay(450);
                    Screenshot("devices-expanded", devices);
                }
            }
            finally { devices.Close(); }
            await showDevices;
            var t = db.New("Windows · 测试", db.DirectoryPath, "chat");
            db.Append(t.Id, new("user", "hello"));
            db.Append(t.Id, new("assistant", "**Hello**\n\n- Hello\n\n" + new string((char)96, 3) + "cs\nvar test = 1;\n" + new string((char)96, 3)));
            Select(t, t.Root);
            if (db.Threads("测试").Count != 1 || db.History(t.Id).Count != 2) throw new InvalidOperationException("History");
            var tasks = await app.HandleRemote("selftest", new JsonObject { ["operation"] = "listPage", ["offset"] = 0 });
            if ((int?)tasks["page"]?["totalCount"] != 1) throw new InvalidOperationException("Task paging");
            if (!db.Admit("test", "operation") || db.Admit("test", "operation")) throw new InvalidOperationException("Duplicate operation");
            if (OperatingSystem.IsWindows())
            {
                db.SaveKey(t.Id, "self-test"); if (db.Key(t.Id) != "self-test") throw new InvalidOperationException("DPAPI");
                db.SaveKey(t.Id, null);
            }
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
            Screenshot("conversation");
            if (compare)
            {
                async Task CaptureDialog(string name, Func<Task> show)
                {
                    var opened = show();
                    await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
                    if (opened.IsFaulted) await opened;
                    var dialog = OwnedWindows.Single();
                    try { Screenshot(name, dialog); }
                    finally { dialog.Close(); }
                    await opened;
                }
                await CaptureDialog("project", ChooseFolder);
                await CaptureDialog("settings", SettingsDialog);
            }
            var steps = JsonNode.Parse("""
            {"title":"Test","steps":[{"id":"one","title":"Check","status":"completed","evidence":["done"]}]}
            """)!.AsObject();
            app.Plan(t.Id, "checklist.updatePlan", steps);
            if ((int?)JsonNode.Parse(app.Plan(t.Id, "checklist.readPlan", new()))!["revision"] != 1)
                throw new InvalidOperationException("Checklist persistence");
            if (int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_PORT"), out int port) && port is > 1023 and <= 65535)
            {
                var model = new ModelProfile("fixture", "Fixture", $"http://127.0.0.1:{port}/v1", "fixture", "chat", false);
                prefs.Models.Add(model); prefs.Selected = model.Id;
                await app.Run(t, new Message("user", "SSE test"));
                var messages = db.History(t.Id);
                if (messages.Last().Content != "Floe · 验证通过" || db.Threads().Single().Outcome != "completed")
                    throw new InvalidOperationException("Engine fixture: " + messages.Last().Content);
            }
            if(Environment.GetEnvironmentVariable("FLOE_TEST_IMAGES") is {} output)
            {
                var samples=new JsonArray();
                foreach (var operation in new[]{"listTasks","listPage","taskDetail","resolveApproval","answerQuestion","cancelQuestion","steer","stop"})
                {
                    var run=Guid.NewGuid().ToString();
                    var req=new JsonObject {["version"]=1,["operation"]=operation,["conversationID"]=t.Id,["runID"]=run,
                        ["operationID"]=Guid.NewGuid().ToString(),["offset"]=0,["callID"]="approval",["requestID"]="pending",
                        ["decision"]=new JsonObject {["allow"]=false},["text"]="Please review",
                        ["target"]=new JsonObject{["conversationID"]=t.Id,["runID"]=run,["requestID"]="pending",["questionID"]="one",["expectedRevision"]=1},
                        ["answer"]=new JsonObject {["selectedOptionIDs"]=new JsonArray(),["freeText"]="ok"}};
                    var response=await app.HandleRemote("test",req);
                    if(response["steer"]?["accepted"]?.GetValue<bool>()==true ||
                        response["stop"]?["accepted"]?.GetValue<bool>()==true ||
                        response["approval"]?["resolution"]?.GetValue<string>()=="accepted" ||
                        response["question"]?["accepted"]?.GetValue<bool>()==true)
                        throw new InvalidOperationException("Stale remote operation");
                    samples.Add(new JsonObject{["request"]=req,["response"]=response});
                }
                await app.CheckLiveActions(t, samples);
                File.WriteAllText(Path.Combine(output,"control.json"),samples.ToJsonString());
            }
            db.Delete(t.Id);
            if (db.History(t.Id).Count != 0) throw new InvalidOperationException("Delete");
            if (Environment.GetEnvironmentVariable("FLOE_TEST_LONG_RESULTS") == "1")
            {
                if (port is <= 1023 or > 65535) throw new InvalidDataException("Missing fixture");
                await CheckLongResults(port);
            }
            if (int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_FLOW_PORT"), out int flowPort) &&
                flowPort is > 1023 and <= 65535) await CheckWorkflow(flowPort, Screenshot);
            if (int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_WEB_PORT"), out int webPort) &&
                webPort is > 1023 and <= 65535) await CheckWeb(webPort, Screenshot);
            if (int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_TASK_PORT"), out int taskPort) &&
                taskPort is > 1023 and <= 65535)
                await CheckTaskConsole(taskPort, Screenshot);
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        }
        catch (Exception e)
        {
            if (app.Active != null)
            {
                app.Stop();
                for (int i = 0; app.Active != null && i < 200; i++) await Task.Delay(20);
                closing = true;
            }
            Program.Result = 1;
            File.WriteAllText(Path.Combine(Program.DataPath, "failure.log"), e.ToString());
        }
        finally { Exit(); }
    }
}

internal sealed partial class Runtime
{
    internal async Task CheckLiveActions(Conversation t, JsonArray samples)
    {
        if (!Program.Smoke || Active != null || Link != null) throw new InvalidOperationException();
        var run = Guid.NewGuid().ToString();
        Active = t with { Run = run, Outcome = "running" };
        started = Store.Now;
        Db.Put(Active);
        cancel = new();
        async Task<JsonObject> Exchange(string name, JsonObject? fields = null)
        {
            var req = fields ?? new();
            req["version"] = 1;
            req["operation"] = name;
            req["conversationID"] = t.Id;
            req["runID"] = run;
            req["operationID"] = Guid.NewGuid().ToString();
            var result = await HandleRemote("paired", req);
            samples.Add(new JsonObject { ["request"] = req, ["response"] = result });
            return result;
        }
        try
        {
            Pending = new("approval", "Confirm", "Test only", false, started);
            await Exchange("taskDetail");
            await Exchange("resolveApproval", new() { ["callID"] = "approval", ["decision"] = new JsonObject { ["allow"] = true } });
            if (!Pending.Answer.Task.IsCompletedSuccessfully || Pending.Answer.Task.Result != "allow") throw new Exception("Approval");
            var request = Guid.NewGuid().ToString();
            Pending = new(request, "Question", "Test?", true, started);
            await Exchange("taskDetail");
            await Exchange("answerQuestion", new()
            {
                ["target"] = new JsonObject { ["conversationID"] = t.Id, ["runID"] = run, ["requestID"] = request,
                    ["questionID"] = request, ["expectedRevision"] = 1 },
                ["answer"] = new JsonObject { ["selectedOptionIDs"] = new JsonArray(), ["freeText"] = "ok" }
            });
            if (!Pending.Answer.Task.IsCompletedSuccessfully || Pending.Answer.Task.Result != "ok") throw new Exception("Question");
            Pending = null;
            await Exchange("stop");
            if (!Stopping) throw new Exception("Stop");
        }
        finally
        {
            cancel.Dispose(); cancel = null; Active = null; Pending = null;
            Db.Put(t);
        }
    }
}
