// SPDX-License-Identifier: MPL-2.0

using System.Text;
using System.Text.Json.Nodes;

namespace Floe.Windows.Link.Wire;

/// <summary>Wire and projection bounds for remote control, mirroring
/// <c>DeviceRemoteControlLimits</c> on Apple and Android. Every response
/// stays well below the 1 MiB transport ceiling.</summary>
public static class RemoteControlLimits
{
    public const int ProtocolVersion = 1;
    public const int MaximumTasks = 200;
    public const int MaximumTaskPageSize = 200;
    public const int MaximumTotalTasks = 10_000;
    public const int MaximumTitleBytes = 1_024;
    public const int MaximumPreviewBytes = 2_048;
    public const int MaximumIdentifierBytes = 256;
    public const int MaximumOutputBytes = 256 * 1_024;
    public const int MaximumReasoningBytes = 64 * 1_024;
    public const int MaximumApprovalTextBytes = 32 * 1_024;
    public const int MaximumToolArgumentsBytes = 128 * 1_024;
    public const int MaximumToolActivities = 50;
    public const int MaximumActivitySummaryBytes = 2_048;
    public const int MaximumQueuedInputs = 20;
    public const int MaximumQueuedTextBytes = 8_192;
    public const int MaximumSteerBytes = 16_384;
    public const int MaximumQuestionTextBytes = 2_048;
    public const int MaximumFreeTextBytes = 8_192;
    public const int MaximumResponseBytes = 900 * 1_024;
}

/// <summary>
/// The typed <c>remoteControl</c> v1 envelope carried inside the outer
/// envelope's <c>remotePayload</c>. The library validates the protocol
/// surface (version, operation, paging/bounds, response kind/echoes) and
/// passes the unwrapped request <see cref="JsonObject"/> to the coordinator
/// callback, which returns the unwrapped response object.
/// </summary>
public static class RemoteControlCodec
{
    private static readonly IReadOnlySet<string> KnownOperations = new HashSet<string>(StringComparer.Ordinal)
    {
        "listTasks", "listPage", "taskDetail", "resolveApproval",
        "answerQuestion", "cancelQuestion", "steer", "stop",
    };

    private static readonly IReadOnlyDictionary<string, string> OperationToResponseKind =
        new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["listTasks"] = "taskList",
            ["listPage"] = "taskPage",
            ["taskDetail"] = "taskDetail",
            ["resolveApproval"] = "approval",
            ["answerQuestion"] = "question",
            ["cancelQuestion"] = "question",
            ["steer"] = "steer",
            ["stop"] = "stop",
        };

    public static bool IsMutation(string operation) => operation is
        "resolveApproval" or "answerQuestion" or "cancelQuestion" or "steer" or "stop";

    /// <summary>
    /// Decode and validate an incoming typed request. Returns the request
    /// object exactly as the coordinator will see it (deep-copied so later
    /// peer frames cannot alias it).
    /// </summary>
    /// <exception cref="WireException"><see cref="WireError.UnsupportedVersion"/>
    /// for version/operation mismatches (matching the peers), otherwise
    /// <see cref="WireError.InvalidResponse"/>.</exception>
    public static JsonObject DecodeRequest(byte[] payload)
    {
        JsonNode? node;
        try
        {
            node = JsonNode.Parse(payload);
        }
        catch (System.Text.Json.JsonException)
        {
            throw new WireException(WireError.UnsupportedVersion);
        }
        if (node is not JsonObject request)
        {
            throw new WireException(WireError.UnsupportedVersion);
        }

        int version = JsonStrict.RequiredInt32(request, "version", WireError.UnsupportedVersion);
        if (version != RemoteControlLimits.ProtocolVersion)
        {
            throw new WireException(WireError.UnsupportedVersion);
        }
        string operation = JsonStrict.RequiredString(request, "operation", WireError.UnsupportedVersion);
        if (!KnownOperations.Contains(operation))
        {
            throw new WireException(WireError.UnsupportedVersion);
        }
        ValidateRequest(operation, request);
        return JsonStrict.DeepCopy(request);
    }

    /// <summary>Per-operation request validation, mirroring
    /// <c>DeviceRemoteControlRequest.validated()</c>.</summary>
    private static void ValidateRequest(string operation, JsonObject request)
    {
        switch (operation)
        {
            case "listTasks":
                break;
            case "listPage":
                int offset = JsonStrict.RequiredInt32(request, "offset", WireError.InvalidResponse);
                if (offset < 0 || offset % RemoteControlLimits.MaximumTaskPageSize != 0 ||
                    offset >= RemoteControlLimits.MaximumTotalTasks)
                {
                    throw new WireException(WireError.InvalidResponse);
                }
                break;
            case "taskDetail":
                _ = JsonStrict.RequiredString(request, "conversationID", WireError.InvalidResponse);
                break;
            case "resolveApproval":
                _ = JsonStrict.RequiredString(request, "operationID", WireError.InvalidResponse);
                _ = JsonStrict.RequiredString(request, "conversationID", WireError.InvalidResponse);
                _ = JsonStrict.RequiredString(request, "runID", WireError.InvalidResponse);
                string callId = JsonStrict.RequiredString(request, "callID", WireError.InvalidResponse);
                ValidateIdentifier(callId);
                JsonObject decision = JsonStrict.RequiredObject(request, "decision", WireError.InvalidResponse);
                bool allow = JsonStrict.RequiredBool(decision, "allow", WireError.InvalidResponse);
                if (!allow && (!JsonStrict.IsNullOrAbsent(decision, "rememberFileScope") ||
                               !JsonStrict.IsNullOrAbsent(decision, "rememberToolScope")))
                {
                    throw new WireException(WireError.InvalidResponse);
                }
                break;
            case "answerQuestion":
                _ = JsonStrict.RequiredString(request, "operationID", WireError.InvalidResponse);
                JsonObject target = JsonStrict.RequiredObject(request, "target", WireError.InvalidResponse);
                ValidateIdentifier(JsonStrict.RequiredString(target, "requestID", WireError.InvalidResponse));
                ValidateIdentifier(JsonStrict.RequiredString(target, "questionID", WireError.InvalidResponse));
                if (JsonStrict.RequiredInt32(target, "expectedRevision", WireError.InvalidResponse) < 1)
                {
                    throw new WireException(WireError.InvalidResponse);
                }
                _ = JsonStrict.RequiredObject(request, "answer", WireError.InvalidResponse);
                break;
            case "cancelQuestion":
                _ = JsonStrict.RequiredString(request, "operationID", WireError.InvalidResponse);
                _ = JsonStrict.RequiredString(request, "conversationID", WireError.InvalidResponse);
                _ = JsonStrict.RequiredString(request, "runID", WireError.InvalidResponse);
                ValidateIdentifier(JsonStrict.RequiredString(request, "requestID", WireError.InvalidResponse));
                break;
            case "steer":
                _ = JsonStrict.RequiredString(request, "operationID", WireError.InvalidResponse);
                _ = JsonStrict.RequiredString(request, "conversationID", WireError.InvalidResponse);
                _ = JsonStrict.RequiredString(request, "runID", WireError.InvalidResponse);
                string text = JsonStrict.RequiredString(request, "text", WireError.InvalidResponse);
                if (text.Trim().Length == 0 ||
                    Encoding.UTF8.GetByteCount(text) > RemoteControlLimits.MaximumSteerBytes ||
                    text.Contains('\0'))
                {
                    throw new WireException(WireError.InvalidResponse);
                }
                break;
            case "stop":
                _ = JsonStrict.RequiredString(request, "operationID", WireError.InvalidResponse);
                _ = JsonStrict.RequiredString(request, "conversationID", WireError.InvalidResponse);
                _ = JsonStrict.RequiredString(request, "runID", WireError.InvalidResponse);
                break;
        }
    }

    /// <summary>
    /// Validate the coordinator's unwrapped response before it goes on the
    /// wire: version, kind must match the operation family, mutation
    /// operationIDs must echo, paging bounds must hold, and the encoded
    /// response must stay under 900 KiB.
    /// </summary>
    public static byte[] EncodeValidatedResponse(JsonObject response, JsonObject request)
    {
        string operation = JsonStrict.RequiredString(request, "operation", WireError.UnsupportedVersion);
        int version = JsonStrict.RequiredInt32(response, "version", WireError.InvalidResponse);
        if (version != RemoteControlLimits.ProtocolVersion)
        {
            throw new WireException(WireError.InvalidResponse);
        }
        string kind = JsonStrict.RequiredString(response, "kind", WireError.InvalidResponse);
        string expectedKind = OperationToResponseKind[operation];
        if (!string.Equals(kind, expectedKind, StringComparison.Ordinal))
        {
            throw new WireException(WireError.InvalidResponse);
        }

        switch (operation)
        {
            case "listTasks":
                JsonArray tasks = JsonStrict.RequiredArray(response, "tasks", WireError.InvalidResponse);
                if (tasks.Count > RemoteControlLimits.MaximumTaskPageSize)
                {
                    throw new WireException(WireError.InvalidResponse);
                }
                break;
            case "listPage":
                JsonObject page = JsonStrict.RequiredObject(response, "page", WireError.InvalidResponse);
                ValidateTaskPage(JsonStrict.RequiredInt32(request, "offset", WireError.InvalidResponse), page);
                break;
            case "taskDetail":
                JsonObject detail = JsonStrict.RequiredObject(response, "detail", WireError.InvalidResponse);
                string conversationId = JsonStrict.RequiredString(request, "conversationID", WireError.InvalidResponse);
                string detailId = JsonStrict.RequiredString(detail, "conversationID", WireError.InvalidResponse);
                if (!string.Equals(detailId, conversationId, StringComparison.OrdinalIgnoreCase))
                {
                    throw new WireException(WireError.InvalidResponse);
                }
                break;
            case "resolveApproval":
            case "answerQuestion":
            case "cancelQuestion":
            case "steer":
                JsonObject receipt = JsonStrict.RequiredObject(response, kind, WireError.InvalidResponse);
                EchoesOperationId(receipt, request);
                break;
            case "stop":
                JsonObject stop = JsonStrict.RequiredObject(response, "stop", WireError.InvalidResponse);
                EchoesOperationId(stop, request);
                JsonObject? terminal = JsonStrict.OptionalObject(stop, "terminal", WireError.InvalidResponse);
                if (terminal is not null)
                {
                    string runId = JsonStrict.RequiredString(request, "runID", WireError.InvalidResponse);
                    string terminalRunId = JsonStrict.RequiredString(terminal, "runID", WireError.InvalidResponse);
                    if (!string.Equals(terminalRunId, runId, StringComparison.OrdinalIgnoreCase))
                    {
                        throw new WireException(WireError.InvalidResponse);
                    }
                }
                break;
        }

        byte[] encoded = JsonStrict.Serialize(response);
        if (encoded.Length > RemoteControlLimits.MaximumResponseBytes)
        {
            throw new WireException(WireError.InvalidResponse);
        }
        return encoded;
    }

    /// <summary>Page bounds from
    /// <c>DeviceRemoteControlResponse.validated(for:)</c>.</summary>
    private static void ValidateTaskPage(int offset, JsonObject page)
    {
        int pageOffset = JsonStrict.RequiredInt32(page, "offset", WireError.InvalidResponse);
        int totalCount = JsonStrict.RequiredInt32(page, "totalCount", WireError.InvalidResponse);
        bool hasMore = JsonStrict.RequiredBool(page, "hasMore", WireError.InvalidResponse);
        JsonArray tasks = JsonStrict.RequiredArray(page, "tasks", WireError.InvalidResponse);
        if (pageOffset != offset || totalCount < 0 ||
            totalCount > RemoteControlLimits.MaximumTotalTasks ||
            offset > totalCount ||
            tasks.Count > RemoteControlLimits.MaximumTaskPageSize ||
            (long)offset + tasks.Count > totalCount ||
            hasMore != ((long)offset + tasks.Count < totalCount) ||
            (hasMore && tasks.Count == 0))
        {
            throw new WireException(WireError.InvalidResponse);
        }
    }

    private static void EchoesOperationId(JsonObject receipt, JsonObject request)
    {
        string operationId = JsonStrict.RequiredString(request, "operationID", WireError.InvalidResponse);
        string receiptId = JsonStrict.RequiredString(receipt, "operationID", WireError.InvalidResponse);
        if (!string.Equals(receiptId, operationId, StringComparison.OrdinalIgnoreCase))
        {
            throw new WireException(WireError.InvalidResponse);
        }
    }

    private static void ValidateIdentifier(string value)
    {
        if (value.Length == 0 ||
            Encoding.UTF8.GetByteCount(value) > RemoteControlLimits.MaximumIdentifierBytes ||
            value.Contains('\0'))
        {
            throw new WireException(WireError.InvalidResponse);
        }
    }
}
