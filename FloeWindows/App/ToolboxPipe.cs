// SPDX-License-Identifier: MPL-2.0
using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace Floe.Windows;

// Desktop-private tools only. No provider credentials, model configuration or
// user-selected path on the command line. A lost response never triggers replay.
internal sealed class ToolboxPipe(string directory, string operation = "timekeeping")
{
    private Process? host;
    internal bool Connected => host != null;
    private async Task<JsonDocument> Receive(Process child, CancellationToken token)
    {
        using var buffer = new MemoryStream();
        var chunk = new byte[8192];
        while (true)
        {
            int size = await child.StandardOutput.BaseStream.ReadAsync(chunk,token);
            if (size == 0 || buffer.Length + size > (operation switch { "qrRead" => 4096, "checksum" => 4, "scanDocument" or "calculator" => 64, _ => 512 }) * 1024) throw new IOException();
            buffer.Write(chunk,0,size);
            int end = Array.IndexOf(chunk,(byte)10,0,size);
            if (end < 0) continue;
            if (end != size-1) throw new IOException();
            return JsonDocument.Parse(buffer.ToArray(),new() { MaxDepth=12 });
        }
    }

    private async Task Connect(CancellationToken token)
    {
        var start = new ProcessStartInfo(EffortBinding.Host)
        {
            UseShellExecute=false, CreateNoWindow=true, WorkingDirectory=directory,
            RedirectStandardInput=true, RedirectStandardOutput=true, RedirectStandardError=true,
            StandardInputEncoding=new UTF8Encoding(false)
        };
        start.ArgumentList.Add(operation switch
        {
            "qrRead" => "--qr-read",
            "checksum" => "--checksum",
            "calculator" => "--calculator",
            "scanDocument" => "--scan-document",
            "photoMeasure" => "--photo-measure",
            "timekeeping" => "--timekeeping",
            _ => throw new InvalidOperationException()
        });
        start.Environment.Clear();
        if (OperatingSystem.IsWindows())
        {
            start.Environment["SystemRoot"]=Environment.GetEnvironmentVariable("SystemRoot");
            start.Environment["PATH"]=Environment.SystemDirectory;
        }
        start.Environment["TEMP"]=start.Environment["TMP"]=start.Environment["TMPDIR"]=Path.GetTempPath();
        host=Process.Start(start) ?? throw new IOException();
        using var hello=await Receive(host,token);
        var root=hello.RootElement;
        if (operation == "qrRead" && root.EnumerateObject().Count() != 3) throw new IOException();
        if (root.GetProperty("v").GetInt32()!=1 || root.GetProperty("op").GetString()!=operation ||
            root.GetProperty("event").GetString()!="ready") throw new IOException();
    }

    internal async Task<JsonDocument> Exchange(string data, bool connect, CancellationToken token)
    {
        if (host == null)
        {
            if (!connect) throw new IOException();
            await Connect(token);
        }
        if (operation is "checksum" or "qrRead")
        {
            byte[] frame=Encoding.UTF8.GetBytes(data+"\n");
            if (frame.Length>1048576) throw new IOException();
            await host!.StandardInput.BaseStream.WriteAsync(frame,token);
            await host.StandardInput.BaseStream.FlushAsync(token);
            return await Receive(host,token);
        }
        if (Encoding.UTF8.GetByteCount(data)>(operation=="calculator"?8192:4096)) throw new IOException();
        if (operation=="calculator") host!.StandardInput.NewLine="\n";
        await host!.StandardInput.WriteLineAsync(data.AsMemory(),token);
        await host.StandardInput.FlushAsync(token);
        return await Receive(host,token);
    }

    internal async Task Probe(CancellationToken token) => await Connect(token);

    internal async Task Stop()
    {
        if (host is not { } child) return;
        host=null;
        using (child)
        {
            try { child.StandardInput.Close(); } catch (IOException) { }
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(2));
            try { await child.WaitForExitAsync(timeout.Token); }
            catch (OperationCanceledException)
            {
                if (!child.HasExited) child.Kill();
                await child.WaitForExitAsync();
            }
        }
    }
}

internal sealed class ToolboxCapability(string operation)
{
    // The gallery only announces the tool after a content-free greeting.
    private (long Length,long Modified)? verified;
    private Task<bool>? checking;
    private (long,long)? Version()
    {
        try
        {
            var info=new FileInfo(EffortBinding.Host);
            if (info.Exists) return (info.Length,info.LastWriteTimeUtc.Ticks);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
        return null;
    }
    internal bool Available => verified.HasValue && verified==Version();
    internal Task<bool> Check()
    {
        if (Available) return Task.FromResult(true);
        if (checking is { IsCompleted:false }) return checking;
        return checking=Inspect();
    }
    private async Task<bool> Inspect()
    {
        var current=Version();
        if (current==null) return false;
        try
        {
            var probe=new ToolboxPipe(AppContext.BaseDirectory,operation);
            using var deadline=new CancellationTokenSource(TimeSpan.FromSeconds(5));
            try { await probe.Probe(deadline.Token); }
            finally { await probe.Stop(); }
            if (current!=Version()) return false;
            verified=current;
            return true;
        }
        catch (Exception ex) when (ex is not OutOfMemoryException) { return false; }
    }
}
