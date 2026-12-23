// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — line-based unified diff engine.
//
// Two responsibilities:
//   * Compute() renders a unified diff (diff -u subset) between two text
//     versions; ToolHost shows it through the output callback before every
//     mutating workspace write.
//   * Apply() applies a single-file unified diff (diff -u or single-file git
//     diff) all-or-nothing: when any hunk fails, the original text is
//     returned untouched by the caller. Matching uses the stated line
//     position first, then a uniquely matching unchanged/removed context
//     anywhere in the file, mirroring the Floe workspace contract.
//
// Line identity is Ordinal over the exact line bytes including any trailing
// '\r', so CRLF and LF files keep their existing newlines; added lines carry
// the terminator they already have in the patch text or sibling lines.

using System.Text;

namespace Floe.Windows.Host;

public static class UnifiedDiff
{
    public const int DefaultContext = 3;
    private const int SmallRegionLines = 128;

    private readonly struct Line
    {
        public readonly string Text;      // content including any trailing '\r'
        public readonly bool HasNewline;  // false only for a final unterminated line

        public Line(string text, bool hasNewline)
        {
            Text = text;
            HasNewline = hasNewline;
        }
    }

    private enum EditKind { Remove, Add }

    private readonly struct Edit
    {
        public readonly EditKind Kind;
        public readonly int IndexA;
        public readonly int IndexB;

        public Edit(EditKind kind, int indexA, int indexB)
        {
            Kind = kind;
            IndexA = indexA;
            IndexB = indexB;
        }
    }

    // MARK: - Compute

    /// <summary>Renders a unified diff of oldText -> newText for path.</summary>
    public static string Compute(string oldText, string newText, string path, int context = DefaultContext)
    {
        var a = SplitLines(oldText);
        var b = SplitLines(newText);
        var edits = new List<Edit>();
        DiffRange(a, b, 0, a.Count, 0, b.Count, edits);
        edits.Sort(static (x, y) => x.IndexA != y.IndexA ? x.IndexA.CompareTo(y.IndexA) : x.IndexB.CompareTo(y.IndexB));

        var builder = new StringBuilder();
        builder.Append("--- a/").Append(path).Append('\n');
        builder.Append("+++ b/").Append(path).Append('\n');

        var emittedAny = false;
        var index = 0;
        while (index < edits.Count)
        {
            // Group edits separated by at most 2*context unchanged lines.
            var groupEnd = index;
            while (groupEnd + 1 < edits.Count)
            {
                var gapA = edits[groupEnd + 1].IndexA - edits[groupEnd].IndexA;
                if (gapA > context * 2)
                {
                    break;
                }
                groupEnd++;
            }

            var groupStartA = edits[index].IndexA;
            var groupEndA = edits[groupEnd].IndexA;
            var groupStartB = edits[index].IndexB;
            var groupEndB = edits[groupEnd].IndexB;

            var hunkOldStart = Math.Max(0, groupStartA - context);
            var hunkNewStart = Math.Max(0, groupStartB - context);
            var hunkOldEnd = Math.Min(a.Count, groupEndA + context + 1);
            var hunkNewEnd = Math.Min(b.Count, groupEndB + context + 1);

            var oldCount = hunkOldEnd - hunkOldStart;
            var newCount = hunkNewEnd - hunkNewStart;
            builder.Append("@@ -").Append(oldCount == 0 ? hunkOldStart : hunkOldStart + 1);
            if (oldCount != 1)
            {
                builder.Append(',').Append(oldCount);
            }
            builder.Append(" +").Append(newCount == 0 ? hunkNewStart : hunkNewStart + 1);
            if (newCount != 1)
            {
                builder.Append(',').Append(newCount);
            }
            builder.Append(" @@\n");

            var ai = hunkOldStart;
            var bi = hunkNewStart;
            var editCursor = index;
            string? pendingLine = null; // last emitted line, for "\ No newline" markers

            void Emit(string prefix, Line line)
            {
                builder.Append(prefix).Append(line.Text);
                if (line.HasNewline)
                {
                    builder.Append('\n');
                    pendingLine = null;
                }
                else
                {
                    pendingLine = prefix + line.Text;
                }
            }

            void FlushNoNewlineMarker()
            {
                if (pendingLine != null)
                {
                    builder.Append("\\ No newline at end of file\n");
                    pendingLine = null;
                }
            }

            while (ai < hunkOldEnd || bi < hunkNewEnd)
            {
                if (editCursor <= groupEnd && editCursor < edits.Count
                    && edits[editCursor].IndexA == ai && edits[editCursor].IndexB == bi)
                {
                    var edit = edits[editCursor];
                    if (edit.Kind == EditKind.Remove)
                    {
                        FlushNoNewlineMarker();
                        Emit("-", a[edit.IndexA]);
                        ai++;
                    }
                    else
                    {
                        FlushNoNewlineMarker();
                        Emit("+", b[edit.IndexB]);
                        bi++;
                    }
                    editCursor++;
                    continue;
                }
                if (ai < hunkOldEnd && bi < hunkNewEnd && a[ai].Text == b[bi].Text)
                {
                    FlushNoNewlineMarker();
                    Emit(" ", a[ai]);
                    ai++;
                    bi++;
                    continue;
                }
                // Region between edits inside the hunk window.
                FlushNoNewlineMarker();
                Emit(" ", a[ai]);
                ai++;
                bi++;
            }
            FlushNoNewlineMarker();

            emittedAny = true;
            index = groupEnd + 1;
        }

        if (!emittedAny)
        {
            // Identical texts: emit an empty hunk pair so the diff is still
            // a well-formed single-file unified diff.
            var oldCount = Math.Min(a.Count, context);
            var newCount = Math.Min(b.Count, context);
            builder.Append("@@ -").Append(oldCount == 0 ? 0 : 1).Append(',').Append(oldCount)
                .Append(" +").Append(newCount == 0 ? 0 : 1).Append(',').Append(newCount).Append(" @@\n");
            for (var i = 0; i < oldCount; i++)
            {
                builder.Append(' ').Append(a[i].Text).Append('\n');
            }
        }

        return builder.ToString();
    }

    // MARK: - Apply

    public sealed class PatchResult
    {
        public required string Text { get; init; }
        public required int HunksApplied { get; init; }
        public required int LinesAdded { get; init; }
        public required int LinesRemoved { get; init; }
    }

    /// <summary>
    /// Applies a single-file unified diff. Throws HostToolException on any
    /// malformed hunk or mismatched context; the caller keeps the original
    /// bytes, so a failure is always all-or-nothing.
    /// </summary>
    public static PatchResult Apply(string originalText, string patchText)
    {
        var original = SplitLines(originalText);
        var hunks = ParseHunks(patchText);
        if (hunks.Count == 0)
        {
            throw HostToolException.Validation("patch contains no hunks (expected @@ -old[,count] +new[,count] @@ headers)");
        }

        var result = new List<Line>(original);
        var preferCrlf = DetectCrlf(original);
        var linesAdded = 0;
        var linesRemoved = 0;
        var applied = 0;
        var offset = 0; // running new-vs-old position delta from previous hunks

        foreach (var hunk in hunks)
        {
            var position = LocateHunk(result, hunk, offset);
            if (position < 0)
            {
                throw new HostToolException(HostErrorCode.ValidationFailed,
                    $"patch hunk @@ -{hunk.OldStart},{hunk.OldCount} +{hunk.NewStart},{hunk.NewCount} @@ does not match the file at its stated position or at any unique context");
            }
            foreach (var op in hunk.Ops)
            {
                switch (op.Kind)
                {
                    case OpKind.Context:
                        position++;
                        break;
                    case OpKind.Remove:
                        result.RemoveAt(position);
                        linesRemoved++;
                        break;
                    case OpKind.Add:
                        var text = op.Text;
                        if (preferCrlf && !text.EndsWith("\r", StringComparison.Ordinal))
                        {
                            text += "\r";
                        }
                        result.Insert(position, new Line(text, hasNewline: true));
                        position++;
                        linesAdded++;
                        break;
                }
            }
            var statedNext = (hunk.OldStart == 0 ? 0 : hunk.OldStart - 1) + hunk.OldCount;
            offset = position - statedNext;
            applied++;
        }

        var builder = new StringBuilder();
        foreach (var line in result)
        {
            builder.Append(line.Text);
            if (line.HasNewline)
            {
                builder.Append('\n');
            }
        }
        return new PatchResult
        {
            Text = builder.ToString(),
            HunksApplied = applied,
            LinesAdded = linesAdded,
            LinesRemoved = linesRemoved,
        };
    }

    private static bool DetectCrlf(List<Line> lines)
    {
        var withTerminator = 0;
        var crlf = 0;
        foreach (var line in lines)
        {
            if (line.HasNewline)
            {
                withTerminator++;
                if (line.Text.EndsWith("\r", StringComparison.Ordinal))
                {
                    crlf++;
                }
            }
        }
        return crlf * 2 >= withTerminator && withTerminator > 0;
    }

    // MARK: - Hunk model and parsing

    private enum OpKind { Context, Remove, Add }

    private sealed class Op
    {
        public OpKind Kind;
        public string Text = string.Empty;
    }

    private sealed class Hunk
    {
        public int OldStart;
        public int OldCount;
        public int NewStart;
        public int NewCount;
        public List<Op> Ops = new();
    }

    private static List<Hunk> ParseHunks(string patchText)
    {
        var hunks = new List<Hunk>();
        var lines = patchText.Replace("\r\n", "\n").Split('\n');
        Hunk? current = null;
        for (var i = 0; i < lines.Length; i++)
        {
            var line = lines[i];
            if (line.StartsWith("@@ ", StringComparison.Ordinal))
            {
                current = ParseHunkHeader(line);
                hunks.Add(current);
                continue;
            }
            if (current == null)
            {
                // File headers (--- / +++ / index / diff --git) and blank lines
                // are accepted before and between hunks.
                continue;
            }
            if (line.StartsWith("\\ No newline", StringComparison.Ordinal))
            {
                continue; // content comparison is exact; the marker only documents EOF layout
            }
            if (line.Length == 0 && i == lines.Length - 1)
            {
                continue; // trailing newline of the patch itself
            }
            if (line.StartsWith("--- ", StringComparison.Ordinal) || line.StartsWith("+++ ", StringComparison.Ordinal)
                || line.StartsWith("diff ", StringComparison.Ordinal) || line.StartsWith("index ", StringComparison.Ordinal))
            {
                current = null;
                continue;
            }
            if (line == " ")
            {
                current.Ops.Add(new Op { Kind = OpKind.Context, Text = string.Empty });
                continue;
            }
            var op = line[0] switch
            {
                ' ' => OpKind.Context,
                '-' => OpKind.Remove,
                '+' => OpKind.Add,
                _ => throw HostToolException.Validation($"malformed patch line {i + 1}: {line.Substring(0, Math.Min(40, line.Length))}"),
            };
            current.Ops.Add(new Op { Kind = op, Text = line.Substring(1) });
        }

        foreach (var hunk in hunks)
        {
            var context = hunk.Ops.Count(static o => o.Kind == OpKind.Context);
            var removed = hunk.Ops.Count(static o => o.Kind == OpKind.Remove);
            var added = hunk.Ops.Count(static o => o.Kind == OpKind.Add);
            if (context + removed != hunk.OldCount)
            {
                throw HostToolException.Validation(
                    $"hunk header declares {hunk.OldCount} old lines but contains {context} context + {removed} removed");
            }
            if (context + added != hunk.NewCount)
            {
                throw HostToolException.Validation(
                    $"hunk header declares {hunk.NewCount} new lines but contains {context} context + {added} added");
            }
        }
        return hunks;
    }

    private static Hunk ParseHunkHeader(string line)
    {
        // Forms: @@ -a,b +c,d @@  |  @@ -a +c @@  |  @@ -a,b +c,d @@ extra
        var rest = line.Substring(3);
        var end = rest.IndexOf(" @@", StringComparison.Ordinal);
        if (end < 0)
        {
            throw HostToolException.Validation($"malformed hunk header: {line}");
        }
        rest = rest.Substring(0, end);
        var parts = rest.Split(' ');
        if (parts.Length != 2)
        {
            throw HostToolException.Validation($"malformed hunk header: {line}");
        }
        var (oldStart, oldCount) = ParseRange(parts[0], '-', line);
        var (newStart, newCount) = ParseRange(parts[1], '+', line);
        return new Hunk
        {
            OldStart = oldStart,
            OldCount = oldCount,
            NewStart = newStart,
            NewCount = newCount,
        };
    }

    private static (int Start, int Count) ParseRange(string token, char sign, string header)
    {
        if (token.Length < 2 || token[0] != sign)
        {
            throw HostToolException.Validation($"malformed hunk range in header: {header}");
        }
        var body = token.Substring(1);
        var comma = body.IndexOf(',');
        try
        {
            if (comma < 0)
            {
                var single = int.Parse(body, System.Globalization.CultureInfo.InvariantCulture);
                return (single, single == 0 ? 0 : 1);
            }
            var start = int.Parse(body.Substring(0, comma), System.Globalization.CultureInfo.InvariantCulture);
            var count = int.Parse(body.Substring(comma + 1), System.Globalization.CultureInfo.InvariantCulture);
            if (start < 0 || count < 0)
            {
                throw new FormatException("negative range");
            }
            return (start, count);
        }
        catch (Exception ex) when (ex is FormatException or OverflowException or ArgumentNullException)
        {
            throw HostToolException.Validation($"malformed hunk range in header: {header}");
        }
    }

    /// <summary>
    /// Locates a hunk in the current result lines: stated position first,
    /// then a unique match of the removed+context sequence anywhere else.
    /// Returns the 0-based insertion index, or -1 when ambiguous/missing.
    /// </summary>
    private static int LocateHunk(List<Line> lines, Hunk hunk, int offset)
    {
        var pattern = new List<string>();
        foreach (var op in hunk.Ops)
        {
            if (op.Kind != OpKind.Add)
            {
                pattern.Add(op.Text);
            }
        }
        if (pattern.Count == 0)
        {
            // Pure-insertion hunk (old count 0): anchor at the stated line.
            var anchor = hunk.OldStart == 0 ? 0 : hunk.OldStart - 1 + offset;
            return anchor >= 0 && anchor <= lines.Count ? anchor : -1;
        }

        bool MatchesAt(int position)
        {
            if (position < 0 || position + pattern.Count > lines.Count)
            {
                return false;
            }
            for (var i = 0; i < pattern.Count; i++)
            {
                if (lines[position + i].Text != pattern[i])
                {
                    return false;
                }
            }
            return true;
        }

        var stated = hunk.OldStart - 1 + offset;
        if (MatchesAt(stated))
        {
            return stated;
        }
        var match = -1;
        var count = 0;
        for (var p = 0; p + pattern.Count <= lines.Count; p++)
        {
            if (MatchesAt(p))
            {
                match = p;
                count++;
                if (count > 1)
                {
                    return -1; // ambiguous: refuse rather than guess
                }
            }
        }
        return count == 1 ? match : -1;
    }

    // MARK: - Diff core (patience-style anchors + bounded LCS gaps)

    private static List<Line> SplitLines(string text)
    {
        var lines = new List<Line>();
        if (text.Length == 0)
        {
            return lines;
        }
        var start = 0;
        for (var i = 0; i < text.Length; i++)
        {
            if (text[i] == '\n')
            {
                lines.Add(new Line(text.Substring(start, i - start), hasNewline: true));
                start = i + 1;
            }
        }
        if (start < text.Length)
        {
            lines.Add(new Line(text.Substring(start), hasNewline: false));
        }
        return lines;
    }

    private static void DiffRange(List<Line> a, List<Line> b, int a0, int a1, int b0, int b1, List<Edit> edits)
    {
        var matches = MatchAnchors(a, b, a0, a1, b0, b1);
        var ai = a0;
        var bi = b0;
        foreach (var (ma, mb) in matches)
        {
            EmitGap(a, b, ai, ma, bi, mb, edits);
            ai = ma + 1;
            bi = mb + 1;
        }
        EmitGap(a, b, ai, a1, bi, b1, edits);
    }

    private static void EmitGap(List<Line> a, List<Line> b, int a0, int a1, int b0, int b1, List<Edit> edits)
    {
        var na = a1 - a0;
        var nb = b1 - b0;
        if (na == 0 && nb == 0)
        {
            return;
        }
        if (na == 0)
        {
            for (var j = b0; j < b1; j++)
            {
                edits.Add(new Edit(EditKind.Add, a0, j));
            }
            return;
        }
        if (nb == 0)
        {
            for (var i = a0; i < a1; i++)
            {
                edits.Add(new Edit(EditKind.Remove, i, b0));
            }
            return;
        }
        if ((long)na * nb <= (long)SmallRegionLines * SmallRegionLines)
        {
            LcsGap(a, b, a0, a1, b0, b1, edits);
            return;
        }
        // Large unmatched region: avoid quadratic cost; emit replace-all.
        for (var i = a0; i < a1; i++)
        {
            edits.Add(new Edit(EditKind.Remove, i, b0));
        }
        for (var j = b0; j < b1; j++)
        {
            edits.Add(new Edit(EditKind.Add, a0, j));
        }
    }

    private static void LcsGap(List<Line> a, List<Line> b, int a0, int a1, int b0, int b1, List<Edit> edits)
    {
        var na = a1 - a0;
        var nb = b1 - b0;
        var dp = new int[na + 1, nb + 1];
        for (var i = na - 1; i >= 0; i--)
        {
            for (var j = nb - 1; j >= 0; j--)
            {
                dp[i, j] = a[a0 + i].Text == b[b0 + j].Text
                    ? dp[i + 1, j + 1] + 1
                    : Math.Max(dp[i + 1, j], dp[i, j + 1]);
            }
        }
        var x = 0;
        var y = 0;
        while (x < na && y < nb)
        {
            if (a[a0 + x].Text == b[b0 + y].Text)
            {
                x++;
                y++;
            }
            else if (dp[x + 1, y] >= dp[x, y + 1])
            {
                edits.Add(new Edit(EditKind.Remove, a0 + x, b0 + y));
                x++;
            }
            else
            {
                edits.Add(new Edit(EditKind.Add, a0 + x, b0 + y));
                y++;
            }
        }
        while (x < na)
        {
            edits.Add(new Edit(EditKind.Remove, a0 + x, b0 + y));
            x++;
        }
        while (y < nb)
        {
            edits.Add(new Edit(EditKind.Add, a0 + x, b0 + y));
            y++;
        }
    }

    /// <summary>
    /// Finds matching anchors: lines occurring exactly once on both sides,
    /// reduced to an increasing subsequence (patience diff anchors).
    /// </summary>
    private static List<(int A, int B)> MatchAnchors(List<Line> a, List<Line> b, int a0, int a1, int b0, int b1)
    {
        var countA = new Dictionary<string, int>(StringComparer.Ordinal);
        var countB = new Dictionary<string, int>(StringComparer.Ordinal);
        for (var i = a0; i < a1; i++)
        {
            countA[a[i].Text] = countA.TryGetValue(a[i].Text, out var c) ? c + 1 : 1;
        }
        for (var j = b0; j < b1; j++)
        {
            countB[b[j].Text] = countB.TryGetValue(b[j].Text, out var c) ? c + 1 : 1;
        }

        var candidates = new List<(int A, int B)>();
        var seenB = new Dictionary<string, int>(StringComparer.Ordinal);
        for (var j = b0; j < b1; j++)
        {
            if (countB[b[j].Text] == 1)
            {
                seenB[b[j].Text] = j;
            }
        }
        for (var i = a0; i < a1; i++)
        {
            var text = a[i].Text;
            if (countA[text] == 1 && seenB.TryGetValue(text, out var j) && countB[text] == 1)
            {
                candidates.Add((i, j));
            }
        }

        // Longest increasing subsequence over B positions (strictly increasing
        // keeps matched lines ordered and non-crossing).
        var result = new List<(int A, int B)>();
        if (candidates.Count > 0)
        {
            var tails = new List<int>();
            var previous = new int[candidates.Count];
            var positions = new List<int>();
            for (var k = 0; k < candidates.Count; k++)
            {
                var bPos = candidates[k].B;
                var lo = 0;
                var hi = tails.Count;
                while (lo < hi)
                {
                    var mid = (lo + hi) / 2;
                    if (candidates[tails[mid]].B < bPos)
                    {
                        lo = mid + 1;
                    }
                    else
                    {
                        hi = mid;
                    }
                }
                if (lo > 0)
                {
                    previous[k] = tails[lo - 1];
                }
                else
                {
                    previous[k] = -1;
                }
                if (lo == tails.Count)
                {
                    tails.Add(k);
                }
                else
                {
                    tails[lo] = k;
                }
                positions.Add(k);
            }
            var chain = new List<int>();
            var cursor = tails[tails.Count - 1];
            while (cursor >= 0)
            {
                chain.Add(cursor);
                cursor = previous[cursor];
            }
            chain.Reverse();
            foreach (var k in chain)
            {
                result.Add(candidates[k]);
            }
        }
        return result;
    }
}
