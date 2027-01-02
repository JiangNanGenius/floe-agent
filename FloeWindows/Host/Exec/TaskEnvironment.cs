// SPDX-License-Identifier: MPL-2.0
using System.Diagnostics;

namespace Floe.Windows.Host;

// Child-process defaults only. Explicit package-manager switches and the
// reviewed command environment still take precedence. Never edit global settings.
public static class TaskEnvironment
{
    public static void Apply(ProcessStartInfo start, string dataRoot)
    {
        var cache = Path.Combine(dataRoot,"Cache");
        var temp = Path.Combine(cache,"Temp");
        if (Path.Exists(cache) && File.GetAttributes(cache).HasFlag(FileAttributes.ReparsePoint) ||
            Path.Exists(temp) && File.GetAttributes(temp).HasFlag(FileAttributes.ReparsePoint))
            throw new IOException("Cache folder unavailable.");
        Directory.CreateDirectory(temp);
        var env = start.Environment;
        env["TEMP"] = env["TMP"] = env["TMPDIR"] = temp;
        env["PIP_CACHE_DIR"] = Path.Combine(cache,"pip");
        env["UV_CACHE_DIR"] = Path.Combine(cache,"uv");
        env["npm_config_cache"] = Path.Combine(cache,"npm");
        env["YARN_CACHE_FOLDER"] = Path.Combine(cache,"yarn");
        env["NUGET_PACKAGES"] = Path.Combine(cache,"nuget");
        env["NUGET_HTTP_CACHE_PATH"] = Path.Combine(cache,"nuget-http");
        env["GOMODCACHE"] = Path.Combine(cache,"go-modules");
        env["GOCACHE"] = Path.Combine(cache,"go-build");
        env["GRADLE_USER_HOME"] = Path.Combine(cache,"gradle");
        env["HF_HUB_CACHE"] = Path.Combine(cache,"huggingface");
        env["PLAYWRIGHT_BROWSERS_PATH"] = Path.Combine(cache,"playwright");
    }
}
