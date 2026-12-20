import Foundation
import GuaCore
import SQLite3

/// 纯端侧本地 SQLite 消息库（主键 id 幂等去重，支持按房间观察与最近 10 分钟 / 100 条历史查询）。
public actor MessageStore {
    nonisolated(unsafe) private let db: OpaquePointer?
    private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(databaseURL: URL? = nil) {
        let url: URL
        if let databaseURL {
            url = databaseURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dir = appSupport.appendingPathComponent("Gua", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            url = dir.appendingPathComponent("gua_messages.sqlite")
        }

        var handle: OpaquePointer?
        if sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK {
            self.db = handle
            Self.createSchema(db: handle)
        } else {
            self.db = nil
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private static func createSchema(db: OpaquePointer?) {
        let sql = """
        CREATE TABLE IF NOT EXISTS local_messages (
            id TEXT PRIMARY KEY NOT NULL,
            room_code TEXT NOT NULL,
            sender_uid TEXT NOT NULL,
            sender_name TEXT NOT NULL,
            sender_avatar INTEGER NOT NULL,
            ts INTEGER NOT NULL,
            type TEXT NOT NULL,
            body_json TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_local_messages_room_ts ON local_messages(room_code, ts);
        """
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    @discardableResult
    public func insert(roomCode: String, item: ChatItem) -> Bool {
        guard let db else { return false }
        let sql = """
        INSERT OR IGNORE INTO local_messages
        (id, room_code, sender_uid, sender_name, sender_avatar, ts, type, body_json)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }

        let clampedAvatar = min(max(item.avatar, 0), AvatarSpec.maxAvatarId)
        let bodyJson = (try? ProtocolJSON.makeEncoder().encode(item.body))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"

        sqlite3_bind_text(stmt, 1, item.id, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, roomCode, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 3, item.uid, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 4, item.name, -1, sqliteTransient)
        sqlite3_bind_int(stmt, 5, Int32(clampedAvatar))
        sqlite3_bind_int64(stmt, 6, item.ts)
        sqlite3_bind_text(stmt, 7, item.type, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 8, bodyJson, -1, sqliteTransient)

        let stepResult = sqlite3_step(stmt)
        return stepResult == SQLITE_DONE && sqlite3_changes(db) > 0
    }

    @discardableResult
    public func insertAll(roomCode: String, items: [ChatItem]) -> Int {
        guard let db, !items.isEmpty else { return 0 }
        sqlite3_exec(db, "BEGIN TRANSACTION;", nil, nil, nil)
        var inserted = 0
        for item in items {
            if insert(roomCode: roomCode, item: item) {
                inserted += 1
            }
        }
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        return inserted
    }

    public func fetchAll(roomCode: String) -> [ChatItem] {
        guard let db else { return [] }
        let sql = """
        SELECT id, sender_uid, sender_name, sender_avatar, ts, type, body_json
        FROM local_messages
        WHERE room_code = ?
        ORDER BY ts ASC, id ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, roomCode, -1, sqliteTransient)
        return readItems(from: stmt)
    }

    public func queryRecent(roomCode: String, sinceTs: Int64, limit: Int) -> [ChatItem] {
        guard let db else { return [] }
        let sql = """
        SELECT id, sender_uid, sender_name, sender_avatar, ts, type, body_json
        FROM (
            SELECT id, sender_uid, sender_name, sender_avatar, ts, type, body_json
            FROM local_messages
            WHERE room_code = ? AND ts >= ?
            ORDER BY ts DESC, id DESC
            LIMIT ?
        )
        ORDER BY ts ASC, id ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, roomCode, -1, sqliteTransient)
        sqlite3_bind_int64(stmt, 2, sinceTs)
        sqlite3_bind_int(stmt, 3, Int32(limit))
        return readItems(from: stmt)
    }

    public func latestTimestamp(roomCode: String) -> Int64? {
        guard let db else { return nil }
        let sql = "SELECT MAX(ts) FROM local_messages WHERE room_code = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, roomCode, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        if sqlite3_column_type(stmt, 0) == SQLITE_NULL {
            return nil
        }
        return sqlite3_column_int64(stmt, 0)
    }

    private func readItems(from stmt: OpaquePointer?) -> [ChatItem] {
        var result: [ChatItem] = []
        let decoder = ProtocolJSON.makeDecoder()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idPtr = sqlite3_column_text(stmt, 0),
                  let uidPtr = sqlite3_column_text(stmt, 1),
                  let namePtr = sqlite3_column_text(stmt, 2),
                  let typePtr = sqlite3_column_text(stmt, 5),
                  let bodyPtr = sqlite3_column_text(stmt, 6) else {
                continue
            }
            let id = String(cString: idPtr)
            let uid = String(cString: uidPtr)
            let name = String(cString: namePtr)
            let avatar = Int(sqlite3_column_int(stmt, 3))
            let ts = sqlite3_column_int64(stmt, 4)
            let type = String(cString: typePtr)
            let bodyStr = String(cString: bodyPtr)
            let bodyObj = (try? decoder.decode(JSONObject.self, from: Data(bodyStr.utf8))) ?? [:]
            result.append(
                ChatItem(
                    id: id,
                    uid: uid,
                    ts: ts,
                    name: name,
                    avatar: min(max(avatar, 0), AvatarSpec.maxAvatarId),
                    type: type,
                    body: bodyObj
                )
            )
        }
        return result
    }
}
