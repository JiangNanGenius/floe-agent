// SPDX-License-Identifier: MPL-2.0
using System.Net.Http.Headers;

namespace Floe.Windows;

internal static class ProviderRequests
{
    internal static Uri Endpoint(string raw)
    {
        var uri = new Uri(raw.TrimEnd('/') + "/", UriKind.Absolute);
        if (uri.UserInfo != "" || uri.Query != "" || uri.Fragment != "" || uri.Scheme != "https" && !(uri.Scheme == "http" && uri.IsLoopback))
            throw new InvalidDataException("Use HTTPS or localhost.");
        return uri;
    }

    // Both callers use the validated directory URL. Keep the gateway prefix, including
    // escaped separators. Only Anthropic has a version segment owned by the adapter.
    internal static HttpRequestMessage Create(Uri endpoint, string provider, string key, bool discovery)
    {
        var path = provider switch
        {
            "chat" => discovery ? "models" : "chat/completions",
            "responses" => discovery ? "models" : "responses",
            "anthropic" => (endpoint.AbsolutePath.EndsWith("/v1/", StringComparison.Ordinal) ? "" : "v1/") +
                (discovery ? "models" : "messages"),
            _ => throw new InvalidDataException()
        };
        var request = new HttpRequestMessage(discovery ? HttpMethod.Get : HttpMethod.Post, new Uri(endpoint, path));
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue(discovery ? "application/json" : "text/event-stream"));
        if (provider == "anthropic")
        {
            request.Headers.Add("anthropic-version", "2023-06-01");
            if (key.Length != 0) request.Headers.Add("x-api-key", key);
        }
        else if (key.Length != 0) request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
        return request;
    }
}
