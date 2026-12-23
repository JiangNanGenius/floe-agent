// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — mutating workspace tools.
// workspace.createFile / workspace.writeFile / workspace.applyPatch.
//
// Contract shared by all three:
//   * paths resolve through WorkspaceGuard (junction/symlink escape checks);
//   * writes are atomic (temp file in the target directory + move), so a
//     crash or cancellation can never leave a partially written file;
//   * a unified diff of old -> new is pushed through the ToolHost output
//     callback before the commit (diff shown prewrite);
//   * every commit records an undo entry (UndoLog) restorable via
//     workspace.undo;
//   * mtime+sha256 conflict detection via expectedSHA256 / expectedMtime.

namespace Floe.Windows.Host;

public static class WorkspaceWriteTools
{
    // MARK: - workspace.createFile

    public static string CreateFile(WorkspaceGuard guard, UndoLog undo, Action<string> output, JsonArgs args, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        var relative = args.RequiredString("path");
        var content = args.RequiredString("content");
        var overwrite = args.OptionalBool("overwrite");

        var full = guard.Resolve(relative, allowMissingLeaf: true);
        var exists = File.Exists(full);
        byte[]? before = null;
        if (exists)
        {
            if (!overwrite)
            {
                throw new HostToolException(HostErrorCode.AlreadyExists,
                    $"file already exists: {relative}. Pass overwrite=true to replace it, or use workspace.writeFile for updates");
            }
            before = File.ReadAllBytes(full);
        }

        var after = Utf8Text.Encode(content);
        EnforceWriteBound(after.Length);
        var relativeDisplay = guard.DisplayRelative(full);
        if (before != null)
        {
            var oldText = Utf8Text.DecodePage(before);
            output(UnifiedDiff.Compute(oldText, content, relativeDisplay));
        }
        Commit(guard, full, after);
        undo.Push(relativeDisplay, exists ? "write" : "create", before, after);
        return $"{(exists ? "written" : "created")}={relativeDisplay} bytes={after.Length} sha256={Utf8Text.Sha256Hex(after)} mtime={MtimeSeconds(full)}";
    }

    // MARK: - workspace.writeFile

    public static string WriteFile(WorkspaceGuard guard, UndoLog undo, Action<string> output, JsonArgs args, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        var relative = args.RequiredString("path");
        var content = args.RequiredString("content");
        var expectedSha = args.OptionalString("expectedSHA256");
        var expectedMtime = args.OptionalDouble("expectedMtime");

        var full = guard.Resolve(relative, allowMissingLeaf: false);
        if (!File.Exists(full))
        {
            throw HostToolException.NotFound($"file not found: {relative}. Use workspace.createFile for new files");
        }
        var before = File.ReadAllBytes(full);
        CheckExpected(full, before, expectedSha, expectedMtime);

        var after = Utf8Text.Encode(content);
        EnforceWriteBound(after.Length);
        var relativeDisplay = guard.DisplayRelative(full);
        output(UnifiedDiff.Compute(Utf8Text.DecodePage(before), content, relativeDisplay));
        Commit(guard, full, after);
        undo.Push(relativeDisplay, "write", before, after);
        return $"written={relativeDisplay} bytes={after.Length} sha256={Utf8Text.Sha256Hex(after)} mtime={MtimeSeconds(full)}";
    }

    // MARK: - workspace.applyPatch

    public static string ApplyPatch(WorkspaceGuard guard, UndoLog undo, Action<string> output, JsonArgs args, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        var relative = args.RequiredString("path");
        var patch = args.RequiredString("patch");
        var expectedSha = args.OptionalString("expectedSHA256");

        var full = guard.Resolve(relative, allowMissingLeaf: false);
        if (!File.Exists(full))
        {
            throw HostToolException.NotFound($"file not found: {relative}");
        }
        var before = File.ReadAllBytes(full);
        CheckExpectedSha(before, expectedSha);
        var patchBytes = Utf8Text.Encode(patch);
        if (patchBytes.Length > FloeLimits.MaxPatchBytes)
        {
            throw new HostToolException(HostErrorCode.TooLarge,
                $"patch exceeds the {FloeLimits.MaxPatchBytes}-byte limit");
        }

        var oldText = Utf8Text.DecodePage(before);
        var result = UnifiedDiff.Apply(oldText, patch);
        var after = Utf8Text.Encode(result.Text);
        EnforceWriteBound(after.Length);

        var relativeDisplay = guard.DisplayRelative(full);
        output(UnifiedDiff.Compute(oldText, result.Text, relativeDisplay));
        Commit(guard, full, after);
        undo.Push(relativeDisplay, "patch", before, after);
        return $"patched={relativeDisplay} hunks={result.HunksApplied} added={result.LinesAdded} removed={result.LinesRemoved} sha256={Utf8Text.Sha256Hex(after)} mtime={MtimeSeconds(full)}";
    }

    // MARK: - Shared

    private static void EnforceWriteBound(int bytes)
    {
        if (bytes > FloeLimits.MaxWriteBytes)
        {
            throw new HostToolException(HostErrorCode.TooLarge,
                $"content exceeds the {FloeLimits.MaxWriteBytes}-byte text write limit");
        }
    }

    private static void CheckExpected(string fullPath, byte[] before, string? expectedSha, double? expectedMtime)
    {
        CheckExpectedSha(before, expectedSha);
        if (expectedMtime.HasValue)
        {
            if (!double.IsFinite(expectedMtime.Value) || expectedMtime.Value < 0)
            {
                throw HostToolException.Validation("expectedMtime must be finite and >= 0");
            }
            var actual = MtimeSeconds(fullPath);
            if (Math.Abs(actual - expectedMtime.Value) > 0.001)
            {
                throw HostToolException.Conflict($"mtime {expectedMtime.Value}", $"mtime {actual}");
            }
        }
    }

    private static void CheckExpectedSha(byte[] before, string? expectedSha)
    {
        if (expectedSha == null)
        {
            return;
        }
        var trimmed = expectedSha.Trim();
        if (trimmed.Length != 64 || !trimmed.All(static c => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')))
        {
            throw HostToolException.Validation("expectedSHA256 must be a 64-digit hexadecimal SHA-256 digest");
        }
        var actual = Utf8Text.Sha256Hex(before);
        if (!actual.Equals(trimmed, StringComparison.OrdinalIgnoreCase))
        {
            throw HostToolException.Conflict($"sha256 {trimmed}", $"sha256 {actual}");
        }
    }

    /// <summary>Temp-file + move atomic commit, re-verifying the chain first.</summary>
    public static void Commit(WorkspaceGuard guard, string fullPath, byte[] bytes)
    {
        guard.EnsureChainCheckForCommit(fullPath);
        var directory = Path.GetDirectoryName(fullPath)!;
        Directory.CreateDirectory(directory);
        var temp = Path.Combine(directory, ".floe-" + Guid.NewGuid().ToString("N") + ".tmp");
        try
        {
            File.WriteAllBytes(temp, bytes);
            File.Move(temp, fullPath, overwrite: true);
        }
        catch (IOException ex)
        {
            throw new HostToolException(HostErrorCode.Conflict,
                $"cannot write file (it may be in use): {fullPath}: {ex.Message}");
        }
        finally
        {
            try
            {
                if (File.Exists(temp))
                {
                    File.Delete(temp);
                }
            }
            catch (IOException)
            {
                // best effort cleanup
            }
        }
    }

    public static double MtimeSeconds(string fullPath)
    {
        return File.GetLastWriteTimeUtc(fullPath)
            .Subtract(DateTime.UnixEpoch)
            .TotalSeconds;
    }
}
