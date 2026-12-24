// SPDX-License-Identifier: MPL-2.0
using System.Net.Http.Headers;
using System.Text.Json;

namespace Floe.Windows;

internal sealed partial class Store
{
    // Null means keep the existing key. Empty means remove it. Publish only after SQLite commits.
    internal void CommitModel(Preferences live, ModelProfile? original, ModelProfile? next,
        bool makeDefault, string? keyChange = null)
    {
        string id = (original ?? next ?? throw new InvalidOperationException()).Id;
        int index = live.Models.FindIndex(item => item.Id == id);
        if ((index < 0 ? null : live.Models[index]) != original || (next != null && next.Id != id))
            throw new InvalidOperationException();

        var saved = JsonSerializer.Deserialize<Preferences>(JsonSerializer.Serialize(live))!;
        if (next == null) saved.Models.RemoveAt(index);
        else if (index < 0) saved.Models.Add(next);
        else saved.Models[index] = next;
        if (next != null && makeDefault) saved.Selected = id;
        else if (saved.Current() == null) saved.Selected = saved.Models.FirstOrDefault()?.Id;

        Exec("SAVEPOINT model_settings");
        try
        {
            if (next == null || keyChange != null) SaveKey(id, next == null ? null : keyChange);
            Save(saved);
            Exec("RELEASE model_settings");
        }
        catch
        {
            Exec("ROLLBACK TO model_settings");
            Exec("RELEASE model_settings");
            throw;
        }
        live.Models = saved.Models;
        live.Selected = saved.Selected;
    }
}

internal sealed partial class Workbench
{
    // Same boundary as ModelDiscovery.OpenAIModelListResponse.Item. Malformed or new
    // modalities do not remove models, and the account lookup always sees the raw IDs.
    private static bool OnlyNonTextOutput(JsonElement item)
    {
        if (!item.TryGetProperty("architecture",out var arch) || arch.ValueKind != JsonValueKind.Object ||
            !arch.TryGetProperty("output_modalities",out var outputs) || outputs.ValueKind != JsonValueKind.Array ||
            outputs.GetArrayLength() is < 1 or > 16) return false;
        foreach (var value in outputs.EnumerateArray())
        {
            if (value.ValueKind != JsonValueKind.String || value.GetString() is not { } text ||
                System.Text.Encoding.UTF8.GetByteCount(text)>32 ||
                text.Trim().ToLowerInvariant() is not ("audio" or "speech" or "transcription" or "image" or
                    "video" or "embeddings" or "rerank" or "decisions")) return false;
        }
        return true;
    }

    // Check discovery only. Some compatible services accept chat requests without listing models.
    private async Task<string> CheckModel(HttpClient client, ModelProfile model, string key, CancellationToken token,
        Action<string[],HashSet<string>> receive)
    {
        var endpoint = Endpoint(model.BaseUrl);
        var route = model.Provider == "anthropic" && endpoint.AbsolutePath == "/" ? "v1/models" : "models";
        using var request = new HttpRequestMessage(HttpMethod.Get, new Uri(endpoint, route));
        if (model.Provider == "anthropic")
        {
            request.Headers.Add("anthropic-version", "2023-06-01");
            if (key.Length != 0) request.Headers.Add("x-api-key", key);
        }
        else if (key.Length != 0) request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);

        using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token);
        if (!response.IsSuccessStatusCode)
            return (int)response.StatusCode switch
            {
                401 or 403 => T("访问被拒绝，请核对密钥和权限。", "Access denied. Check your key and permissions."),
                404 or 405 => T("请检查服务地址。若不支持模型列表，可直接保存。", "Check the endpoint. You can save without model listing."),
                429 => T("请求过多，请稍后重试。", "Too many requests. Try again later."),
                >= 300 and < 400 => T("服务要求跳转，请直接填写目标地址。", "Redirect blocked. Enter the final endpoint."),
                var code => T($"服务返回 HTTP {code}，请检查地址或稍后重试。", $"HTTP {code}. Check the endpoint or retry later.")
            };

        const int limit = 2 * 1024 * 1024;
        if (response.Content.Headers.ContentLength > limit)
            return T("模型列表过大，可手动填写并保存。", "Model list too large. Enter the model ID and save.");
        await response.Content.LoadIntoBufferAsync(limit, token);
        using var doc = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(token));
        if (doc.RootElement.ValueKind != JsonValueKind.Object ||
            !doc.RootElement.TryGetProperty("data", out var items) || items.ValueKind != JsonValueKind.Array)
            throw new JsonException();
        var ids = new HashSet<string>(StringComparer.Ordinal);
        var excluded = new HashSet<string>(StringComparer.Ordinal);
        bool found = false;
        foreach (var item in items.EnumerateArray())
        {
            token.ThrowIfCancellationRequested();
            if (item.ValueKind != JsonValueKind.Object || !item.TryGetProperty("id", out var id) ||
                id.ValueKind != JsonValueKind.String || id.GetString() is not { } value) continue;
            if (value == model.Model && value.Length > 0) found = true;
            if (!ModelOption(value,key)) continue;
            if (OnlyNonTextOutput(item))
            {
                if (!ids.Contains(value)) excluded.Add(value);
                continue;
            }
            excluded.Remove(value);
            if (ids.Count < 1024) ids.Add(value);
        }
        receive(ids.ToArray(),excluded);
        if (found) return T("连接成功，列表中有该模型。", "Connected. Model found in the list.");
        if (ids.Count == 0) return T("服务未返回可选模型，可手动填写 ID。", "No models returned. Enter an ID manually.");
        if (model.Model.Length == 0) return T("请选择模型或填写 ID。", "Choose a model or enter an ID.");
        return T("已连接，返回的列表未包含该 ID。核对后仍可保存。",
            "Connected. This ID was not listed. Check the ID or save anyway.");
    }
}
