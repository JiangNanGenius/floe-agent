// SPDX-License-Identifier: MPL-2.0
using System.Text;
using System.Text.Json.Nodes;

namespace Floe.Windows;

internal sealed record QuestionOption(string Id, string Label, string? Detail);
internal sealed record QuestionCard(string Text, QuestionOption[] Options, bool Multiple, bool Notes, int Index, int Count)
{
    internal HashSet<string> Selection { get; } = [];
    internal string Custom = "";

    internal static QuestionCard Parse(JsonObject item, int index, int count)
    {
        static string Required(JsonNode? value, int limit)
        {
            var text = (string?)value;
            if (string.IsNullOrWhiteSpace(text) || Encoding.UTF8.GetByteCount(text) > limit)
                throw new InvalidDataException("Invalid question");
            return text.Trim();
        }
        var text = Required(item["question"], 2048);
        var choices = item["options"]?.AsArray() ?? [];
        if (choices.Count > 8) throw new InvalidDataException("Too many options");
        var options = choices.Select((x, i) => x is JsonObject o ?
            new QuestionOption(o["id"] == null ? $"o{i+1}" : Required(o["id"], 256), Required(o["label"], 800),
                o["detail"] == null ? null : Required(o["detail"], 1600)) :
            new QuestionOption($"o{i+1}", Required(x, 800), null)).ToArray();
        if (options.Any(x => x.Id.Any(char.IsControl)) || options.Select(x => x.Id).Distinct().Count() != options.Length ||
            options.Select(x => x.Label).Distinct().Count() != options.Length)
            throw new InvalidDataException("Invalid question choices");
        var selection = (string?)item["selection"] ?? "single";
        if (selection is not ("single" or "multiple")) throw new InvalidDataException("Invalid selection mode");
        return new(text, options, selection == "multiple", options.Length == 0 || (bool?)item["allowsFreeText"] == true, index, count);
    }

    // Desktop and device answers use the same rules. Never settle a question on an incomplete selection.
    internal static string? Validate(QuestionCard? card, IEnumerable<string> selected, string? custom, string? note)
    {
        custom = custom?.Trim(); note = note?.Trim();
        if (Encoding.UTF8.GetByteCount(custom ?? "") > 8192 || Encoding.UTF8.GetByteCount(note ?? "") > 8192) return null;
        var ids = selected.ToArray();
        if (card == null || card.Options.Length == 0)
            return ids.Length == 0 && string.IsNullOrEmpty(custom) && !string.IsNullOrEmpty(note) ? note : null;
        var labels = card.Options.Where(o => ids.Contains(o.Id)).Select(o => o.Label).ToList();
        if (labels.Count != ids.Length || !card.Notes && !string.IsNullOrEmpty(note)) return null;
        if (!string.IsNullOrEmpty(custom)) labels.Add(custom);
        if (labels.Count == 0 || !card.Multiple && labels.Count != 1) return null;
        if (!string.IsNullOrEmpty(note)) labels.Add(note);
        return string.Join("\n", labels);
    }

    internal static string? DeviceAnswer(QuestionCard? card, JsonNode? data)
    {
        if (data is not JsonObject input || input["selectedOptionIDs"] is not (null or JsonArray)) return null;
        var selected = input["selectedOptionIDs"]?.AsArray() ?? [];
        if (selected.Count > 8) return null;
        return Validate(card, selected.Select(x => (string?)x ?? ""), (string?)input["customText"], (string?)input["freeText"]);
    }
}

internal sealed partial class Runtime
{
    private static JsonObject BuildQuestionSchema()
    {
        var fields = JsonNode.Parse("""
        {"question":{"type":"string"},"options":{"type":"array","maxItems":8,"items":{
          "type":"object","properties":{"id":{"type":"string"},"label":{"type":"string"},"detail":{"type":"string"}},
          "required":["label"],"additionalProperties":false}},
         "selection":{"type":"string","enum":["single","multiple"]},"allowsFreeText":{"type":"boolean","description":"Allow an additional note with choices."}}
        """)!.AsObject();
        fields["questions"] = new JsonObject {
            ["type"]="array", ["minItems"]=1, ["maxItems"]=3,
            ["items"]=new JsonObject { ["type"]="object", ["properties"]=fields.DeepClone(),
                ["required"]=new JsonArray("question"), ["additionalProperties"]=false }
        };
        return new JsonObject { ["name"]="user.ask",
            ["description"]="Ask one question or supply questions for up to three sequential answers. Never request credentials or permissions.",
            ["parameters"]=new JsonObject { ["type"]="object", ["properties"]=fields, ["additionalProperties"]=false } };
    }

    private async Task<string> AskQuestions(JsonObject args, CancellationToken token)
    {
        QuestionCard[] cards;
        if (args["questions"] is JsonArray group)
        {
            if (group.Count is < 1 or > 3 || args.Count != 1) throw new InvalidDataException("Invalid question list");
            cards = group.Select((q, i) => QuestionCard.Parse(q!.AsObject(), i+1, group.Count)).ToArray();
        }
        else cards = [QuestionCard.Parse(args, 1, 1)];
        List<string> answers = [];
        foreach (var card in cards)
        {
            var answer = await Ask(T("需要你的回答", "Question"), card.Text, true, token, card: card)
                ?? throw new InvalidOperationException("User declined");
            answers.Add(answer);
        }
        return answers.Count == 1 ? answers[0] : System.Text.Json.JsonSerializer.Serialize(answers);
    }
}
