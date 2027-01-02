// SPDX-License-Identifier: MPL-2.0
using System.Text.Json;

namespace Floe.Windows;

internal sealed partial class Store
{
    // Null means keep the existing key. Empty means remove it. Publish only after SQLite commits.
    internal void CommitModel(Preferences live, ModelProfile? original, ModelProfile? next,
        bool makeDefault, string? keyChange = null, string[]? additional = null, bool saveEffort = false,
        string? effort = null, Func<string,int>? contextFor = null)
    {
        string id = (original ?? next ?? throw new InvalidOperationException()).Id;
        int index = live.Models.FindIndex(item => item.Id == id);
        if ((index < 0 ? null : live.Models[index]) != original || (next != null && next.Id != id))
            throw new InvalidOperationException();

        var saved = JsonSerializer.Deserialize<Preferences>(JsonSerializer.Serialize(live))!;
        if (next == null) saved.Models.RemoveAt(index);
        else if (index < 0) saved.Models.Add(next);
        else saved.Models[index] = next;
        var added = new List<ModelProfile>();
        if (next != null && additional is { Length: > 0 })
        {
            foreach (var remote in additional.Distinct(StringComparer.Ordinal))
            {
                if (remote == next.Model) continue;
                var profile = next with { Id = Guid.NewGuid().ToString(), Model = remote,
                    ContextTokens = contextFor?.Invoke(remote) ?? next.ContextTokens,
                    Name = next.Name == next.Model ? remote : next.Name + " · " + remote };
                saved.Models.Add(profile);
                added.Add(profile);
            }
        }
        if (saved.ApprovalModel == id && (next == null || !next.Enabled || original?.BaseUrl != next.BaseUrl ||
            original.Provider != next.Provider || original.Model != next.Model)) saved.ApprovalModel = null;
        if (next is { Primary: true } && makeDefault) saved.Selected = id;
        else if (saved.Selected == id && saved.Current() == null)
            saved.Selected = next == null ? saved.Models.FirstOrDefault(m=>m.Primary)?.Id : null;

        Exec("SAVEPOINT model_settings");
        try
        {
            if (next == null || keyChange != null) SaveKey(id, next == null ? null : keyChange);
            if (added.Count > 0)
            {
                // Each new profile uses its own DPAPI entropy. Reuse a saved key only
                // for the same endpoint and authentication type as the edited record.
                if (keyChange == null && original != null &&
                    (original.BaseUrl != next!.BaseUrl || original.Provider != next.Provider) && HasKey(id))
                    throw new InvalidOperationException();
                string? key = keyChange ?? (original == null ? null : Key(id));
                foreach (var profile in added) SaveKey(profile.Id,key);
            }
            if (original != null && (next == null || EffortBinding.ModelKey(original) != EffortBinding.ModelKey(next)))
                ChooseEffort(null,"agent",EffortBinding.ModelKey(original),null);
            if (next != null && saveEffort)
            {
                foreach (var profile in added.Prepend(next))
                {
                    if (profile.ContextTokens <= 0 || profile.MaxOutputTokens < 0 || profile.MaxOutputTokens > profile.ContextTokens)
                        throw new InvalidOperationException();
                    ChooseEffort(null,"agent",EffortBinding.ModelKey(profile),effort);
                }
            }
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
        live.ApprovalModel = saved.ApprovalModel;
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
        using var request = ProviderRequests.Create(endpoint, model.Provider, key, discovery: true);

        using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token);
        if (!response.IsSuccessStatusCode)
            return (int)response.StatusCode switch
            {
                401 or 403 => T("无权获取模型列表。请核对密钥，或手填 ID 测试模型调用。",
                    "Model list access denied. Check the key or enter an ID to test the model."),
                404 or 405 => T("模型列表不可用。可手填 ID 测试模型调用或直接保存。",
                    "Model list unavailable. Enter an ID to test the model or save directly."),
                429 => T("请求过多，请稍后重试。", "Too many requests. Try again later."),
                >= 300 and < 400 => T("服务要求跳转，请直接填写目标地址。", "Redirect blocked. Enter the final endpoint."),
                var code => T($"服务返回 HTTP {code}，请检查地址或稍后重试。", $"HTTP {code}. Check the endpoint or retry later.")
            };

        const int limit = 4 * 1024 * 1024;
        if (response.Content.Headers.ContentLength > limit)
            return T("模型列表过大，可手动填写并保存。", "Model list too large. Enter the model ID and save.");
        await response.Content.LoadIntoBufferAsync(limit, token);
        using var doc = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(token));
        var root = doc.RootElement;
        var items = root;
        if (root.ValueKind == JsonValueKind.Object &&
            (!root.TryGetProperty("data",out items) && !root.TryGetProperty("models",out items)))
            throw new JsonException();
        if (items.ValueKind != JsonValueKind.Array) throw new JsonException();
        var ids = new HashSet<string>(StringComparer.Ordinal);
        var excluded = new HashSet<string>(StringComparer.Ordinal);
        bool found = false;
        foreach (var item in items.EnumerateArray())
        {
            token.ThrowIfCancellationRequested();
            var id = item;
            if (item.ValueKind == JsonValueKind.Object && !item.TryGetProperty("id",out id)) continue;
            if (id.ValueKind != JsonValueKind.String || id.GetString() is not { } value) continue;
            if (value == model.Model && value.Length > 0) found = true;
            if (!ModelOption(value,key)) continue;
            if (item.ValueKind==JsonValueKind.Object && OnlyNonTextOutput(item))
            {
                if (!ids.Contains(value)) excluded.Add(value);
                continue;
            }
            excluded.Remove(value);
            if (ids.Count < 4096) ids.Add(value);
        }
        receive(ids.ToArray(),excluded);
        if (found) return T("连接成功，列表中有该模型。", "Connected. Model found in the list.");
        if (ids.Count == 0) return T("服务未返回可选模型，可手动填写 ID。", "No models returned. Enter an ID manually.");
        if (model.Model.Length == 0) return T("请选择模型或填写 ID。", "Choose a model or enter an ID.");
        return T("已连接，返回的列表未包含该 ID。核对后仍可保存。",
            "Connected. This ID was not listed. Check the ID or save anyway.");
    }
}
