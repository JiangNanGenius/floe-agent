// SPDX-License-Identifier: MPL-2.0

using System.Text.Json.Nodes;

namespace Floe.Windows.Link.Wire;

public enum EnvelopeOperation
{
    Offers,
    Prepare,
    PreparePage,
    Chunk,
    PrepareWorkspace,
    WorkspaceManifest,
    WorkspaceFile,
    ConfirmWorkspace,
    AttachmentFile,
    RemoteControl,
    ProjectDraft,
    DeviceTask,
    DeviceNetwork,
}

/// <summary>Decoded v1 outer envelope request (the frozen
/// <c>DeviceHistorySync.Request</c> wire).</summary>
public sealed class EnvelopeRequest
{
    public required EnvelopeOperation Operation { get; init; }
    public string? TaskId { get; init; }
    public long? Offset { get; init; }
    public string? After { get; init; }
    public long? Through { get; init; }
    public int? Index { get; init; }
    public IReadOnlyList<int>? Indexes { get; init; }
    public int? HistoryVersion { get; init; }
    public string? AttachmentId { get; init; }
    public int? Count { get; init; }
    public IReadOnlyList<string>? Removals { get; init; }
    public IReadOnlyList<EnvelopeRename>? Renames { get; init; }
    public byte[]? RemotePayload { get; init; }

    public bool HasTaskId => TaskId is not null;
}

public sealed record EnvelopeRename(string From, string To, string Digest);

/// <summary>v1 outer envelope reply. Optional fields serialize omitted,
/// matching Swift's synthesized Codable and the Kotlin encoder.</summary>
public sealed class EnvelopeReply
{
    public string? Failure { get; set; }
    public JsonArray? Offers { get; set; }
    public int? Size { get; set; }
    public string? Digest { get; set; }
    public byte[]? Bytes { get; set; }
    public bool? HistoryPages { get; set; }
    public bool? AttachmentTransfer { get; set; }
    public string? NextCursor { get; set; }
    public long? Through { get; set; }
    public bool? HasMore { get; set; }
    /// <summary>true = remote control granted to this peer, false = supported
    /// but not granted, null = omit (this host always hosts a handler, so it
    /// always sends a boolean).</summary>
    public int? TaskVersion { get; set; }
    public int? NetworkVersion { get; set; }
    public bool? RemoteControl { get; set; }
    public byte[]? RemotePayload { get; set; }

    public static EnvelopeReply Failed(string failure) => new() { Failure = failure };
}

/// <summary>
/// The frozen v1 outer envelope over the authenticated link. One
/// request/response pair per bidirectional stream, payload bounded to
/// <see cref="MaximumPayloadBytes"/> (1 MiB) by the transport.
/// </summary>
public static class EnvelopeCodec
{
    public const int WireVersion = 1;
    public const int MaximumPayloadBytes = 1_048_576;

    private static readonly IReadOnlyDictionary<string, EnvelopeOperation> Operations =
        new Dictionary<string, EnvelopeOperation>(StringComparer.Ordinal)
        {
            ["deviceTask"] = EnvelopeOperation.DeviceTask,
            ["deviceNetwork"] = EnvelopeOperation.DeviceNetwork,
            ["offers"] = EnvelopeOperation.Offers,
            ["prepare"] = EnvelopeOperation.Prepare,
            ["preparePage"] = EnvelopeOperation.PreparePage,
            ["chunk"] = EnvelopeOperation.Chunk,
            ["prepareWorkspace"] = EnvelopeOperation.PrepareWorkspace,
            ["workspaceManifest"] = EnvelopeOperation.WorkspaceManifest,
            ["workspaceFile"] = EnvelopeOperation.WorkspaceFile,
            ["confirmWorkspace"] = EnvelopeOperation.ConfirmWorkspace,
            ["attachmentFile"] = EnvelopeOperation.AttachmentFile,
            ["remoteControl"] = EnvelopeOperation.RemoteControl,
            ["projectDraft"] = EnvelopeOperation.ProjectDraft,
        };

    private static string Wire(EnvelopeOperation operation) => operation switch
    {
        EnvelopeOperation.DeviceTask => "deviceTask",
        EnvelopeOperation.DeviceNetwork => "deviceNetwork",
        EnvelopeOperation.Offers => "offers",
        EnvelopeOperation.Prepare => "prepare",
        EnvelopeOperation.PreparePage => "preparePage",
        EnvelopeOperation.Chunk => "chunk",
        EnvelopeOperation.PrepareWorkspace => "prepareWorkspace",
        EnvelopeOperation.WorkspaceManifest => "workspaceManifest",
        EnvelopeOperation.WorkspaceFile => "workspaceFile",
        EnvelopeOperation.ConfirmWorkspace => "confirmWorkspace",
        EnvelopeOperation.AttachmentFile => "attachmentFile",
        EnvelopeOperation.RemoteControl => "remoteControl",
        EnvelopeOperation.ProjectDraft => "projectDraft",
        _ => throw new WireException(WireError.InvalidResponse),
    };

    /// <summary>
    /// Decode an incoming request. Throws <see cref="WireException"/> with
    /// <see cref="WireError.MalformedRequest"/> for undecodable bytes or
    /// unknown operations; the serve loop treats it like the peers'
    /// decode failure and closes the stream without a failure reply.
    /// </summary>
    public static EnvelopeRequest DecodeRequest(byte[] payload)
    {
        JsonObject json = JsonStrict.ParseObject(payload);
        int version;
        try
        {
            version = JsonStrict.RequiredInt32(json, "version", WireError.MalformedRequest);
        }
        catch (WireException)
        {
            throw new WireException(WireError.MalformedRequest);
        }
        if (version != WireVersion)
        {
            throw new WireException(WireError.UnsupportedVersion);
        }
        string operationText = JsonStrict.RequiredString(json, "operation", WireError.MalformedRequest);
        if (!Operations.TryGetValue(operationText, out EnvelopeOperation operation))
        {
            throw new WireException(WireError.MalformedRequest);
        }

        string? taskId = JsonStrict.OptionalString(json, "taskID", WireError.MalformedRequest);
        if (taskId is not null && !IsUuid(taskId))
        {
            throw new WireException(WireError.MalformedRequest);
        }
        long? offset = JsonStrict.OptionalInt64(json, "offset", WireError.MalformedRequest);
        string? after = JsonStrict.OptionalString(json, "after", WireError.MalformedRequest);
        long? through = JsonStrict.OptionalInt64(json, "through", WireError.MalformedRequest);
        int? index = JsonStrict.OptionalInt32(json, "index", WireError.MalformedRequest);
        int? count = JsonStrict.OptionalInt32(json, "count", WireError.MalformedRequest);
        int? historyVersion = JsonStrict.OptionalInt32(json, "historyVersion", WireError.MalformedRequest);
        string? attachmentId = JsonStrict.OptionalString(json, "attachmentID", WireError.MalformedRequest);
        if (attachmentId is not null && !IsUuid(attachmentId))
        {
            throw new WireException(WireError.MalformedRequest);
        }

        IReadOnlyList<int>? indexes = null;
        JsonArray? indexesJson = JsonStrict.OptionalArray(json, "indexes", WireError.MalformedRequest);
        if (indexesJson is not null)
        {
            var values = new List<int>(indexesJson.Count);
            for (int i = 0; i < indexesJson.Count; i++)
            {
                values.Add(JsonStrict.RequiredInt32(indexesJson, i, WireError.MalformedRequest));
            }
            indexes = values;
        }

        IReadOnlyList<string>? removals = null;
        JsonArray? removalsJson = JsonStrict.OptionalArray(json, "removals", WireError.MalformedRequest);
        if (removalsJson is not null)
        {
            var values = new List<string>(removalsJson.Count);
            for (int i = 0; i < removalsJson.Count; i++)
            {
                values.Add(JsonStrict.RequiredString(removalsJson, i, WireError.MalformedRequest));
            }
            removals = values;
        }

        IReadOnlyList<EnvelopeRename>? renames = null;
        JsonArray? renamesJson = JsonStrict.OptionalArray(json, "renames", WireError.MalformedRequest);
        if (renamesJson is not null)
        {
            var values = new List<EnvelopeRename>(renamesJson.Count);
            for (int i = 0; i < renamesJson.Count; i++)
            {
                JsonObject item = JsonStrict.RequiredObject(renamesJson, i, WireError.MalformedRequest);
                values.Add(new EnvelopeRename(
                    JsonStrict.RequiredString(item, "from", WireError.MalformedRequest),
                    JsonStrict.RequiredString(item, "to", WireError.MalformedRequest),
                    JsonStrict.RequiredString(item, "digest", WireError.MalformedRequest)));
            }
            renames = values;
        }

        byte[]? remotePayload = JsonStrict.OptionalBase64(json, "remotePayload", WireError.MalformedRequest);
        if (operation is EnvelopeOperation.DeviceTask or EnvelopeOperation.DeviceNetwork &&
            (json.Count != 3 || remotePayload == null || (string?)json["remotePayload"] != Convert.ToBase64String(remotePayload)))
            throw new WireException(WireError.InvalidResponse);
        return new EnvelopeRequest
        {
            Operation = operation,
            TaskId = taskId,
            Offset = offset,
            After = after,
            Through = through,
            Index = index,
            Indexes = indexes,
            HistoryVersion = historyVersion,
            AttachmentId = attachmentId,
            Count = count,
            Removals = removals,
            Renames = renames,
            RemotePayload = remotePayload,
        };
    }

    /// <summary>Encode a request (client side; used by the loopback harness
    /// and tests).</summary>
    public static byte[] EncodeRequest(EnvelopeRequest request)
    {
        var json = new JsonObject
        {
            ["version"] = WireVersion,
            ["operation"] = Wire(request.Operation),
        };
        JsonStrict.Put(json, "taskID", request.TaskId is null ? null : JsonValue.Create(request.TaskId));
        JsonStrict.Put(json, "offset", request.Offset);
        JsonStrict.Put(json, "after", request.After is null ? null : JsonValue.Create(request.After));
        JsonStrict.Put(json, "through", request.Through);
        JsonStrict.Put(json, "index", request.Index);
        if (request.Indexes is not null)
        {
            json["indexes"] = new JsonArray(request.Indexes.Select(i => JsonValue.Create(i)).ToArray());
        }
        JsonStrict.Put(json, "historyVersion", request.HistoryVersion);
        JsonStrict.Put(json, "attachmentID", request.AttachmentId is null ? null : JsonValue.Create(request.AttachmentId));
        JsonStrict.Put(json, "count", request.Count);
        if (request.Removals is not null)
        {
            json["removals"] = new JsonArray(request.Removals.Select(r => JsonValue.Create(r)).ToArray());
        }
        if (request.Renames is not null)
        {
            json["renames"] = new JsonArray(request.Renames
                .Select(r => (JsonNode)new JsonObject
                {
                    ["from"] = r.From,
                    ["to"] = r.To,
                    ["digest"] = r.Digest,
                })
                .ToArray());
        }
        JsonStrict.Put(json, "remotePayload",
            request.RemotePayload is null ? null : JsonValue.Create(JsonStrict.ToBase64(request.RemotePayload)));
        return JsonStrict.Serialize(json);
    }

    /// <summary>Encode a reply with the frozen "omit nil" shape.</summary>
    public static byte[] EncodeReply(EnvelopeReply reply)
    {
        var json = new JsonObject { ["version"] = WireVersion };
        JsonStrict.Put(json, "failure", reply.Failure is null ? null : JsonValue.Create(reply.Failure));
        if (reply.Offers is not null)
        {
            json["offers"] = reply.Offers;
        }
        JsonStrict.Put(json, "size", reply.Size);
        JsonStrict.Put(json, "digest", reply.Digest is null ? null : JsonValue.Create(reply.Digest));
        JsonStrict.Put(json, "bytes", reply.Bytes is null ? null : JsonValue.Create(JsonStrict.ToBase64(reply.Bytes)));
        // Pages/attachments announce only when supported; false stays omitted.
        if (reply.HistoryPages == true)
        {
            json["historyPages"] = true;
        }
        if (reply.AttachmentTransfer == true)
        {
            json["attachmentTransfer"] = true;
        }
        JsonStrict.Put(json, "nextCursor", reply.NextCursor is null ? null : JsonValue.Create(reply.NextCursor));
        JsonStrict.Put(json, "through", reply.Through);
        JsonStrict.Put(json, "hasMore", reply.HasMore);
        // Unlike attachmentTransfer, an explicit false is meaningful: the peer
        // supports remote control but has not granted this device.
        JsonStrict.Put(json, "taskVersion", reply.TaskVersion);
        JsonStrict.Put(json, "networkVersion", reply.NetworkVersion);
        JsonStrict.Put(json, "remoteControl", reply.RemoteControl);
        JsonStrict.Put(json, "remotePayload",
            reply.RemotePayload is null ? null : JsonValue.Create(JsonStrict.ToBase64(reply.RemotePayload)));
        return JsonStrict.Serialize(json);
    }

    /// <summary>Decode a reply (client side; loopback harness and tests).
    /// Throws <see cref="WireException"/> carrying the typed failure for
    /// failure replies, mirroring <c>DeviceHistorySync.request</c>.</summary>
    public static EnvelopeReply DecodeReply(byte[] payload)
    {
        JsonObject json;
        try
        {
            json = JsonStrict.ParseObject(payload);
        }
        catch (WireException)
        {
            throw new WireException(WireError.InvalidResponse);
        }
        int version = JsonStrict.RequiredInt32(json, "version", WireError.InvalidResponse);
        if (version != WireVersion)
        {
            throw new WireException(WireError.UnsupportedVersion);
        }
        string? failure = JsonStrict.OptionalString(json, "failure", WireError.InvalidResponse);
        if (failure is not null)
        {
            throw new WireException(MapFailure(failure));
        }
        var reply = new EnvelopeReply
        {
            Size = (int?)CheckedInt32(JsonStrict.OptionalInt64(json, "size", WireError.InvalidResponse)),
            Digest = JsonStrict.OptionalString(json, "digest", WireError.InvalidResponse),
            Bytes = JsonStrict.OptionalBase64(json, "bytes", WireError.InvalidResponse),
            HistoryPages = JsonStrict.OptionalBool(json, "historyPages", WireError.InvalidResponse),
            AttachmentTransfer = JsonStrict.OptionalBool(json, "attachmentTransfer", WireError.InvalidResponse),
            NextCursor = JsonStrict.OptionalString(json, "nextCursor", WireError.InvalidResponse),
            Through = JsonStrict.OptionalInt64(json, "through", WireError.InvalidResponse),
            HasMore = JsonStrict.OptionalBool(json, "hasMore", WireError.InvalidResponse),
            TaskVersion = JsonStrict.OptionalInt32(json, "taskVersion", WireError.InvalidResponse),
            NetworkVersion = JsonStrict.OptionalInt32(json, "networkVersion", WireError.InvalidResponse),
            RemoteControl = JsonStrict.OptionalBool(json, "remoteControl", WireError.InvalidResponse),
            RemotePayload = JsonStrict.OptionalBase64(json, "remotePayload", WireError.InvalidResponse),
        };
        JsonArray? offers = JsonStrict.OptionalArray(json, "offers", WireError.InvalidResponse);
        if (offers is not null)
        {
            // Own the data: the decoded tree may keep parents from the
            // parsed payload, and encoded replies re-attach arrays.
            reply.Offers = (JsonArray)JsonNode.Parse(offers.ToJsonString())!;
        }
        return reply;
    }

    /// <summary>Offer validation from the frozen contract (bounded count,
    /// unique ids, non-empty titles within 1 KiB, convergence version absent
    /// or 2).</summary>
    public static void ValidateOffers(JsonArray offers)
    {
        if (offers.Count > 200)
        {
            throw new WireException(WireError.InvalidResponse);
        }
        var ids = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (JsonNode? node in offers)
        {
            if (node is not JsonObject offer)
            {
                throw new WireException(WireError.InvalidResponse);
            }
            string id = JsonStrict.RequiredString(offer, "id", WireError.InvalidResponse);
            string title = JsonStrict.RequiredString(offer, "title", WireError.InvalidResponse);
            if (!ids.Add(id) || title.Length == 0 ||
                System.Text.Encoding.UTF8.GetByteCount(title) > 1_024)
            {
                throw new WireException(WireError.InvalidResponse);
            }
            int? convergence = JsonStrict.OptionalInt32(offer, "workspaceSyncVersion", WireError.InvalidResponse);
            if (convergence is not null and not 2)
            {
                throw new WireException(WireError.InvalidResponse);
            }
        }
    }

    internal static WireError MapFailure(string failure) => failure switch
    {
        "unsupportedVersion" => WireError.UnsupportedVersion,
        "notShared" => WireError.NotShared,
        "invalidResponse" => WireError.InvalidResponse,
        "tooLarge" => WireError.InvalidResponse,
        "unavailable" => WireError.InvalidResponse,
        _ => WireError.InvalidResponse,
    };

    private static long? CheckedInt32(long? value)
    {
        if (value is null)
        {
            return null;
        }
        if (value < int.MinValue || value > int.MaxValue)
        {
            throw new WireException(WireError.InvalidResponse);
        }
        return value;
    }

    private static bool IsUuid(string value) =>
        Guid.TryParseExact(value, "D", out _);
}
