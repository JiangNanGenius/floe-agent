// SPDX-License-Identifier: MPL-2.0

using System.Text.Json.Nodes;
using Xunit;

namespace Floe.Windows.Link.Tests;

/// <summary>Semantic JSON tree comparison, mirroring the Android vector
/// test: key sets must match exactly, numbers compare by value.</summary>
internal static class JsonAssert
{
    public static void Equivalent(JsonNode? expected, JsonNode? actual, string path = "$")
    {
        switch (expected)
        {
            case null:
                Assert.Null(actual);
                return;
            case JsonObject expectedObject:
                Assert.IsType<JsonObject>(actual);
                var actualObject = (JsonObject)actual!;
                foreach (KeyValuePair<string, JsonNode?> pair in expectedObject)
                {
                    Assert.True(
                        actualObject.TryGetPropertyValue(pair.Key, out JsonNode? child),
                        $"{path}: missing key {pair.Key}");
                    Equivalent(pair.Value, child, $"{path}.{pair.Key}");
                }
                foreach (KeyValuePair<string, JsonNode?> pair in actualObject)
                {
                    Assert.True(expectedObject.ContainsKey(pair.Key), $"{path}: unexpected key {pair.Key}");
                }
                return;
            case JsonArray expectedArray:
                Assert.IsType<JsonArray>(actual);
                var actualArray = (JsonArray)actual!;
                Assert.Equal(expectedArray.Count, actualArray.Count);
                for (int i = 0; i < expectedArray.Count; i++)
                {
                    Equivalent(expectedArray[i], actualArray[i], $"{path}[{i}]");
                }
                return;
            case JsonValue expectedValue:
                Assert.IsAssignableFrom<JsonValue>(actual);
                if (expectedValue.TryGetValue(out bool expectedBool))
                {
                    Assert.True(actual!.AsValue().TryGetValue(out bool actualBool));
                    Assert.Equal(expectedBool, actualBool);
                }
                else if (expectedValue.TryGetValue(out string? expectedString))
                {
                    Assert.True(actual!.AsValue().TryGetValue(out string? actualString));
                    Assert.Equal(expectedString, actualString);
                }
                else if (expectedValue.TryGetValue(out decimal expectedNumber))
                {
                    Assert.True(actual!.AsValue().TryGetValue(out decimal actualNumber));
                    Assert.Equal(expectedNumber, actualNumber);
                }
                else
                {
                    Assert.Equal(expected.ToJsonString(), actual!.ToJsonString());
                }
                return;
        }
    }
}
