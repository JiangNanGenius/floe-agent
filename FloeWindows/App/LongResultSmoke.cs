// SPDX-License-Identifier: MPL-2.0
using System.Reflection;
using System.Text.Json.Nodes;
using Floe.Windows.Host;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckLongResults(int port)
    {
        if (!Program.Smoke || app.Active != null || app.Link != null || db.Threads().Count != 0)
            throw new InvalidOperationException("Expected empty isolated smoke profile");
        string folder = Path.Combine(db.DirectoryPath, "long-fixture");
        if (Directory.Exists(folder)) throw new InvalidDataException();
        Directory.CreateDirectory(folder);
        using (var file = File.Open(Path.Combine(folder, "qa.txt"), FileMode.CreateNew, FileAccess.Write))
            file.Write(System.Text.Encoding.UTF8.GetBytes(new string('A', 65535) + "🌊第二页"));
        var model = new ModelProfile("qa-long", "QA", $"http://127.0.0.1:{port}/v1", "fixture-long", "chat");
        var prior = prefs.Selected;
        prefs.Models.Add(model);
        prefs.Selected = model.Id;
        try
        {
            foreach (string sample in new[] { "head", "middle", "tail", "gap", "other", "file" })
            {
                var task = db.New(sample, folder, "agent");
                await app.Run(task, new Message("user", sample));
                var finished = db.Threads().Single(t => t.Id == task.Id);
                var history = db.History(task.Id);
                if (app.Active != null || finished.Outcome != "completed" ||
                    db.Steps(finished, null, false).Single().State != "completed" ||
                    history.Count(m => m.Role == "assistant") != 1 ||
                    history.Last().Content != "ok-" + sample ||
                    history.Any(m => m.Content.Contains("中段唯一") || m.Content.Contains("末尾唯一") ||
                        m.Content.Contains("ref=tr_") || m.Content.Contains("stdoutTruncated=")))
                    throw new InvalidDataException("Long result run " + sample);
                File.AppendAllText(Path.Combine(db.DirectoryPath, "long-passed"), sample + " " + task.Id + "\n");
                db.Delete(task.Id);
            }
        }
        finally { prefs.Models.Remove(model); prefs.Selected = prior; }
    }
}

internal sealed partial class Runtime
{
    // Only the isolated smoke model invokes this. Restrict the existing catalog,
    // never add a capability. Seed a completed memory job without starting work.
    private void PrepareLongFixture(ToolHost host, JsonArray tools, string root, string sample)
    {
        if (!Program.Smoke || Link != null || root != Path.Combine(Db.DirectoryPath, "long-fixture") ||
            sample is not ("head" or "middle" or "tail" or "gap" or "other" or "file"))
            throw new InvalidDataException();
        var name = sample == "file" ? "workspace.readFile" : "jobs.result";
        var only = tools.Single(x => (string?)x!["name"] == name)!.DeepClone();
        tools.Clear();
        tools.Add(only);
        if (sample == "file") return;
        var job = BackgroundJob.ForWorkload("synthetic", new CancellationTokenSource(),
            sample == "gap" ? 98304 : 1048576, "fixture");
        const BindingFlags flags = BindingFlags.Instance | BindingFlags.NonPublic;
        var capture = (BoundedCapture)typeof(BackgroundJob).GetProperty("Capture", flags)!.GetValue(job)!;
        var raw = "头部足够\nstdoutBytes=1 stderrBytes=0 stdoutTruncated=true stderrTruncated=false\n" +
            "{\"stdoutTruncated\":false,\"timedOut\":true}\n" + new string('甲', 30000) +
            "中段唯一" + new string('乙', 30000) + "末尾唯一" + new string('丙', 3000);
        if (!capture.Append("stdout", raw)) throw new InvalidDataException();
        typeof(BackgroundJob).GetMethod("MarkCompleted", flags)!.Invoke(job, null);
        var actual = capture.Read();
        if (actual.StdoutBytes != System.Text.Encoding.UTF8.GetByteCount(raw) ||
            actual.StdoutTruncated != (sample == "gap") || !actual.Stdout.Contains("中段唯一") ||
            actual.Stdout.Contains("末尾唯一") == (sample == "gap")) throw new InvalidDataException();
        ((BackgroundJobRegistry)typeof(ToolHost).GetField("_jobs", flags)!.GetValue(host)!).Add(job);
    }
}
