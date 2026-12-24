// SPDX-License-Identifier: MPL-2.0
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private sealed record ProviderChoice(string Name, string Address, int Api, string[] Models);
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
            foreach (var entry in root.GetProperty("providers").EnumerateArray())
            {
                if (entry.GetProperty("availability").GetString() != "available") continue;
                var api = (entry.GetProperty("defaultProtocol").GetString(), entry.GetProperty("authStyle").GetString()) switch
                {
                    ("openai-chat-completions", "bearer") => 0,
                    ("openai-responses", "bearer") => 1,
                    ("anthropic-messages", "apiKeyHeader") => 2,
                    _ => -1
                };
                if (api < 0 || entry.GetProperty("name").GetString() is not { Length: > 0 } name ||
                    entry.GetProperty("baseURL").GetString() is not { } address ||
                    Endpoint(address).Scheme != Uri.UriSchemeHttps) continue;

                entry.TryGetProperty("modelMetadata", out var metadata);
                bool HasText(string id) => metadata.ValueKind == JsonValueKind.Object &&
                    metadata.TryGetProperty(id, out var spec) &&
                    (!spec.TryGetProperty("input", out var inputs) || inputs.EnumerateArray().Any(x => x.GetString() == "text")) &&
                    spec.TryGetProperty("output", out var outputs) && outputs.GetArrayLength() == 1 &&
                    outputs[0].GetString() == "text";
                var ids = entry.GetProperty("models").EnumerateArray().Select(x => x.GetString())
                    .OfType<string>().Where(id => ModelOption(id, "") && HasText(id)).Distinct().ToArray();
                list.Add(new(name, address.TrimEnd('/'), api, ids));
            }
            return list.ToArray();
        }
        catch (Exception ex) when (ex is JsonException or InvalidOperationException or KeyNotFoundException
            or FormatException or IOException or InvalidDataException or ArgumentException) { return []; }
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
