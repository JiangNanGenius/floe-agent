// SPDX-License-Identifier: MPL-2.0
using System.Net;
using System.Text.Json;
using Floe.Windows;

internal static class ProviderRequestTests
{
    const string Origin = "https://gateway.example.invalid:8443";
    static void Check(bool condition)
    {
        if (!condition) throw new InvalidDataException("Unexpected provider request");
    }

    static void Headers(HttpRequestMessage request, bool anthropic, string key, bool discovery)
    {
        Check(request.Method == (discovery ? HttpMethod.Get : HttpMethod.Post));
        Check(request.Headers.Accept.Single().MediaType == (discovery ? "application/json" : "text/event-stream"));
        Check(request.Headers.Authorization?.ToString() == (!anthropic && key != "" ? "Bearer " + key : null));
        Check(request.Headers.Contains("anthropic-version") == anthropic);
        if (anthropic) Check(request.Headers.GetValues("anthropic-version").Single() == "2023-06-01");
        Check(request.Headers.Contains("x-api-key") == (anthropic && key != ""));
        if (anthropic && key != "") Check(request.Headers.GetValues("x-api-key").Single() == key);
    }

    sealed class Reply(string path, string protocol, string key, HttpStatusCode status, string stream) : HttpMessageHandler
    {
        internal int Count;
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            Check(++Count == 1 && request.RequestUri?.AbsoluteUri == Origin + path);
            Headers(request, protocol == "anthropic", key, false);
            Check(request.Headers.CacheControl?.NoStore == true && request.Content?.Headers.ContentType?.MediaType == "application/json");
            using var json = JsonDocument.Parse(await request.Content!.ReadAsByteArrayAsync(token));
            var body = json.RootElement;
            Check(body.GetProperty("stream").GetBoolean() && !body.TryGetProperty("tools", out _));
            Check(body.GetProperty("model").GetString() == "qa-text");
            if (protocol == "anthropic") Check(body.GetProperty("max_tokens").GetInt32() == 4096);
            else Check(!body.GetProperty("store").GetBoolean() && !body.TryGetProperty("max_tokens", out _));
            Check(!body.TryGetProperty("stream_options", out _));
            var message = body.GetProperty(protocol == "responses" ? "input" : "messages").EnumerateArray().Single();
            Check(message.GetProperty("role").GetString() == "user" && message.GetProperty("content").GetString() == "Reply with OK.");
            return new HttpResponseMessage(status) { Content = new StringContent(stream) };
        }
    }

    internal static async Task Verify()
    {
        const string chat = "data: {\"choices\":[{\"delta\":{\"content\":\"好\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
        const string messages = "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"好\"}}\n\ndata: {\"type\":\"message_stop\"}\n\n";
        const string responses = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"好\"}\n\ndata: {\"type\":\"response.completed\"}\n\n";
        foreach (var (protocol, root, list, send, stream) in new[]
        {
            ("anthropic", "", "/v1/models", "/v1/messages", messages),
            ("anthropic", "/team", "/team/v1/models", "/team/v1/messages", messages),
            ("anthropic", "/team/v1/", "/team/v1/models", "/team/v1/messages", messages),
            ("anthropic", "/tenant%2Fname/v1", "/tenant%2Fname/v1/models", "/tenant%2Fname/v1/messages", messages),
            ("anthropic", "/v10", "/v10/v1/models", "/v10/v1/messages", messages),
            ("chat", "/proxy/v1", "/proxy/v1/models", "/proxy/v1/chat/completions", chat),
            ("responses", "/proxy/v1/", "/proxy/v1/models", "/proxy/v1/responses", responses)
        })
        foreach (var key in new[] { "", "synthetic" })
        {
            var profile = new ModelProfile("qa", "qa", Origin + root, "qa-text", protocol, true, true);
            using var discovery = ProviderRequests.Create(ProviderRequests.Endpoint(profile.BaseUrl), protocol, key, true);
            Check(discovery.RequestUri?.AbsoluteUri == Origin + list && discovery.Content == null);
            Headers(discovery, protocol == "anthropic", key, true);
            var handler = new Reply(send, protocol, key, HttpStatusCode.OK, stream);
            using var client = new HttpClient(handler);
            await TemporaryChatProvider.TestModel(client, profile, key, CancellationToken.None);
            Check(handler.Count == 1);
        }
        Console.WriteLine("PASS 14 list and stream pairs");

        foreach (var value in new[] { "http://gateway.example.invalid", "http://qa-gateway.local:1234/v1",
            "https://user@gateway.example.invalid", Origin + "?query", Origin + "#fragment" })
        {
            try { ProviderRequests.Endpoint(value); throw new InvalidOperationException(); }
            catch (InvalidDataException) { }
        }
        Check(ProviderRequests.Endpoint("http://127.0.0.1:1234/v1").IsLoopback);
        Console.WriteLine("PASS 6 endpoint guards");

        var model = new ModelProfile("qa", "qa", Origin, "qa-text", "chat");
        foreach (var status in new[] { HttpStatusCode.Forbidden, HttpStatusCode.Redirect, HttpStatusCode.OK })
        {
            var handler = new Reply("/chat/completions", "chat", "", status,
                "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n");
            using var client = new HttpClient(handler);
            try { await TemporaryChatProvider.TestModel(client, model, "", CancellationToken.None); throw new InvalidOperationException(); }
            catch (HttpRequestException e) when (status != HttpStatusCode.OK && e.StatusCode == status) { }
            catch (InvalidDataException) when (status == HttpStatusCode.OK) { }
            Check(handler.Count == 1);
        }
        var never = new Reply("", "chat", "", HttpStatusCode.OK, "");
        var incomplete = new Reply("/chat/completions", "chat", "", HttpStatusCode.OK,
            "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"},\"finish_reason\":null}]}\n\ndata: [DONE]\n\n");
        using var early = new HttpClient(incomplete);
        try { await TemporaryChatProvider.TestModel(early, model, "", CancellationToken.None); throw new InvalidOperationException(); }
        catch (InvalidDataException) { }
        Check(incomplete.Count == 1);
        using var cancelled = new HttpClient(never);
        try { await TemporaryChatProvider.TestModel(cancelled, model, "", new CancellationToken(true)); throw new InvalidOperationException(); }
        catch (OperationCanceledException) { }
        Check(never.Count == 0);
        Console.WriteLine("PASS denial, redirect, incomplete stream, cancellation");
    }
}
