// SPDX-License-Identifier: MPL-2.0
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace Floe.Windows;

internal sealed partial class Runtime
{
    static readonly JsonArray PlanningTools = JsonNode.Parse("""
    [
      {"name":"checklist.readPlan","description":"Read the latest checklist for this conversation.",
       "parameters":{"type":"object","properties":{},"additionalProperties":false}},
      {"name":"checklist.updatePlan","description":"Track substantial tasks. Retain unfinished steps, use stable ASCII ids, provide evidence for completion, mark at most one in progress.",
       "parameters":{"type":"object","properties":{"expectedRevision":{"type":"integer","minimum":0},"title":{"type":"string","maxLength":160},"steps":{"type":"array","minItems":1,"maxItems":64,"items":{"type":"object","properties":{"id":{"type":"string","maxLength":80},"title":{"type":"string","maxLength":240},"status":{"type":"string","enum":["pending","inProgress","completed","blocked","cancelled"]},"evidence":{"type":"array","maxItems":4,"items":{"type":"string","maxLength":512}}},"required":["id","title","status","evidence"],"additionalProperties":false}}},"required":["title","steps"],"additionalProperties":false}},
      {"name":"plan.submit","description":"Present the proposed implementation plan for review, without changing the workspace.",
       "parameters":{"type":"object","properties":{"plan":{"type":"string","maxLength":32000}},"required":["plan"],"additionalProperties":false}}
    ]
    """)!.AsArray();

    internal string Plan(string owner, string name, JsonObject args, long? planStamp = null)
    {
        if (name == "plan.submit")
        {
            var plan = (string)args["plan"]!;
            if (string.IsNullOrWhiteSpace(plan) || plan.Length > 32000) throw new InvalidDataException("Invalid proposal");
            Db.SaveProposal(owner, plan, Active?.Run, planStamp);
            return "Plan submitted for review. Do not execute until the user switches to Agent.";
        }
        var last = Db.History(owner).LastOrDefault(m => m.Role == "checklist");
        var before = last == null ? null : JsonNode.Parse(last.Content);
        if (name == "checklist.readPlan") return last?.Content ?? """{"revision":0,"steps":[]}""";
        int revision = (int?)before?["revision"] ?? 0;
        if (args["expectedRevision"] != null && (int)args["expectedRevision"]! != revision)
            throw new InvalidOperationException("Checklist changed. Read it again.");
        var steps = args["steps"]!.AsArray();
        var title = (string)args["title"]!;
        if (steps.Count is < 1 or > 64 || title.Length is < 1 or > 160) throw new InvalidDataException("Invalid checklist");
        var ids = new HashSet<string>();
        int active = 0;
        foreach (var entry in steps)
        {
            var id = (string)entry!["id"]!;
            var state = (string)entry["status"]!;
            var evidence = entry["evidence"]!.AsArray();
            if (!Regex.IsMatch(id, @"\A[a-zA-Z0-9_.-]{1,80}\z") || !ids.Add(id) ||
               ((string)entry["title"]!).Length is < 1 or > 240 ||
               state is not ("pending" or "inProgress" or "completed" or "blocked" or "cancelled") ||
               state == "inProgress" && ++active > 1 || evidence.Count > 4 || evidence.Any(e => ((string)e!).Length > 512))
                throw new InvalidDataException("Invalid checklist step");
        }
        if (before?["steps"] is JsonArray previous && previous.Any(step =>
            (string?)step!["status"] is not ("completed" or "cancelled") && !ids.Contains((string)step["id"]!)))
            throw new InvalidOperationException("Retain or cancel unfinished steps.");
        var result = new JsonObject { ["title"] = title, ["revision"] = revision + 1, ["steps"] = steps.DeepClone() }.ToJsonString();
        Db.Append(owner, new("checklist", result));
        Activity(title + " · " + string.Join(" · ", steps.Select(s => (string?)s!["title"])));
        return result;
    }
}
