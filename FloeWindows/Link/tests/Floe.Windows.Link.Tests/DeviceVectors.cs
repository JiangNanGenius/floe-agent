using System.Text.Json;
using System.Text.Json.Nodes;
using Floe.Windows.Link.Wire;
using Xunit;

namespace Floe.Windows.Link.Tests;

public class DeviceVectors
{
    [Theory]
    [InlineData("tasks", 12)]
    [InlineData("network", 6)]
    [InlineData("follow", 17)]
    public void Contract(string group, int count)
    {
        var root = new DirectoryInfo(AppContext.BaseDirectory);
        while (root != null && !Directory.Exists(Path.Combine(root.FullName, "docs", "vectors", "device-network-v2"))) root = root.Parent;
        Assert.NotNull(root);
        var doc = JsonNode.Parse(File.ReadAllBytes(Path.Combine(root.FullName, "docs", "vectors", "device-network-v2", group + ".json")))!;
        if (doc["offers"] is { } offers)
        {
            var caps = EnvelopeCodec.DecodeReply(JsonSerializer.SerializeToUtf8Bytes(offers));
            Assert.Equal(2, caps.TaskVersion);
            Assert.Equal(2, caps.NetworkVersion);
            Assert.True(JsonNode.DeepEquals(offers, JsonNode.Parse(EnvelopeCodec.EncodeReply(caps))));
        }
        var cases = doc["cases"]!.AsArray();
        Assert.Equal(count, cases.Count);
        foreach (var c in cases)
        {
            var req = EnvelopeCodec.DecodeRequest(JsonSerializer.SerializeToUtf8Bytes(c!["wireRequest"]));
            Assert.Equal(group != "network" ? EnvelopeOperation.DeviceTask : EnvelopeOperation.DeviceNetwork, req.Operation);
            Assert.True(JsonNode.DeepEquals(c["wireRequest"], JsonNode.Parse(EnvelopeCodec.EncodeRequest(req))));
            var body = group != "network" ? DeviceProtocol.TaskRequest(req.RemotePayload!) : DeviceProtocol.Decode(req.RemotePayload!);
            Assert.True(JsonNode.DeepEquals(c["request"], body));
            if (c["failure"] is { } failure)
            {
                Assert.True(JsonNode.DeepEquals(c["wireResponse"], JsonNode.Parse(EnvelopeCodec.EncodeReply(EnvelopeReply.Failed((string)failure!)))));
                continue;
            }
            var reply = EnvelopeCodec.DecodeReply(JsonSerializer.SerializeToUtf8Bytes(c["wireResponse"]));
            Assert.True(JsonNode.DeepEquals(c["response"], DeviceProtocol.Decode(reply.RemotePayload!)));
            Assert.True(JsonNode.DeepEquals(c["wireResponse"], JsonNode.Parse(EnvelopeCodec.EncodeReply(reply))));
        }
    }
}
