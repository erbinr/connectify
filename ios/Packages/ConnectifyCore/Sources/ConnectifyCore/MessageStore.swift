import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Every message of every chat, kept on this phone so that a chat opens at once and works with
/// no connection. One SQLite file, found by chat and order through an index.
///
/// Each row holds the message exactly as the server sent it (still encrypted end to end), sealed
/// again with the key of this phone. Outside the seal there is only what the index needs: ids,
/// the order and the dates.
public actor MessageStore {
    /// The open file and its prepared statements. Only this actor touches it.
    private final class Connection {
        var db: OpaquePointer?
        var statements: [String: OpaquePointer] = [:]

        deinit {
            for statement in statements.values { sqlite3_finalize(statement) }
            sqlite3_close(db)
        }
    }

    private let connection = Connection()
    /// Only in memory: if the app closes before the server accepts, the server's word is what counts.
    private var floors: [String: Int] = [:]
    private let key: SymmetricKey
    private var db: OpaquePointer? { connection.db }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// `file` nil keeps everything in memory, for tests.
    public init(file: URL?, key: Data) {
        self.key = SymmetricKey(data: key)
        if let file {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        if !Self.start(connection, file) {
            // A damaged file is only a copy: it is made again from the server.
            sqlite3_close(connection.db)
            connection.db = nil
            if let file { for tail in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + tail) } }
            _ = Self.start(connection, file)
        }
        if var file {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? file.setResourceValues(values)
        }
    }

    private static func start(_ connection: Connection, _ file: URL?) -> Bool {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(file?.path ?? ":memory:", &connection.db, flags, nil) == SQLITE_OK else { return false }
        return sqlite3_exec(connection.db, """
            pragma journal_mode = wal;
            pragma synchronous = normal;
            pragma secure_delete = on;
            create table if not exists messages (
                id text primary key,
                conversation text not null,
                seq integer not null,
                created real not null,
                body blob not null
            ) without rowid;
            create unique index if not exists messages_order on messages (conversation, seq);
            create table if not exists notes (name text primary key, value text not null) without rowid;
            """, nil, nil, nil) == SQLITE_OK
    }

    // MARK: Messages

    /// Saves messages, replacing the copy of any that was already here.
    public func put(_ messages: [SealedMessage]) {
        guard !messages.isEmpty else { return }
        transaction {
            for message in messages {
                guard let plain = try? JSONCoding.encoder.encode(message),
                      let body = E2E.seal(plain, key: key, aad: message.id) else { continue }
                // The same seq under another id cannot be: the server gives each message its own.
                run("delete from messages where conversation = ?1 and seq = ?2 and id <> ?3", [.text(message.conversationId), .int(message.seq), .text(message.id)])
                run("""
                    insert into messages (id, conversation, seq, created, body) values (?1, ?2, ?3, ?4, ?5)
                    on conflict (id) do update set conversation = excluded.conversation, seq = excluded.seq, created = excluded.created, body = excluded.body
                    """, [.text(message.id), .text(message.conversationId), .int(message.seq), .real(message.createdAt.timeIntervalSince1970), .blob(body)])
            }
        }
    }

    /// Up to `limit` messages of a chat, older than `seq` when given. Oldest first.
    public func page(in conversationId: String, before seq: Int? = nil, limit: Int = 60) -> [SealedMessage] {
        let rows = query("select id, body from messages where conversation = ?1 and seq < ?2 and seq > ?4 order by seq desc limit ?3",
                         [.text(conversationId), .int(seq ?? Int.max), .int(limit), .int(floor(of: conversationId))])
        return rows.reversed().compactMap(open)
    }

    public func message(_ id: String) -> SealedMessage? {
        query("select id, body from messages where id = ?1", [.text(id)]).first.flatMap(open)
    }

    /// The newest message of a chat, for the line under its name.
    public func last(in conversationId: String) -> SealedMessage? {
        page(in: conversationId, limit: 1).first
    }

    public func count(in conversationId: String) -> Int {
        number("select count(*) from messages where conversation = ?1", [.text(conversationId)]) ?? 0
    }

    public func oldestSeq(in conversationId: String) -> Int? {
        number("select min(seq) from messages where conversation = ?1", [.text(conversationId)])
    }

    public func newestSeq(in conversationId: String) -> Int? {
        number("select max(seq) from messages where conversation = ?1", [.text(conversationId)])
    }

    // MARK: Removing

    /// From now on the chat shows nothing up to `seq`, even if an answer already on its way still
    /// brings it. The rows stay until `clear`: if the server refuses, `setFloor(nil)` shows them again.
    public func setFloor(_ seq: Int?, of conversationId: String) {
        floors[conversationId] = seq
    }

    public func floor(of conversationId: String) -> Int {
        floors[conversationId] ?? -1
    }

    public func remove(ids: [String]) {
        guard !ids.isEmpty else { return }
        transaction {
            for id in ids { run("delete from messages where id = ?1", [.text(id)]) }
        }
    }

    /// Empties a chat. With a date, only up to that moment.
    public func clear(_ conversationId: String, through date: Date? = nil) {
        if let date {
            run("delete from messages where conversation = ?1 and created <= ?2", [.text(conversationId), .real(date.timeIntervalSince1970)])
        } else {
            run("delete from messages where conversation = ?1", [.text(conversationId)])
        }
    }

    /// Forgets a chat altogether, with what was noted about it.
    public func forget(_ conversationId: String) {
        clear(conversationId)
        run("delete from notes where name like ?1", [.text("%:\(conversationId)")])
    }

    /// Drops the messages between two seqs (both included) that are not among the ones still
    /// standing on the server. Answers the ids of the ones dropped.
    public func keepOnly(_ seqs: [Int], in conversationId: String, from: Int, through: Int) -> [String] {
        let standing = Set(seqs)
        let rows = query("select id, seq from messages where conversation = ?1 and seq >= ?2 and seq <= ?3", [.text(conversationId), .int(from), .int(through)])
        var gone: [String] = []
        for row in rows {
            guard case .text(let id) = row[0], case .int(let seq) = row[1] else { continue }
            if !standing.contains(seq) { gone.append(id) }
        }
        remove(ids: gone)
        return gone
    }

    public func removeAll() {
        floors = [:]
        run("delete from messages")
        run("delete from notes")
        sqlite3_exec(db, "vacuum", nil, nil, nil)
    }

    // MARK: Notes

    /// Small facts about the copy itself: where the sync stands, which chats are whole.
    public func note(_ name: String) -> String? {
        guard case .text(let value)? = query("select value from notes where name = ?1", [.text(name)]).first?.first else { return nil }
        return value
    }

    public func setNote(_ value: String?, for name: String) {
        if let value {
            run("insert into notes (name, value) values (?1, ?2) on conflict (name) do update set value = excluded.value", [.text(name), .text(value)])
        } else {
            run("delete from notes where name = ?1", [.text(name)])
        }
    }

    // MARK: SQLite

    private enum Value {
        case text(String), int(Int), real(Double), blob(Data), null
    }

    private func open(_ row: [Value]) -> SealedMessage? {
        guard row.count == 2, case .text(let id) = row[0], case .blob(let body) = row[1],
              let plain = E2E.open(body, key: key, aad: id) else { return nil }
        return try? JSONCoding.decoder.decode(SealedMessage.self, from: plain)
    }

    private func transaction(_ work: () -> Void) {
        sqlite3_exec(db, "begin immediate", nil, nil, nil)
        work()
        sqlite3_exec(db, "commit", nil, nil, nil)
    }

    private func prepared(_ sql: String) -> OpaquePointer? {
        if let ready = connection.statements[sql] { return ready }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        connection.statements[sql] = statement
        return statement
    }

    private func bind(_ values: [Value], to statement: OpaquePointer) {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .text(let text): sqlite3_bind_text(statement, index, text, -1, Self.transient)
            case .int(let number): sqlite3_bind_int64(statement, index, Int64(number))
            case .real(let number): sqlite3_bind_double(statement, index, number)
            case .blob(let data):
                data.withUnsafeBytes { bytes in
                    _ = sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), Self.transient)
                }
            case .null: sqlite3_bind_null(statement, index)
            }
        }
    }

    private func run(_ sql: String, _ values: [Value] = []) {
        _ = query(sql, values)
    }

    private func number(_ sql: String, _ values: [Value]) -> Int? {
        guard case .int(let value)? = query(sql, values).first?.first else { return nil }
        return value
    }

    private func query(_ sql: String, _ values: [Value] = []) -> [[Value]] {
        guard let statement = prepared(sql) else { return [] }
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        bind(values, to: statement)
        var rows: [[Value]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            var row: [Value] = []
            for column in 0..<sqlite3_column_count(statement) {
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: row.append(.int(Int(sqlite3_column_int64(statement, column))))
                case SQLITE_FLOAT: row.append(.real(sqlite3_column_double(statement, column)))
                case SQLITE_TEXT: row.append(.text(String(cString: sqlite3_column_text(statement, column))))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    row.append(.blob(sqlite3_column_blob(statement, column).map { Data(bytes: $0, count: count) } ?? Data()))
                default: row.append(.null)
                }
            }
            rows.append(row)
        }
        return rows
    }
}
