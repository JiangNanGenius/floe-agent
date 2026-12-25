// SPDX-License-Identifier: MPL-2.0
using System.Text.Json;

namespace Floe.Windows;

// Swift owns the points and all measurements. One client per open toolbox.
internal sealed class PhotoSession : IAsyncDisposable
{
    internal sealed record XY(double X,double Y);
    internal sealed record Transform(double Scale,XY Offset);
    internal sealed record Handle(Guid Id,XY Position,string Role);
    internal sealed record Primitive(string Kind,string Role,XY A,XY? B,string? Text);
    internal sealed record Labels(string? LengthMeters,string? MetersPerPixel,string? Total,
        string? Area,string[]? SegmentLengths,string[]? Angles);
    internal sealed record Frame(Guid ImageID,string Mode,string Unit,Transform Transform,Handle[] ReferencePoints,
        Handle[] Vertices,bool HasCalibration,Labels Labels,Primitive[] Primitives,bool CanExportPNG,bool CanExportCSV,string? Csv);
    internal sealed class Rejected(string reason) : Exception { internal string Reason => reason; }
    private static readonly JsonSerializerOptions Json=new(JsonSerializerDefaults.Web);
    private readonly ToolboxPipe pipe=new(AppContext.BaseDirectory,"photoMeasure");
    private readonly SemaphoreSlim gate=new(1);
    private bool disposed;

    private static readonly ToolboxCapability Capability=new("photoMeasure");
    internal static bool Available => Capability.Available;
    internal static Task<bool> Check() => Capability.Check();

    internal async Task<Frame> Send(string op,Guid imageID,object? values=null)
    {
        if (!gate.Wait(0)) throw new InvalidOperationException();
        try
        {
            if (disposed) throw new ObjectDisposedException(nameof(PhotoSession));
            using var deadline=new CancellationTokenSource(TimeSpan.FromSeconds(5));
            var fields=values==null ? new Dictionary<string,object>() :
                JsonSerializer.SerializeToElement(values).EnumerateObject().ToDictionary(p=>p.Name,p=>(object)p.Value);
            fields.Add("op",op);
            fields.Add("imageID",imageID);
            using var doc=await pipe.Exchange(JsonSerializer.Serialize(fields),op=="image",deadline.Token);
            if (doc.RootElement.TryGetProperty("error",out var error)) throw new Rejected(error.GetString()??"invalid");
            var f=doc.RootElement.Deserialize<Frame>(Json) ?? throw new IOException();
            if (f.ImageID!=imageID || f.Transform.Scale<=0 || f.ReferencePoints.Length>2 ||
                f.Vertices.Length>64 || f.Primitives.Length>256 || (op=="csv")!=(f.Csv!=null) ||
                f.HasCalibration!=(f.Labels.LengthMeters!=null && f.Labels.MetersPerPixel!=null))
                throw new IOException();
            return f;
        }
        catch (Rejected) { throw; }
        catch { await pipe.Stop(); throw; }
        finally { gate.Release(); }
    }

    public async ValueTask DisposeAsync()
    {
        disposed=true;
        await gate.WaitAsync();
        try { await pipe.Stop(); }
        finally { gate.Release(); }
    }
}
