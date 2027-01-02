// SPDX-License-Identifier: MPL-2.0
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private sealed record ProviderChoice(string Id, string Name, string Address, string Host, int Api, string[] Models, string Terms, Dictionary<string,int> ContextWindows);
    private static readonly Lazy<ProviderChoice[]> ProviderChoices = new(() =>
    {
        using var stream = typeof(Workbench).Assembly.GetManifestResourceStream("Floe.ProviderCatalog.json");
        return ReadProviders(stream);
    });

    // Read only the shipped catalog. A missing or newer schema must leave custom endpoints usable.
    private static ProviderChoice[] ReadProviders(Stream? source)
    {
        if (source == null) return [];
        try
        {
            using var json = JsonDocument.Parse(source);
            var root = json.RootElement;
            if (root.GetProperty("schemaVersion").GetInt32() != 1) return [];
            var list = new List<ProviderChoice>();
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var entry in root.GetProperty("providers").EnumerateArray())
            {
                try
                {
                    if (ReadProvider(entry) is { } provider && seen.Add(provider.Id)) list.Add(provider);
                }
                catch (Exception e) when (e is JsonException or InvalidOperationException or KeyNotFoundException
                    or FormatException or InvalidDataException or ArgumentException)
                {
                    // A broken entry must not evict the other independently usable templates.
                }
            }
            return list.ToArray();
        }
        catch (Exception ex) when (ex is JsonException or InvalidOperationException or KeyNotFoundException
            or FormatException or IOException or InvalidDataException or ArgumentException) { return []; }
    }

    private static ProviderChoice? ReadProvider(JsonElement entry)
    {
        if (entry.GetProperty("availability").GetString() != "available") return null;
        int api = (entry.GetProperty("defaultProtocol").GetString(),entry.GetProperty("authStyle").GetString()) switch
        {
            ("openai-chat-completions", "bearer") => 0,
            ("openai-responses", "bearer") => 1,
            ("anthropic-messages", "apiKeyHeader") => 2,
            _ => -1
        };
        static bool Label(string? value) => !string.IsNullOrWhiteSpace(value) && value.Length <= 256 &&
            value.Trim() == value && !value.Any(c => char.IsControl(c) ||
                char.GetUnicodeCategory(c) == System.Globalization.UnicodeCategory.Format);
        if (api < 0 || entry.GetProperty("name").GetString() is not { } name || !Label(name) ||
            entry.GetProperty("presetID").GetString() is not { } id || !Label(id) ||
            entry.GetProperty("baseURL").GetString() is not { } address) return null;
        var endpoint = Endpoint(address);
        if (endpoint.Scheme != Uri.UriSchemeHttps) return null;

        var terms = new List<string> { name, id, endpoint.Host };
        foreach (var field in new[] { "aliases", "upstreamID", "upstreamIDs", "domains" })
        {
            if (!entry.TryGetProperty(field,out var values)) continue;
            if (values.ValueKind == JsonValueKind.Array)
            {
                foreach (var label in values.EnumerateArray())
                    if (label.ValueKind == JsonValueKind.String && Label(label.GetString())) terms.Add(label.GetString()!);
            }
            else if (values.ValueKind == JsonValueKind.String && Label(values.GetString())) terms.Add(values.GetString()!);
        }

        entry.TryGetProperty("modelMetadata",out var metadata);
        bool HasText(string model) => metadata.ValueKind == JsonValueKind.Object &&
            metadata.TryGetProperty(model,out var spec) && spec.ValueKind == JsonValueKind.Object &&
            (!spec.TryGetProperty("input",out var inputs) || inputs.ValueKind == JsonValueKind.Array &&
                inputs.EnumerateArray().Any(x => x.ValueKind == JsonValueKind.String && x.GetString() == "text")) &&
            spec.TryGetProperty("output",out var outputs) && outputs.ValueKind == JsonValueKind.Array &&
            outputs.GetArrayLength() == 1 && outputs[0].ValueKind == JsonValueKind.String && outputs[0].GetString() == "text";
        var ids = entry.GetProperty("models").EnumerateArray().Where(m => m.ValueKind == JsonValueKind.String)
            .Select(m => m.GetString()!).Where(m => ModelOption(m,"") && HasText(m)).Distinct().ToArray();
        var windows = new Dictionary<string,int>(StringComparer.Ordinal);
        foreach (var model in ids)
            if (metadata.GetProperty(model).TryGetProperty("contextTokens",out var limit) &&
                limit.ValueKind == JsonValueKind.Number && limit.TryGetInt32(out var window) && window > 0)
                windows[model] = Math.Min(window, 10_000_000);
        return new(id,name,address.TrimEnd('/'),endpoint.Host,api,ids,string.Join(" ",terms),windows);
    }

    // Some embedding and reranking entries declare text input AND output. Filter
    // clearly specialised families from suggestions only, never saved/manual IDs.
    private static readonly Regex NonDialogModel = new(
        @"(?:^|[-_./:])(?:embed(?:dings?)?|re[-_]?rank(?:er|ing)?|bge|e5|tts|asr|stt|whisper|realtime|transcrib(?:e|ing)|transcription|moderation|prompt-guard|safeguard|paddleocr|ocr|(?:chat)?gpt-image|image-generation|nano-banana|dall-e|imagen|seedream|seedance|sora)(?:$|[-_./:])",
        RegexOptions.CultureInvariant | RegexOptions.IgnoreCase | RegexOptions.NonBacktracking);

    private static bool ModelOption(string id, string key) =>
        id.Length is > 0 and <= 256 && id.Trim() == id &&
        !id.Any(c => char.IsControl(c) || char.GetUnicodeCategory(c) == System.Globalization.UnicodeCategory.Format) &&
        (key.Length == 0 || !id.Contains(key, StringComparison.Ordinal)) && !SensitiveTaskText(id) && !NonDialogModel.IsMatch(id);

    private HttpClient DiscoveryClient()
    {
#if DEBUG
        if (Program.Smoke) return new HttpClient(discoveryFixture ?? throw new InvalidOperationException(), false);
#endif
        return new HttpClient(new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false });
    }
}
