// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Host;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Floe.Windows;

// The regular Swift engine opens EngineHistory for every start. This text transport shares
// ModelProfile and the public WebTools policy, without a workspace, engine DB or activity sink.
internal sealed class TemporaryChatProvider(HttpClient client, ModelProfile model, Uri endpoint, string search)
{
    private const int MaxBytes = 4 * 1024 * 1024;
    private const int MaxText = 256 * 1024;
    private readonly bool anthropic = model.Provider == "anthropic";
    private readonly bool responses = model.Provider == "responses";

    // Explicit Settings action only. No history, attachments, tools, or automatic
    // follow-up. The caller shows the outcome, never the returned text.
    internal static async Task TestModel(HttpClient client, ModelProfile model, string key, CancellationToken token)
    {
        var provider = new TemporaryChatProvider(client, model with { Tools = false, Vision = false },
            ProviderRequests.Endpoint(model.BaseUrl), "");
        await provider.Reply(key, [], "Reply with OK.", _ => { }, token);
    }

    private IEnumerable<object> Definitions()
    {
        if (!model.Tools) yield break;
        foreach (string name in new[] { "web_fetch", "web_search" })
        {
            if (name == "web_search" && !SearchAvailable) continue;
            string field = name == "web_fetch" ? "url" : "query";
            string description = name == "web_fetch" ? "Read a public HTTPS page." : "Search the public web.";
            var schema = new { type = "object", properties = new Dictionary<string,object> { [field] = new { type = "string" } },
                required = new[] { field }, additionalProperties = false };
            var function = new { name, description, parameters = schema };
            if (anthropic) yield return new { name, description, input_schema = schema };
            else if (responses) yield return new { type = "function", name, description, parameters = schema };
            else yield return new { type = "function", function };
        }
    }

    private bool SearchAvailable => Uri.TryCreate(search, UriKind.Absolute, out var url) &&
        url.Scheme == "https" && url.UserInfo == "" && url.Query == "" && url.Fragment == "";

    internal async Task<string> ReadPublic(string name, JsonObject args, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        // Rebuild every argument. Never forward localNetwork, endpoint or other model-controlled overrides.
        if (!model.Tools || args.Count != 1) throw new InvalidDataException();
        var web = new WebTools(_ => { }, new BackgroundJobRegistry());
        if (name == "web_fetch" && args["url"]?.GetValue<string>() is { Length: > 0 and <= 4096 } raw &&
            Uri.TryCreate(raw, UriKind.Absolute, out var address) && address.Scheme == "https" && address.UserInfo.Length == 0)
            return await web.FetchAsync(new JsonArgs(new() { ["url"] = raw, ["localNetwork"] = false,
                ["maxCharacters"] = 12000 }), token, allowContinuation: false);
        if (name == "web_search" && SearchAvailable && args["query"]?.GetValue<string>() is { Length: > 0 and <= 1024 } query)
            return await web.SearchAsync(new JsonArgs(new() { ["query"] = query, ["endpoint"] = search }), token);
        throw new InvalidDataException();
    }

    private HttpRequestMessage Request(List<object> messages, string key)
    {
        var body = new Dictionary<string,object> { ["model"] = model.Model, ["stream"] = true,
            [responses ? "input" : "messages"] = messages };
        if (anthropic) body["max_tokens"] = 4096;
        else body["store"] = false;
        if (model.MaxOutputTokens > 0)
            body[responses ? "max_output_tokens" : !anthropic && endpoint.Host == "api.openai.com"
                ? "max_completion_tokens" : "max_tokens"] = model.MaxOutputTokens;
        if (model.Tools) body["tools"] = Definitions().ToArray();
        var payload = JsonSerializer.SerializeToUtf8Bytes(body);
        if (payload.Length > MaxBytes) throw new InvalidDataException();
        var request = ProviderRequests.Create(endpoint, model.Provider, key, discovery: false);
        request.Content = new ByteArrayContent(payload);
        request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
        request.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        return request;
    }

    private sealed class Call
    {
        internal string Id = "", Name = "", Arguments = "";
    }

    private static async IAsyncEnumerable<string> Frames(Stream stream,
        [System.Runtime.CompilerServices.EnumeratorCancellation] CancellationToken token)
    {
        using var reader = new StreamReader(stream, new UTF8Encoding(false, true));
        var buffer = new char[4096];
        var line = new StringBuilder();
        var data = new StringBuilder();
        int count, total = 0;
        while ((count = await reader.ReadAsync(buffer, token)) > 0)
        {
            token.ThrowIfCancellationRequested();
            if ((total += count) > MaxBytes) throw new InvalidDataException();
            for (int i = 0; i < count; i++)
            {
                if (buffer[i] != '\n') { line.Append(buffer[i]); continue; }
                var value = line.ToString().TrimEnd('\r');
                line.Clear();
                if (value.StartsWith("data:", StringComparison.Ordinal))
                    data.AppendLine(value[5..].TrimStart());
                else if (value.Length == 0 && data.Length != 0)
                {
                    yield return data.ToString().Trim();
                    data.Clear();
                }
            }
        }
        if (data.Length > 0) yield return data.ToString().Trim();
    }

    private async Task<(string Text, Call[] Calls)> StreamReply(Stream stream, Action<string> progress, CancellationToken token)
    {
        var text = new StringBuilder();
        var calls = new SortedDictionary<int,Call>();
        Call At(int index)
        {
            if (index < 0 || index > 127) throw new InvalidDataException();
            if (!calls.TryGetValue(index, out var call)) calls[index] = call = new();
            if (calls.Count > 4) throw new InvalidDataException();
            return call;
        }
        bool done = false;
        long painted = 0;
        await foreach (var data in Frames(stream, token))
        {
            token.ThrowIfCancellationRequested();
            // A transport sentinel alone cannot settle a partial answer.
            // Each protocol must supply its own completion event first.
            if (data == "[DONE]") break;
            var e = JsonNode.Parse(data)!.AsObject();
            string? type = (string?)e["type"];
            if (e["error"] != null || type is "error" or "response.failed" or "response.incomplete")
                throw new InvalidDataException();
            string? delta = null;
            if (anthropic)
            {
                if (type == "content_block_start" && (string?)e["content_block"]?["type"] == "tool_use")
                {
                    var block = e["content_block"]!;
                    var call = At((int)e["index"]!);
                    call.Id = (string)block["id"]!;
                    call.Name = (string)block["name"]!;
                    if (block["input"] is JsonObject args && args.Count != 0) call.Arguments = args.ToJsonString();
                }
                if (type == "content_block_delta")
                {
                    delta = (string?)e["delta"]?["text"];
                    if (e["delta"]?["partial_json"] != null)
                        At((int)e["index"]!).Arguments += (string?)e["delta"]?["partial_json"];
                }
                if (type == "message_delta" && (string?)e["delta"]?["stop_reason"] is "max_tokens" or "refusal")
                    throw new InvalidDataException();
                if (type == "message_stop") done = true;
            }
            else if (responses)
            {
                if (type == "response.output_text.delta") delta = (string?)e["delta"];
                if (type == "response.output_item.done" && (string?)e["item"]?["type"] == "function_call")
                {
                    var item = e["item"]!;
                    var call = At((int)e["output_index"]!);
                    call.Id = (string)item["call_id"]!;
                    call.Name = (string)item["name"]!;
                    call.Arguments = (string)item["arguments"]!;
                }
                if (type == "response.completed") done = true;
            }
            else if (e["choices"] is JsonArray { Count: > 0 } choices)
            {
                var choice = choices[0]!;
                var patch = choice["delta"];
                delta = (string?)patch?["content"];
                if (patch?["tool_calls"] is JsonArray tools)
                    foreach (var tool in tools)
                    {
                        var call = At((int?)tool!["index"] ?? 0);
                        call.Id += (string?)tool["id"];
                        call.Name += (string?)tool["function"]?["name"];
                        call.Arguments += (string?)tool["function"]?["arguments"];
                    }
                if ((string?)choice["finish_reason"] is "stop" or "tool_calls") done = true;
                else if (choice["finish_reason"] != null) throw new InvalidDataException();
            }
            if (calls.Values.Any(c => c.Name.Length > 64 || c.Id.Length > 512 || c.Arguments.Length > 8192))
                throw new InvalidDataException();
            if (!string.IsNullOrEmpty(delta))
            {
                text.Append(delta);
                if (text.Length > MaxText) throw new InvalidDataException();
                if (painted == 0 || Environment.TickCount64 - painted >= 50) { progress(text.ToString()); painted = Environment.TickCount64; }
            }
            if (done) break;
        }
        if (!done || (calls.Count == 0 && string.IsNullOrWhiteSpace(text.ToString()))) throw new InvalidDataException();
        return (text.ToString(), calls.Values.ToArray());
    }

    internal async Task<string> Reply(string key, IReadOnlyList<Message> history, string prompt,
        Action<string> progress, CancellationToken token)
    {
        var messages = new List<object>();
        foreach (var message in history)
            messages.Add(new { role = message.Role, content = message.Content });
        messages.Add(new { role = "user", content = prompt });
        var seen = new HashSet<string>();
        for (int turn = 0; turn < 5; turn++)
        {
            token.ThrowIfCancellationRequested();
            using var request = Request(messages, key);
            using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token);
            response.EnsureSuccessStatusCode();
            await using var stream = await response.Content.ReadAsStreamAsync(token);
            var (text, calls) = await StreamReply(stream, progress, token);
            token.ThrowIfCancellationRequested();
            if (calls.Length == 0) return text;
            if (!model.Tools || turn == 4 || calls.Length + seen.Count > 6) throw new InvalidDataException();
            var inputs = new List<JsonObject>();
            foreach (var call in calls)
            {
                if (string.IsNullOrWhiteSpace(call.Id) || !seen.Add(call.Id) || call.Name is not ("web_search" or "web_fetch") ||
                    call.Arguments.Length > 8192) throw new InvalidDataException();
                inputs.Add(JsonNode.Parse(call.Arguments)!.AsObject());
            }
            var results = new List<string>();
            for (int i = 0; i < calls.Length; i++)
            {
                token.ThrowIfCancellationRequested();
                var value = await ReadPublic(calls[i].Name, inputs[i], token);
                if (value.Length > 16000)
                {
                    const string notice = "\n[Partial temporary response. Remaining text unavailable. Do not retry automatically.]";
                    int end = 16000 - notice.Length;
                    if (char.IsLowSurrogate(value[end])) end--;
                    value = value[..end] + notice;
                }
                results.Add(value);
            }
            if (anthropic)
            {
                messages.Add(new { role = "assistant", content = calls.Select((c,i) =>
                    new { type = "tool_use", id = c.Id, name = c.Name, input = inputs[i] }).ToArray() });
                messages.Add(new { role = "user", content = calls.Select((c,i) =>
                    new { type = "tool_result", tool_use_id = c.Id, content = results[i] }).ToArray() });
            }
            else if (responses)
            {
                foreach (var c in calls)
                    messages.Add(new { type = "function_call", call_id = c.Id, name = c.Name, arguments = c.Arguments });
                for (int i = 0; i < calls.Length; i++)
                    messages.Add(new { type = "function_call_output", call_id = calls[i].Id, output = results[i] });
            }
            else
            {
                messages.Add(new { role = "assistant", content = text, tool_calls = calls.Select(c =>
                    new { id = c.Id, type = "function", function = new { name = c.Name, arguments = c.Arguments } }).ToArray() });
                for (int i = 0; i < calls.Length; i++)
                    messages.Add(new { role = "tool", tool_call_id = calls[i].Id, content = results[i] });
            }
        }
        throw new InvalidDataException();
    }
}
