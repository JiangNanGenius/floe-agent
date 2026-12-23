// SPDX-License-Identifier: MPL-2.0

using System.Text.Json;
using System.Text.Json.Nodes;

namespace Floe.Windows.Link.Wire;

/// <summary>
/// Strict DOM readers mirroring the Kotlin <c>DeviceHistorySync.decode*</c>
/// and Swift <c>JSONDecoder</c> behavior: integral numbers only (doubles are
/// rejected), explicit JSON null treated like an absent optional, unknown
/// object keys ignored.
/// </summary>
internal static class JsonStrict
{
    public static bool IsNullOrAbsent(JsonObject? parent, string key)
    {
        if (parent is null || !parent.TryGetPropertyValue(key, out JsonNode? node))
        {
            return true;
        }
        return node is null;
    }

    public static string RequiredString(JsonObject parent, string key, WireError error)
    {
        if (!parent.TryGetPropertyValue(key, out JsonNode? node) || node is null)
        {
            throw new WireException(error);
        }
        if (node is JsonValue value && value.TryGetValue(out string? text))
        {
            return text;
        }
        throw new WireException(error);
    }

    public static string? OptionalString(JsonObject parent, string key, WireError error)
    {
        if (IsNullOrAbsent(parent, key))
        {
            return null;
        }
        if (parent[key] is JsonValue value && value.TryGetValue(out string? text))
        {
            return text;
        }
        throw new WireException(error);
    }

    public static bool RequiredBool(JsonObject parent, string key, WireError error)
    {
        if (!parent.TryGetPropertyValue(key, out JsonNode? node) || node is null)
        {
            throw new WireException(error);
        }
        if (node is JsonValue value && value.TryGetValue(out bool boolean))
        {
            return boolean;
        }
        throw new WireException(error);
    }

    public static bool? OptionalBool(JsonObject parent, string key, WireError error)
    {
        if (IsNullOrAbsent(parent, key))
        {
            return null;
        }
        if (parent[key] is JsonValue value && value.TryGetValue(out bool boolean))
        {
            return boolean;
        }
        throw new WireException(error);
    }

    /// <summary>Integral 32-bit number; doubles and exponential forms are
    /// rejected, matching the frozen contract.</summary>
    public static int RequiredInt32(JsonObject parent, string key, WireError error)
    {
        if (!parent.TryGetPropertyValue(key, out JsonNode? node) || node is null)
        {
            throw new WireException(error);
        }
        if (node is JsonValue value && value.TryGetValue(out int number))
        {
            return number;
        }
        throw new WireException(error);
    }

    public static int? OptionalInt32(JsonObject parent, string key, WireError error)
    {
        if (IsNullOrAbsent(parent, key))
        {
            return null;
        }
        if (parent[key] is JsonValue value && value.TryGetValue(out int number))
        {
            return number;
        }
        throw new WireException(error);
    }

    /// <summary>Integral 64-bit number; rejects doubles (wire rule for
    /// <c>offset</c>, <c>through</c>, <c>size</c>).</summary>
    public static long RequiredInt64(JsonObject parent, string key, WireError error)
    {
        if (!parent.TryGetPropertyValue(key, out JsonNode? node) || node is null)
        {
            throw new WireException(error);
        }
        if (node is JsonValue value && value.TryGetValue(out long number))
        {
            return number;
        }
        throw new WireException(error);
    }

    public static long? OptionalInt64(JsonObject parent, string key, WireError error)
    {
        if (IsNullOrAbsent(parent, key))
        {
            return null;
        }
        if (parent[key] is JsonValue value && value.TryGetValue(out long number))
        {
            return number;
        }
        throw new WireException(error);
    }

    public static JsonObject RequiredObject(JsonObject parent, string key, WireError error)
    {
        if (!parent.TryGetPropertyValue(key, out JsonNode? node) || node is null)
        {
            throw new WireException(error);
        }
        if (node is JsonObject obj)
        {
            return obj;
        }
        throw new WireException(error);
    }

    public static JsonObject? OptionalObject(JsonObject parent, string key, WireError error)
    {
        if (IsNullOrAbsent(parent, key))
        {
            return null;
        }
        if (parent[key] is JsonObject obj)
        {
            return obj;
        }
        throw new WireException(error);
    }

    public static JsonArray RequiredArray(JsonObject parent, string key, WireError error)
    {
        if (!parent.TryGetPropertyValue(key, out JsonNode? node) || node is null)
        {
            throw new WireException(error);
        }
        if (node is JsonArray array)
        {
            return array;
        }
        throw new WireException(error);
    }

    public static JsonArray? OptionalArray(JsonObject parent, string key, WireError error)
    {
        if (IsNullOrAbsent(parent, key))
        {
            return null;
        }
        if (parent[key] is JsonArray array)
        {
            return array;
        }
        throw new WireException(error);
    }

    public static string RequiredString(JsonArray array, int index, WireError error)
    {
        if (index < 0 || index >= array.Count || array[index] is not JsonValue value ||
            !value.TryGetValue(out string? text))
        {
            throw new WireException(error);
        }
        return text;
    }

    public static JsonObject RequiredObject(JsonArray array, int index, WireError error)
    {
        if (index < 0 || index >= array.Count || array[index] is not JsonObject obj)
        {
            throw new WireException(error);
        }
        return obj;
    }

    public static int RequiredInt32(JsonArray array, int index, WireError error)
    {
        if (index < 0 || index >= array.Count || array[index] is not JsonValue value ||
            !value.TryGetValue(out int number))
        {
            throw new WireException(error);
        }
        return number;
    }

    /// <summary>Standard padded base64; whitespace and bad padding are
    /// malformed, matching the peers.</summary>
    public static byte[]? OptionalBase64(JsonObject parent, string key, WireError error)
    {
        string? text = OptionalString(parent, key, error);
        if (text is null)
        {
            return null;
        }
        try
        {
            return Convert.FromBase64String(text);
        }
        catch (FormatException)
        {
            throw new WireException(error);
        }
    }

    public static byte[] RequiredBase64(JsonObject parent, string key, WireError error) =>
        OptionalBase64(parent, key, error)
        ?? throw new WireException(error);

    public static string ToBase64(byte[] bytes) => Convert.ToBase64String(bytes);

    public static JsonObject ParseObject(byte[] payload)
    {
        JsonNode? node;
        try
        {
            node = JsonNode.Parse(payload, new JsonNodeOptions { PropertyNameCaseInsensitive = false });
        }
        catch (JsonException)
        {
            throw new WireException(WireError.MalformedRequest);
        }
        if (node is not JsonObject obj)
        {
            throw new WireException(WireError.MalformedRequest);
        }
        return obj;
    }

    public static byte[] Serialize(JsonObject obj) => obj.ToJsonString() is string text
        ? System.Text.Encoding.UTF8.GetBytes(text)
        : throw new WireException(WireError.InvalidResponse);

    /// <summary>Assigns only non-null values, reproducing the Swift
    /// synthesized-Codable "omit nil optionals" wire shape.</summary>
    public static void Put(JsonObject obj, string key, JsonNode? value)
    {
        if (value is not null)
        {
            obj[key] = value;
        }
    }

    public static JsonObject DeepCopy(JsonObject obj) =>
        (JsonObject)JsonNode.Parse(obj.ToJsonString())!;
}
