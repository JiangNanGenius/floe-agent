// SPDX-License-Identifier: MPL-2.0
using Microsoft.Data.Sqlite;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Floe.Windows;

internal record ModelProfile(string Id, string Name, string BaseUrl, string Model, string Provider,
    bool Tools = true, bool Vision = false, int ContextTokens = 128000, int MaxOutputTokens = 0,
    bool OmitReasoningParameters = false, bool Enabled = true, bool HiddenFromPicker = false)
{
    [System.Text.Json.Serialization.JsonIgnore]
    internal bool Primary => Enabled && !HiddenFromPicker;
}
internal sealed class Preferences
{
    public List<ModelProfile> Models { get; set; } = [];
    public string? Selected { get; set; }
    public string AmbientEffects { get; set; } = "auto";
    public string DailyTheme { get; set; } = "floe";
    public bool HolidayEffects { get; set; } = true;
    public string Theme { get; set; } = "System";
    public bool Chinese { get; set; } = System.Globalization.CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "zh";
    public bool ApprovalThinking { get; set; }
    public string? ApprovalModel { get; set; }
    public FilePolicy DefaultFilePolicy { get; set; } = FilePolicy.Ask;
    public string SearchEndpoint { get; set; } = "";
    public string Extensions { get; set; } = ExtensionDraft.Empty;
    public string PausedExtensions { get; set; } = ExtensionDraft.Empty;
    public bool Notifications { get; set; } = true;
    public bool Tray { get; set; } = true;
    private string defaultMode = "agent";
    public string DefaultMode
    {
        get => defaultMode;
        set => defaultMode = value is "plan" or "chat" ? value : "agent";
    }
    public bool AutoCheckUpdates { get; set; } = true;
    internal Preferences CopyForSettings() => (Preferences)MemberwiseClone();
    public bool QueueByDefault { get; set; } = true;
    public bool Bridge { get; set; }
    public bool Executor { get; set; }
    public bool Center { get; set; }
    public bool Forwarder { get; set; }
    public bool AcrossNetworks { get; set; }
    public string? CustomRelay { get; set; }
    public string? Primary { get; set; }
    public string? Backup { get; set; }
    public HashSet<string> Members { get; set; } = [];
    public HashSet<string> ForwardPeers { get; set; } = [];
    public long LastCheck { get; set; }
    public long PortableLastCheck { get; set; }
    public string? PortableSetupDismissed { get; set; }
    public ModelProfile? Current() => Models.Find(m => m.Id == Selected && m.Primary);
    public string T(string zh, string en) => Chinese ? zh : en;
}
internal record Conversation(string Id, string Title, string Root, string Mode, long Updated,
    string? Run = null, string? Outcome = null);
internal record AttachmentSummary(string Text, string[] Names);
internal record Message(string Role, string Content, string[]? Images = null, AttachmentSummary? Attachments = null)
{
    // In-memory handoff to the local store only. Never serialized into model or device requests.
    [System.Text.Json.Serialization.JsonIgnore]
    internal HistoryFile?[]? LocalFiles { get; init; }
}

// The application dispatcher owns the sole writer. Searches use short-lived read-only connections.
// The host transcript is also the history supplied to a newly spawned Swift process.
internal sealed partial class Store : IDisposable
{
    internal readonly string DirectoryPath;
    private readonly SqliteConnection db;
    public Store(string path)
    {
        DirectoryPath = Directory.CreateDirectory(path).FullName;
        db = new SqliteConnection(new SqliteConnectionStringBuilder
        {
            DataSource = Path.Combine(path, "desktop.sqlite"),
            Pooling = false,
            ForeignKeys = true
        }.ToString());
        db.Open();
        Exec("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=FULL;
        PRAGMA secure_delete=ON;
        CREATE TABLE IF NOT EXISTS device_grants(peer TEXT,project TEXT,grant_id TEXT UNIQUE,root TEXT,stamp INTEGER,files INTEGER,
          PRIMARY KEY(peer,project), UNIQUE(peer,root));
        CREATE TABLE IF NOT EXISTS device_receipts(peer TEXT,op TEXT,project TEXT,grant_id TEXT,fingerprint TEXT,reply TEXT, PRIMARY KEY(peer,op));
        CREATE TABLE IF NOT EXISTS device_owners(owner TEXT REFERENCES threads(id) ON DELETE CASCADE,run TEXT,peer TEXT,project TEXT,
          PRIMARY KEY(owner,run));
        CREATE TABLE IF NOT EXISTS device_runs(owner TEXT REFERENCES threads(id) ON DELETE CASCADE,run TEXT,first_seq INTEGER,
          PRIMARY KEY(owner,run));
        CREATE TRIGGER IF NOT EXISTS erase_device_ownership AFTER DELETE ON device_grants
          BEGIN DELETE FROM device_owners WHERE peer=OLD.peer AND project=OLD.project; END;
        CREATE TRIGGER IF NOT EXISTS erase_receipts AFTER DELETE ON device_grants
          BEGIN DELETE FROM device_receipts WHERE grant_id=OLD.grant_id; END;
        CREATE TABLE IF NOT EXISTS recent_files(seq INTEGER PRIMARY KEY,root TEXT NOT NULL,
          stamp INTEGER NOT NULL,relative TEXT NOT NULL, UNIQUE(root,relative));
        CREATE TABLE IF NOT EXISTS preferences(k TEXT PRIMARY KEY,v TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS threads(id TEXT PRIMARY KEY,title TEXT,root TEXT,mode TEXT,updated INTEGER,run TEXT,outcome TEXT);
        CREATE TABLE IF NOT EXISTS composer_drafts(
          slot TEXT PRIMARY KEY,owner TEXT REFERENCES threads(id) ON DELETE CASCADE,body BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS unsent_drafts(
          seq INTEGER PRIMARY KEY AUTOINCREMENT,id TEXT UNIQUE NOT NULL,scope TEXT NOT NULL,saved INTEGER NOT NULL,body BLOB NOT NULL);
        CREATE INDEX IF NOT EXISTS unsent_by_scope ON unsent_drafts(scope,saved DESC,seq DESC);
        CREATE TABLE IF NOT EXISTS file_reviews(slot TEXT PRIMARY KEY,owner TEXT REFERENCES threads(id) ON DELETE CASCADE);
        CREATE TABLE IF NOT EXISTS task_moves(owner TEXT PRIMARY KEY REFERENCES threads(id) ON DELETE CASCADE,
           revision INTEGER NOT NULL,root TEXT NOT NULL,stamp INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS history_flags(owner TEXT PRIMARY KEY REFERENCES threads(id) ON DELETE CASCADE,kind TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS messages(seq INTEGER PRIMARY KEY,owner TEXT REFERENCES threads(id) ON DELETE CASCADE,role TEXT,content TEXT,images TEXT);
        CREATE TABLE IF NOT EXISTS attachment_summaries(
            seq INTEGER PRIMARY KEY REFERENCES messages(seq) ON DELETE CASCADE, summary TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS history_files(
            seq INTEGER PRIMARY KEY REFERENCES messages(seq) ON DELETE CASCADE, data BLOB NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS web_runs(owner TEXT PRIMARY KEY REFERENCES threads(id) ON DELETE CASCADE,run TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS web_bindings(owner TEXT PRIMARY KEY REFERENCES web_runs(owner) ON DELETE CASCADE,
          run TEXT NOT NULL,operation TEXT UNIQUE NOT NULL,project TEXT NOT NULL,root TEXT NOT NULL,stamp INTEGER NOT NULL,files INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS composer_effort(
            slot TEXT NOT NULL,binding TEXT NOT NULL,level TEXT NOT NULL,
            owner TEXT REFERENCES threads(id) ON DELETE CASCADE,PRIMARY KEY(slot,binding));
        CREATE TABLE IF NOT EXISTS run_effort(
            owner TEXT PRIMARY KEY REFERENCES threads(id) ON DELETE CASCADE,
            run TEXT NOT NULL,binding TEXT NOT NULL,mode TEXT NOT NULL,level TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS transcript ON messages(owner,seq);
        CREATE INDEX IF NOT EXISTS last_checklist ON messages(owner,seq) WHERE role='checklist';
        CREATE TABLE IF NOT EXISTS operations(peer TEXT,op TEXT,PRIMARY KEY(peer,op));
        UPDATE threads SET outcome='interrupted' WHERE outcome='running';
        """);
        PreparePlanReviews();
        PrepareGoals();
        InitializeDeviceHistory();
        InitializeFollowUps();
        InitializeProgress();
        PrepareInspector();
        PreparePromptSources();
    }
    private SqliteCommand Cmd(string sql, params object?[] args)
    {
        var cmd = db.CreateCommand();
        cmd.CommandText = sql;
        for (int i = 0; i < args.Length; i++) cmd.Parameters.AddWithValue($"@p{i}", args[i] ?? DBNull.Value);
        return cmd;
    }
    private int Exec(string sql, params object?[] args)
    {
        using var cmd = Cmd(sql, args); return cmd.ExecuteNonQuery();
    }
    private string? Get(string k)
    {
        using var cmd = Cmd("SELECT v FROM preferences WHERE k=@p0", k);
        return cmd.ExecuteScalar() as string;
    }
    private void Set(string k, string v) =>
        Exec("INSERT OR REPLACE INTO preferences VALUES (@p0,@p1)", k, v);
    public Preferences Load() => JsonSerializer.Deserialize<Preferences>(Get("settings") ?? "{}")!;
    public void Save(Preferences p) => Set("settings", JsonSerializer.Serialize(p));
    internal bool HasKey(string id) => !string.IsNullOrEmpty(Get("key/" + id));
    public string Key(string id)
    {
        if (Get("key/" + id) is not { } encoded) return "";
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException();
        return Encoding.UTF8.GetString(ProtectedData.Unprotect(Convert.FromBase64String(encoded),
            Encoding.UTF8.GetBytes(id), DataProtectionScope.CurrentUser));
    }
    public void SaveKey(string id, string? key)
    {
        if (string.IsNullOrEmpty(key)) { Exec("DELETE FROM preferences WHERE k=@p0", "key/" + id); return; }
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException();
        Set("key/" + id, Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes(key),
            Encoding.UTF8.GetBytes(id), DataProtectionScope.CurrentUser)));
    }
    public List<Conversation> Threads(string search = "", Dictionary<string,long>? tails = null)
    {
        // Messages are append-only. One indexed seek per conversation when searching;
        // drafts, selection and preferences do not change transcript ownership.
        using var cmd = Cmd(tails == null ? "SELECT * FROM threads ORDER BY updated DESC,rowid DESC" : """
            SELECT t.*, (SELECT coalesce(max(seq),0) FROM messages WHERE owner=t.id)
            FROM threads t ORDER BY t.updated DESC,t.rowid DESC
            """);
        using var r = cmd.ExecuteReader();
        List<Conversation> result = [];
        while (r.Read())
        {
            result.Add(new(r.GetString(0), r.GetString(1), r.GetString(2), r.GetString(3),
                r.GetInt64(4), r.IsDBNull(5) ? null : r.GetString(5), r.IsDBNull(6) ? null : r.GetString(6)));
            tails?.Add(result[^1].Id, r.GetInt64(r.FieldCount - 1));
        }
        if (search.Length != 0)
        {
            var origins = DeviceOrigins(out _);
            var owners = result.Where(t => origins.GetValueOrDefault(t.Id)?.Revoked != true).Select(t => t.Id).ToArray();
            var hits = FindBodies(DirectoryPath, owners, search, "[Credential]", CancellationToken.None);
            result.RemoveAll(t => !Workbench.TaskTitle(t.Title, "[Credential]").Contains(search, StringComparison.OrdinalIgnoreCase) && !hits.ContainsKey(t.Id));
        }
        return result;
    }
    public static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
    public Conversation New(string title, string root, string mode)
    {
        var item = new Conversation(Guid.NewGuid().ToString(), title, root, mode, Now);
        Put(item); return item;
    }
    public void Put(Conversation t) => Exec("""
        INSERT INTO threads VALUES (@p0,@p1,@p2,@p3,@p4,@p5,@p6)
        ON CONFLICT(id) DO UPDATE SET title=excluded.title,root=excluded.root,mode=excluded.mode,
        updated=excluded.updated,run=excluded.run,outcome=excluded.outcome
        """, t.Id, t.Title, t.Root, t.Mode, t.Updated, t.Run, t.Outcome);
    public void Delete(string id) => Exec("DELETE FROM threads WHERE id=@p0 AND outcome IS NOT 'running'", id);
    public List<Message> History(string id, bool images = false, long? through = null)
    {
        using var cmd = Cmd($"SELECT role,content,{(images ? "images,summary" : "NULL,NULL")} FROM messages LEFT JOIN attachment_summaries USING(seq) WHERE owner=@p0 AND (@p1 IS NULL OR seq<=@p1) ORDER BY seq", id, through);
        using var r = cmd.ExecuteReader();
        List<Message> items = [];
        while (r.Read()) items.Add(new(r.GetString(0), r.GetString(1), r.IsDBNull(2) ? null :
            JsonSerializer.Deserialize<string[]>(r.GetString(2)), r.IsDBNull(3) ? null :
            JsonSerializer.Deserialize<AttachmentSummary>(r.GetString(3))));
        return items;
    }
    public void Append(string id, Message message)
    {
        Exec("INSERT INTO messages(owner,role,content,images) VALUES (@p0,@p1,@p2,@p3)", id,
            message.Role, message.Content, message.Images == null ? null : JsonSerializer.Serialize(message.Images));
        // WITHOUT ROWID preserves last_insert_rowid() for the run boundary.
        if (message.Attachments != null)
        {
            Exec("INSERT INTO attachment_summaries VALUES(last_insert_rowid(),@p0)", JsonSerializer.Serialize(message.Attachments));
            if (message.Role == "user" && message.LocalFiles != null && MaySaveDraft(id))
            {
                using var command = Cmd("SELECT last_insert_rowid()");
                var seq = (long)command.ExecuteScalar()!;
                if (SealFiles(id,seq.ToString(System.Globalization.CultureInfo.InvariantCulture),message.LocalFiles) is { } data)
                    Exec("INSERT INTO history_files VALUES(@p0,@p1)",seq,data);
            }
        }
    }

    internal List<Message> DisplayHistory(string id)
    {
        using var cmd = Cmd("""
            SELECT role, content, summary FROM messages LEFT JOIN attachment_summaries USING(seq)
            WHERE owner=@p0 ORDER BY seq
            """, id);
        using var rows = cmd.ExecuteReader();
        List<Message> result = [];
        while (rows.Read())
            result.Add(DisplayMessage(rows.GetValue(0) as string, rows.GetValue(1) as string, rows.GetValue(2)));
        return result;
    }
    public bool Admit(string peer, string op) => Exec("INSERT OR IGNORE INTO operations VALUES (@p0,@p1)", peer, op) == 1;
    public void Dispose() => db.Dispose();
}
