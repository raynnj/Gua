using System.Security.Cryptography;
using System.Text.Json;
using Gua.Core.Protocol;
using Microsoft.Data.Sqlite;

namespace Gua.Core.Storage;

public sealed record UserProfile(
    string Uid,
    string Nickname,
    int AvatarId,
    bool DefaultMicOn,
    float VoiceVolume = 1.0f,
    float LiveVolume = 0.7f);

/// <summary>
/// 端侧 SQLite 本地存储（严格遵守 AGENTS.md）：
/// - 存储端侧身份（本地短 uid、昵称、预设头像 0..35、进房默认开麦、双轨音量偏好）
/// - 存储按房间隔离的聊天消息（主键 id 幂等去重 INSERT OR IGNORE）
/// - 严禁保存最近访问房间历史
/// </summary>
public sealed class LocalMessageStore : IDisposable
{
    private readonly string _connectionString;
    private readonly object _gate = new();
    private bool _disposed;

    public LocalMessageStore(string dbPath)
    {
        var dir = Path.GetDirectoryName(dbPath);
        if (!string.IsNullOrWhiteSpace(dir))
        {
            Directory.CreateDirectory(dir);
        }

        _connectionString = new SqliteConnectionStringBuilder
        {
            DataSource = dbPath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Default,
        }.ToString();

        InitializeSchema();
    }

    private void InitializeSchema()
    {
        lock (_gate)
        {
            using var conn = new SqliteConnection(_connectionString);
            conn.Open();
            using var cmd = conn.CreateCommand();
            cmd.CommandText = """
                PRAGMA journal_mode = WAL;
                PRAGMA busy_timeout = 5000;
                CREATE TABLE IF NOT EXISTS user_profile (
                    singleton_id INTEGER PRIMARY KEY CHECK (singleton_id = 1),
                    uid TEXT NOT NULL,
                    nickname TEXT NOT NULL,
                    avatar_id INTEGER NOT NULL,
                    default_mic_on INTEGER NOT NULL,
                    voice_volume REAL NOT NULL DEFAULT 1.0,
                    live_volume REAL NOT NULL DEFAULT 0.7
                );
                CREATE TABLE IF NOT EXISTS chat_messages (
                    id TEXT PRIMARY KEY,
                    room_id TEXT NOT NULL,
                    uid TEXT NOT NULL,
                    ts INTEGER NOT NULL,
                    name TEXT NOT NULL,
                    avatar INTEGER NOT NULL,
                    type TEXT NOT NULL,
                    body_json TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_chat_messages_room_ts
                    ON chat_messages(room_id, ts ASC);
                """;
            cmd.ExecuteNonQuery();
        }
    }

    public UserProfile LoadOrCreateProfile()
    {
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            using var conn = new SqliteConnection(_connectionString);
            conn.Open();
            using (var select = conn.CreateCommand())
            {
                select.CommandText =
                    "SELECT uid, nickname, avatar_id, default_mic_on, voice_volume, live_volume FROM user_profile WHERE singleton_id = 1";
                using var reader = select.ExecuteReader();
                if (reader.Read())
                {
                    return new UserProfile(
                        Uid: reader.GetString(0),
                        Nickname: reader.GetString(1),
                        AvatarId: Math.Clamp(reader.GetInt32(2), 0, ProtocolConstants.MaxAvatarId),
                        DefaultMicOn: reader.GetInt32(3) != 0,
                        VoiceVolume: Math.Clamp((float)reader.GetDouble(4), 0f, 2.0f),
                        LiveVolume: Math.Clamp((float)reader.GetDouble(5), 0f, 1.0f));
                }
            }

            var created = new UserProfile(
                Uid: GenerateShortUid(),
                Nickname: string.Empty,
                AvatarId: RandomNumberGenerator.GetInt32(0, ProtocolConstants.MaxAvatarId + 1),
                DefaultMicOn: true,
                VoiceVolume: 1.0f,
                LiveVolume: 0.65f);

            SaveProfileInternal(conn, created);
            return created;
        }
    }

    public void SaveProfile(UserProfile profile)
    {
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            using var conn = new SqliteConnection(_connectionString);
            conn.Open();
            SaveProfileInternal(conn, profile);
        }
    }

    private static void SaveProfileInternal(SqliteConnection conn, UserProfile profile)
    {
        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            INSERT INTO user_profile (singleton_id, uid, nickname, avatar_id, default_mic_on, voice_volume, live_volume)
            VALUES (1, $uid, $nickname, $avatar_id, $default_mic_on, $voice_volume, $live_volume)
            ON CONFLICT(singleton_id) DO UPDATE SET
                uid = excluded.uid,
                nickname = excluded.nickname,
                avatar_id = excluded.avatar_id,
                default_mic_on = excluded.default_mic_on,
                voice_volume = excluded.voice_volume,
                live_volume = excluded.live_volume;
            """;
        cmd.Parameters.AddWithValue("$uid", profile.Uid);
        cmd.Parameters.AddWithValue("$nickname", profile.Nickname);
        cmd.Parameters.AddWithValue("$avatar_id", Math.Clamp(profile.AvatarId, 0, ProtocolConstants.MaxAvatarId));
        cmd.Parameters.AddWithValue("$default_mic_on", profile.DefaultMicOn ? 1 : 0);
        cmd.Parameters.AddWithValue("$voice_volume", Math.Clamp(profile.VoiceVolume, 0f, 2.0f));
        cmd.Parameters.AddWithValue("$live_volume", Math.Clamp(profile.LiveVolume, 0f, 1.0f));
        cmd.ExecuteNonQuery();
    }

    public bool InsertMessage(string roomId, ChatItem item)
    {
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            using var conn = new SqliteConnection(_connectionString);
            conn.Open();
            using var cmd = conn.CreateCommand();
            cmd.CommandText = """
                INSERT OR IGNORE INTO chat_messages (id, room_id, uid, ts, name, avatar, type, body_json)
                VALUES ($id, $room_id, $uid, $ts, $name, $avatar, $type, $body_json);
                """;
            cmd.Parameters.AddWithValue("$id", item.Id);
            cmd.Parameters.AddWithValue("$room_id", roomId);
            cmd.Parameters.AddWithValue("$uid", item.Uid);
            cmd.Parameters.AddWithValue("$ts", item.Ts);
            cmd.Parameters.AddWithValue("$name", item.Name);
            cmd.Parameters.AddWithValue("$avatar", Math.Clamp(item.Avatar, 0, ProtocolConstants.MaxAvatarId));
            cmd.Parameters.AddWithValue("$type", item.Type);
            cmd.Parameters.AddWithValue("$body_json", item.Body.GetRawText());
            return cmd.ExecuteNonQuery() > 0;
        }
    }

    public int InsertMessages(string roomId, IEnumerable<ChatItem> items)
    {
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            using var conn = new SqliteConnection(_connectionString);
            conn.Open();
            using var tx = conn.BeginTransaction();
            using var cmd = conn.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = """
                INSERT OR IGNORE INTO chat_messages (id, room_id, uid, ts, name, avatar, type, body_json)
                VALUES ($id, $room_id, $uid, $ts, $name, $avatar, $type, $body_json);
                """;

            var pId = cmd.Parameters.Add("$id", SqliteType.Text);
            var pRoom = cmd.Parameters.Add("$room_id", SqliteType.Text);
            var pUid = cmd.Parameters.Add("$uid", SqliteType.Text);
            var pTs = cmd.Parameters.Add("$ts", SqliteType.Integer);
            var pName = cmd.Parameters.Add("$name", SqliteType.Text);
            var pAvatar = cmd.Parameters.Add("$avatar", SqliteType.Integer);
            var pType = cmd.Parameters.Add("$type", SqliteType.Text);
            var pBody = cmd.Parameters.Add("$body_json", SqliteType.Text);

            var inserted = 0;
            foreach (var item in items)
            {
                pId.Value = item.Id;
                pRoom.Value = roomId;
                pUid.Value = item.Uid;
                pTs.Value = item.Ts;
                pName.Value = item.Name;
                pAvatar.Value = Math.Clamp(item.Avatar, 0, ProtocolConstants.MaxAvatarId);
                pType.Value = item.Type;
                pBody.Value = item.Body.GetRawText();
                inserted += cmd.ExecuteNonQuery();
            }

            tx.Commit();
            return inserted;
        }
    }

    public IReadOnlyList<ChatItem> LoadRoomMessages(string roomId, int limit = 300)
    {
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            using var conn = new SqliteConnection(_connectionString);
            conn.Open();
            using var cmd = conn.CreateCommand();
            cmd.CommandText = """
                SELECT id, uid, ts, name, avatar, type, body_json
                FROM (
                    SELECT id, uid, ts, name, avatar, type, body_json
                    FROM chat_messages
                    WHERE room_id = $room_id
                    ORDER BY ts DESC, id DESC
                    LIMIT $limit
                )
                ORDER BY ts ASC, id ASC;
                """;
            cmd.Parameters.AddWithValue("$room_id", roomId);
            cmd.Parameters.AddWithValue("$limit", Math.Max(1, limit));
            return ReadItems(cmd);
        }
    }

    public IReadOnlyList<ChatItem> QueryMessagesSince(string roomId, long sinceTs, int limit)
    {
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            using var conn = new SqliteConnection(_connectionString);
            conn.Open();
            using var cmd = conn.CreateCommand();
            cmd.CommandText = """
                SELECT id, uid, ts, name, avatar, type, body_json
                FROM (
                    SELECT id, uid, ts, name, avatar, type, body_json
                    FROM chat_messages
                    WHERE room_id = $room_id AND ts >= $since_ts
                    ORDER BY ts DESC, id DESC
                    LIMIT $limit
                )
                ORDER BY ts ASC, id ASC;
                """;
            cmd.Parameters.AddWithValue("$room_id", roomId);
            cmd.Parameters.AddWithValue("$since_ts", sinceTs);
            cmd.Parameters.AddWithValue("$limit", Math.Clamp(limit, 1, RoomSyncEngine.SyncMaxItems));
            return ReadItems(cmd);
        }
    }

    public long? GetLatestMessageTimestamp(string roomId)
    {
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            using var conn = new SqliteConnection(_connectionString);
            conn.Open();
            using var cmd = conn.CreateCommand();
            cmd.CommandText = "SELECT MAX(ts) FROM chat_messages WHERE room_id = $room_id;";
            cmd.Parameters.AddWithValue("$room_id", roomId);
            var scalar = cmd.ExecuteScalar();
            return scalar is null || scalar == DBNull.Value ? null : Convert.ToInt64(scalar);
        }
    }

    private static List<ChatItem> ReadItems(SqliteCommand cmd)
    {
        var results = new List<ChatItem>();
        using var reader = cmd.ExecuteReader();
        while (reader.Read())
        {
            try
            {
                using var doc = JsonDocument.Parse(reader.GetString(6));
                if (doc.RootElement.ValueKind != JsonValueKind.Object) continue;
                results.Add(new ChatItem(
                    Id: reader.GetString(0),
                    Uid: reader.GetString(1),
                    Ts: reader.GetInt64(2),
                    Name: reader.GetString(3),
                    Avatar: Math.Clamp(reader.GetInt32(4), 0, ProtocolConstants.MaxAvatarId),
                    Type: reader.GetString(5),
                    Body: doc.RootElement.Clone()));
            }
            catch
            {
                // 跳过损坏的历史消息行，避免整房记录无法加载
            }
        }
        return results;
    }

    public static string GenerateShortUid() =>
        $"u_{Convert.ToHexString(RandomNumberGenerator.GetBytes(3)).ToLowerInvariant()}";

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            SqliteConnection.ClearAllPools();
        }
    }
}
