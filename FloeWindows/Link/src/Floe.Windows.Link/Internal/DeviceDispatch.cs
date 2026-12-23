// SPDX-License-Identifier: MPL-2.0
using System.Text.Json.Nodes;
using Floe.Windows.Link.Wire;

namespace Floe.Windows.Link.Internal;

internal sealed partial class LinkEngine
{
    internal long AccessGeneration;
    internal volatile bool ExecutionEnabled = true;
    internal volatile Func<string, JsonObject, Task<JsonObject>>? TaskHost;
    internal Func<string, JsonObject, Task<JsonObject>>? NetworkHost { get; set; }
    internal string Self => RequireStarted().LocalEndpointId;

    private async Task<EnvelopeReply> DispatchDeviceAsync(string peer, EnvelopeRequest request)
    {
        bool task = request.Operation == EnvelopeOperation.DeviceTask;
        var handler = task ? TaskHost : NetworkHost;
        if (handler == null) throw new DeviceFailure("unsupportedVersion");
        if (!IsPairedPeer(peer) || task && !ExecutionEnabled) throw new DeviceFailure("notShared");
        long revision = Interlocked.Read(ref AccessGeneration);
        var input = task ? DeviceProtocol.TaskRequest(request.RemotePayload!) : DeviceProtocol.Decode(request.RemotePayload!);
        var output = await handler(peer, input).ConfigureAwait(false);
        if (revision != Interlocked.Read(ref AccessGeneration)) throw new DeviceFailure("notShared");
        if (_disposed || !IsPairedPeer(peer) || task && !ExecutionEnabled) throw new DeviceFailure("notShared");
        if ((int?)output["version"] != 2 || (string?)output["operation"] != (string?)input["operation"])
            throw new DeviceFailure("invalidResponse");
        return new EnvelopeReply { RemotePayload = DeviceProtocol.Encode(output) };
    }
}
