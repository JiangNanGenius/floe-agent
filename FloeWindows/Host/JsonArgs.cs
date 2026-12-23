// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — typed argument access over System.Text.Json.Nodes.
// All tools read their parameters through JsonArgs so validation errors are
// uniform and never include secret-looking values.

using System.Text.Json.Nodes;

namespace Floe.Windows.Host;

public sealed class JsonArgs
{
    private readonly JsonObject _object;

    public JsonArgs(JsonObject args)
    {
        _object = args ?? throw HostToolException.Validation("arguments must be a JSON object");
    }

    public string RequiredString(string name)
    {
        var value = OptionalString(name);
        if (value == null)
        {
            throw HostToolException.Validation($"missing required argument \"{name}\"");
        }
        return value;
    }

    public string? OptionalString(string name)
    {
        if (!_object.TryGetPropertyValue(name, out var node) || node == null)
        {
            return null;
        }
        if (node is JsonValue value && value.TryGetValue<string>(out var text))
        {
            return text;
        }
        throw HostToolException.Validation($"argument \"{name}\" must be a string");
    }

    public int? OptionalInt(string name)
    {
        if (!_object.TryGetPropertyValue(name, out var node) || node == null)
        {
            return null;
        }
        if (node is JsonValue value)
        {
            if (value.TryGetValue<int>(out var number))
            {
                return number;
            }
            if (value.TryGetValue<long>(out var big))
            {
                if (big > int.MaxValue || big < int.MinValue)
                {
                    throw HostToolException.Validation($"argument \"{name}\" is out of range");
                }
                return (int)big;
            }
        }
        throw HostToolException.Validation($"argument \"{name}\" must be an integer");
    }

    public bool OptionalBool(string name, bool defaultValue = false)
    {
        if (!_object.TryGetPropertyValue(name, out var node) || node == null)
        {
            return defaultValue;
        }
        if (node is JsonValue value && value.TryGetValue<bool>(out var flag))
        {
            return flag;
        }
        throw HostToolException.Validation($"argument \"{name}\" must be a boolean");
    }

    public double? OptionalDouble(string name)
    {
        if (!_object.TryGetPropertyValue(name, out var node) || node == null)
        {
            return null;
        }
        if (node is JsonValue value)
        {
            if (value.TryGetValue<int>(out var whole)) return whole;
            if (value.TryGetValue<double>(out var number) && double.IsFinite(number))
            {
                return number;
            }
            if (value.TryGetValue<long>(out var big))
            {
                return big;
            }
        }
        throw HostToolException.Validation($"argument \"{name}\" must be a number");
    }

    /// <summary>Optional string map (env overrides); values bounded by the caller.</summary>
    public Dictionary<string, string>? OptionalStringMap(string name)
    {
        if (!_object.TryGetPropertyValue(name, out var node) || node == null)
        {
            return null;
        }
        if (node is not JsonObject map)
        {
            throw HostToolException.Validation($"argument \"{name}\" must be an object of string values");
        }
        var result = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var pair in map)
        {
            if (pair.Value is not JsonValue value || !value.TryGetValue<string>(out var text))
            {
                throw HostToolException.Validation($"argument \"{name}\" must be an object of string values");
            }
            result[pair.Key] = text;
        }
        return result;
    }
}
