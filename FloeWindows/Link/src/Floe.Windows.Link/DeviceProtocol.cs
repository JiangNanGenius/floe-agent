// SPDX-License-Identifier: MPL-2.0
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Encodings.Web;
using Floe.Windows.Link.Wire;

namespace Floe.Windows.Link;

public sealed record RelayPolicy(bool AcrossNetworks = false, string? Custom = null)
{
    internal uint Mode => !AcrossNetworks ? 0u : Custom == null ? 1u : 2u;
    public void Validate()
    {
        if (Custom != null && (!AcrossNetworks || !Uri.TryCreate(Custom, UriKind.Absolute, out var u) ||
            u.Scheme != Uri.UriSchemeHttps || string.IsNullOrWhiteSpace(u.Host) || u.UserInfo != "" ||
            u.Query != "" || u.Fragment != "" || Custom.Any(char.IsControl) || Encoding.UTF8.GetByteCount(Custom) > 512))
            throw new ArgumentException("Invalid HTTPS relay URL");
    }
}

public sealed class DeviceFailure(string code) : Exception(code)
{
    public string Code { get; } = code;
}

public static class DeviceProtocol
{
    public const int Limit = 720 * 1024;
    static readonly JsonSerializerOptions Json = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };
    public static byte[] Encode(JsonObject body)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(body, Json);
        if (bytes.Length > Limit) throw new DeviceFailure("tooLarge");
        return bytes;
    }
    public static JsonObject Decode(byte[] bytes)
    {
        if (bytes.Length > Limit) throw new DeviceFailure("tooLarge");
        try
        {
            var node = JsonNode.Parse(bytes, null, new JsonDocumentOptions { AllowDuplicateProperties = false })?.AsObject();
            if (node == null || (int?)node["version"] != 2) throw new DeviceFailure("unsupportedVersion");
            Text(node, "operation", 64);
            return node;
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or FormatException)
        { throw new DeviceFailure("invalidResponse"); }
    }
    public static string Text(JsonObject body, string key, int max)
    {
        if (body[key] is not JsonValue v || !v.TryGetValue<string>(out var s) ||
            string.IsNullOrWhiteSpace(s) || Encoding.UTF8.GetByteCount(s) > max)
            throw new DeviceFailure("invalidResponse");
        return s;
    }
    public static string Id(JsonObject body, string key) =>
        Guid.TryParseExact(Text(body, key, 36), "D", out var id) ? id.ToString("D").ToUpperInvariant() :
            throw new DeviceFailure("invalidResponse");

    public static JsonObject TaskRequest(byte[] bytes)
    {
        var r = Decode(bytes);
        var op = (string)r["operation"]!;
        string[] extra = op switch
        {
            "directory" => [],
            "followStart" => ["operationID", "folder", "kind", "once"],
            "followControl" => ["operationID", "planID", "revision", "action"],
            "followStatus" => ["planID", "after"],
            "create" => ["operationID", "text"],
            "control" => ["operationID", "command"],
            "receipt" => ["operationID"],
            "progress" => ["conversationID", "after"],
            "result" => ["conversationID", "runID", "offset", "path"],
            _ => throw new DeviceFailure("unsupportedVersion")
        };
        foreach (var key in r.Select(k => k.Key).ToArray())
        {
            if (key is "version" or "operation") continue;
            if (!extra.Contains(key) && !(op != "directory" && key is "projectID" or "grantID"))
                throw new DeviceFailure("invalidResponse");
        }
        if (op == "directory") return r;
        foreach (string key in extra.Where(k => k.EndsWith("ID", StringComparison.Ordinal)).Append("projectID").Append("grantID"))
            r[key] = Id(r, key);
        if (op == "create") Text(r, "text", 65536);
        if (op == "followStart")
        {
            Text(r, "folder", 1024);
            if (Text(r, "kind", 16) is not ("quote" or "brief") ||
                r.ContainsKey("once") && (r["once"] is not JsonValue once || !once.TryGetValue<bool>(out _)))
                throw new DeviceFailure("invalidResponse");
        }
        if (op == "followControl" && (Text(r, "action", 16) is not ("pause" or "resume" or "stop") ||
            r["revision"] is not JsonValue value || !value.TryGetValue<int>(out int revision) || revision < 1))
            throw new DeviceFailure("invalidResponse");
        if (op is "progress" or "followStatus" && r.ContainsKey("after")) Text(r, "after", 160);
        if (op == "result")
        {
            if (r["offset"] is not JsonValue val || !val.TryGetValue<long>(out var n) || n < 0)
                throw new DeviceFailure("invalidResponse");
            if (r.ContainsKey("path")) Text(r, "path", 4096);
        }
        if (op == "control")
        {
            if (r["command"] is not JsonObject cmd || !RemoteControlCodec.IsMutation(Text(cmd, "operation", 32)) ||
                Id(cmd, "operationID") != (string?)r["operationID"]) throw new DeviceFailure("invalidResponse");
            try { RemoteControlCodec.DecodeRequest(Encode(cmd)); }
            catch (WireException) { throw new DeviceFailure("invalidResponse"); }
            var target = (string?)cmd["operation"] == "answerQuestion" ?
                cmd["target"] as JsonObject ?? throw new DeviceFailure("invalidResponse") : cmd;
            foreach (var key in new[] { "conversationID", "runID" }) target[key] = Id(target, key);
            cmd["operationID"] = Id(cmd, "operationID");
        }
        return r;
    }
}

public sealed partial class LinkService
{
    public string LocalId => _engine.Self;
    public void SetTaskHost(bool execute, Func<string, JsonObject, Task<JsonObject>>? host)
    {
        _engine.ExecutionEnabled = execute;
        _engine.TaskHost = host;
    }
}
