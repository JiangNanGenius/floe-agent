// SPDX-License-Identifier: MPL-2.0
using Microsoft.Data.Sqlite;
using System.Text.RegularExpressions;

namespace Floe.Windows;

internal sealed record BodyHit(long Sequence, int Block, int Offset, string Snippet);

internal sealed partial class Store
{
    internal long ExternalRevision()
    {
        using var external = Cmd("PRAGMA data_version");
        return (long)external.ExecuteScalar()!;
    }

    // Use a separate, read-only connection. Never construct another Store (startup recovery writes).
    internal static Dictionary<string, BodyHit> FindBodies(string directory, string[] owners,
        string terms, string placeholder, CancellationToken token)
    {
        Dictionary<string, BodyHit> result = [];
        using var read = new SqliteConnection(new SqliteConnectionStringBuilder
        {
            DataSource = Path.Combine(directory, "desktop.sqlite"), Mode = SqliteOpenMode.ReadOnly,
            Pooling = false, DefaultTimeout = 1
        }.ToString());
        read.Open();
        using var command = read.CreateCommand();
        command.CommandText = """
            SELECT seq,role,CASE WHEN a.seq IS NULL THEN content END,summary
            FROM messages m LEFT JOIN attachment_summaries a USING(seq)
            WHERE m.owner=@owner AND role IN ('user','assistant') ORDER BY seq
            """;
        var owner = command.Parameters.Add("@owner", SqliteType.Text);
        foreach (var id in owners)
        {
            token.ThrowIfCancellationRequested();
            owner.Value = id;
            using var rows = command.ExecuteReader();
            while (rows.Read())
            {
                token.ThrowIfCancellationRequested();
                var message = DisplayMessage(rows.GetValue(1) as string, rows.GetValue(2) as string, rows.GetValue(3));
                var blocks = Workbench.VisibleTaskText(message, placeholder);
                for (int i = 0; i < blocks.Count; i++)
                {
                    var value = blocks[i];
                    int at = value.IndexOf(terms, StringComparison.OrdinalIgnoreCase);
                    if (at < 0) continue;
                    result.Add(id, new(rows.GetInt64(0), i, at, Snippet(value, at, terms.Length)));
                    break;
                }
                if (result.ContainsKey(id)) break;
            }
        }
        return result;
    }

    private static string Snippet(string value, int at, int length)
    {
        int start = Math.Max(0, at - 14), end = Math.Min(value.Length, at + Math.Min(length, 64) + 32);
        if (char.IsLowSurrogate(value[start]) && start > 0) start--;
        if (end < value.Length && char.IsLowSurrogate(value[end])) end++;
        return (start > 0 ? "…" : "") + Regex.Replace(value[start..end], @"\s+", " ").Trim() +
            (end < value.Length ? "…" : "");
    }
}

internal sealed partial class Workbench
{
    // Only the local task list consumes these projections. No persisted index or remote API.
    private sealed record SearchOwner(Conversation Task, long Tail, DeviceOrigin? Origin);
    private sealed class TaskSearch(string query, SearchOwner[] owners, string placeholder, long revision)
    {
        internal readonly string Query = query;
        internal readonly SearchOwner[] Owners = owners;
        internal readonly string Placeholder = placeholder;
        internal readonly long Revision = revision;
        internal readonly CancellationTokenSource Stop = new();
        internal Dictionary<string, BodyHit>? Hits;
        internal bool Failed;
    }
    private TaskSearch? sidebarSearch, centerSearch;
    private BatchScope? returnToResults;

    private static void CancelSearch(ref TaskSearch? pending)
    {
        pending?.Stop.Cancel();
        pending = null;
    }

    private bool FilterByMessage(List<Conversation> tasks, string terms, Dictionary<string,long> tails,
        ref TaskSearch? pending)
    {
        if (terms.Length == 0)
        {
            CancelSearch(ref pending);
            return true;
        }
        var owners = tasks.Select(t => new SearchOwner(t, tails[t.Id], origins.GetValueOrDefault(t.Id))).ToArray();
        var revision = db.ExternalRevision();
        var placeholder = T("[凭据]", "[Credential]");
        if (pending == null || pending.Query != terms || pending.Revision != revision ||
            pending.Placeholder != placeholder || !pending.Owners.SequenceEqual(owners))
        {
            CancelSearch(ref pending);
            pending = new(terms, owners, placeholder, revision);
            _ = SearchMessages(pending);
        }
        if (pending.Hits is not { } hits) return false;
        tasks.RemoveAll(t => !TaskTitle(t.Title, placeholder).Contains(terms, StringComparison.OrdinalIgnoreCase) && !hits.ContainsKey(t.Id));
        return true;
    }

    private async Task SearchMessages(TaskSearch request)
    {
        var token = request.Stop.Token;
        var directory = db.DirectoryPath;
        try
        {
            await Task.Delay(65, token);
            request.Hits = await Task.Run(() => Store.FindBodies(directory,
                request.Owners.Where(o => o.Origin?.Revoked != true).Select(o => o.Task.Id).ToArray(),
                request.Query, request.Placeholder, token), token);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
        catch (Exception ex) when (ex is SqliteException or IOException or InvalidOperationException or ArgumentException)
        {
            request.Hits = [];
            request.Failed = true;
        }
        if (Exiting || closing || token.IsCancellationRequested) return;
        if (request == centerSearch && inCenter && request.Query == centerQuery.Text?.Trim() ||
            request == sidebarSearch && request.Query == search.Text?.Trim()) LoadThreads(request);
    }
}
