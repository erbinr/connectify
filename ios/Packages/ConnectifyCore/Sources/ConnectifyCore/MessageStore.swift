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
/// For a group this is a copy of what the server has. For a 1 to 1 chat it is the only copy there
/// is: the server forgets a message as soon as the devices have it, so nothing here may be thrown
/// away on the assumption that it can be asked for again.
///
/// Each row holds the message exactly as it travelled (still encrypted end to end), sealed again
/// with the key of this phone. Outside the seal there is only what the index needs: ids, the
/// order, the dates, who sent it and whether only its mark is left.
///
/// The layout is plain SQLite and JSON on purpose, so that an app for another system can keep the
/// same file format: see docs/e2e.md.
public actor MessageStore {
    /// The open file and its prepared statements. Only this actor touches it.
    /// SQLite is opened with its own lock (FULLMUTEX), and the functions that reach it are private.
    private final class Connection: @unchecked Sendable {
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
    /// The chats whose messages exist only on the devices. Nothing the server says removes or
    /// replaces a message of one of them: only what arrives sealed by a person in the chat does.
    private var deviceOnly: Set<String> {
        get {
            if let loaded { return loaded }
            var only: Set<String> = []
            for row in query("select conversation from device_only") {
                if case .text(let id)? = row.first { only.insert(id) }
            }
            loaded = only
            return only
        }
        set { loaded = newValue }
    }
    private var loaded: Set<String>?
    private nonisolated let keyBytes: Data
    private nonisolated var key: SymmetricKey { SymmetricKey(data: keyBytes) }
    private nonisolated var db: OpaquePointer? { connection.db }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// `file` nil keeps everything in memory, for tests.
    public init(file: URL?, key: Data) {
        keyBytes = key
        if let file {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        if !Self.start(connection, file) {
            // It may hold the only copy of the 1 to 1 chats: a file that does not open is set
            // aside, never deleted, and the app goes on with a new one.
            sqlite3_close(connection.db)
            connection.db = nil
            if let file {
                let aside = file.path + ".damaged-\(Int(Date().timeIntervalSince1970))"
                for tail in ["", "-wal", "-shm"] { try? FileManager.default.moveItem(atPath: file.path + tail, toPath: aside + tail) }
            }
            _ = Self.start(connection, file)
        }
        upgrade()
        run("delete from buried where at < ?1", [.real(Date().timeIntervalSince1970 - Self.buriedFor)])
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
            create table if not exists buried (id text primary key, by text not null, at real not null) without rowid;
            create table if not exists device_only (conversation text primary key) without rowid;
            """, nil, nil, nil) == SQLITE_OK
    }

    /// How long the phone remembers that a message was deleted, so that a copy of it still on its
    /// way cannot bring it back. Longer than anything waits in the server's queue (30 days).
    static let buriedFor: TimeInterval = 45 * 86_400

    /// Version 2 adds, outside the seal, who sent each message and whether only its mark is left:
    /// the phone counts the unread of a 1 to 1 chat by itself.
    private nonisolated func upgrade() {
        guard (number("pragma user_version", []) ?? 0) < 2 else { return }
        let columns = query("select name from pragma_table_info('messages')").compactMap { row -> String? in
            if case .text(let name)? = row.first { return name }
            return nil
        }
        transaction {
            if !columns.contains("sender") { run("alter table messages add column sender text not null default ''") }
            if !columns.contains("gone") { run("alter table messages add column gone integer not null default 0") }
            for row in query("select id, body from messages") {
                guard let message = open(row) else { continue }
                run("update messages set sender = ?2, gone = ?3 where id = ?1", [.text(message.id), .text(message.senderId ?? ""), .int(message.isGone ? 1 : 0)])
            }
        }
        sqlite3_exec(db, "pragma user_version = 2", nil, nil, nil)
    }

    // MARK: Messages

    /// Saves messages, replacing the copy of any that was already here. False if any could not be
    /// written (a full disk): whoever brought them must not take them for saved.
    @discardableResult
    public func put(_ messages: [SealedMessage]) -> Bool {
        guard !messages.isEmpty else { return true }
        var saved = true
        transaction {
            for message in messages where !write(message) { saved = false }
        }
        return saved
    }

    @discardableResult
    private func write(_ message: SealedMessage) -> Bool {
        guard let plain = try? JSONCoding.encoder.encode(message),
              let body = E2E.seal(plain, key: key, aad: message.id) else { return false }
        // The same seq under another id cannot be: the server gives each message its own.
        run("delete from messages where conversation = ?1 and seq = ?2 and id <> ?3", [.text(message.conversationId), .int(message.seq), .text(message.id)])
        run("""
            insert into messages (id, conversation, seq, created, body, sender, gone) values (?1, ?2, ?3, ?4, ?5, ?6, ?7)
            on conflict (id) do update set conversation = excluded.conversation, seq = excluded.seq, created = excluded.created,
                body = excluded.body, sender = excluded.sender, gone = excluded.gone
            """, [
                .text(message.id), .text(message.conversationId), .int(message.seq), .real(message.createdAt.timeIntervalSince1970), .blob(body),
                .text(message.senderId ?? ""), .int(message.isGone ? 1 : 0),
            ])
        return sqlite3_changes(db) > 0 && number("select count(*) from messages where id = ?1", [.text(message.id)]) == 1
    }

    public enum Added: Sendable, Equatable {
        /// Written now.
        case saved
        /// Left out on purpose: already here, deleted here, or from before the chat was emptied.
        case skipped
        /// It should be here and is not: the disk did not take it.
        case failed
    }

    public func isDeviceOnly(_ conversationId: String) -> Bool { deviceOnly.contains(conversationId) }

    /// From now on this chat is one whose messages only the devices have.
    public func keepOnDevices(_ conversationId: String) {
        guard deviceOnly.insert(conversationId).inserted else { return }
        run("insert into device_only (conversation) values (?1) on conflict do nothing", [.text(conversationId)])
    }

    /// Saves what the server says the groups have now. A message of a chat that lives only on the
    /// devices is left alone, and so is one that claims the id of such a message.
    public func putCopies(_ messages: [SealedMessage]) {
        put(messages.filter { message in
            if deviceOnly.contains(message.conversationId) { return false }
            guard case .text(let home)? = query("select conversation from messages where id = ?1", [.text(message.id)]).first?.first else { return true }
            return !deviceOnly.contains(home)
        })
    }

    /// Removes what the server says is gone, except in the chats that live only on the devices.
    /// Answers the ids removed.
    @discardableResult
    public func removeCopies(ids: [String]) -> [String] {
        let free = ids.filter { id in
            guard case .text(let home)? = query("select conversation from messages where id = ?1", [.text(id)]).first?.first else { return true }
            return !deviceOnly.contains(home)
        }
        remove(ids: free)
        return free
    }

    /// Saves a message that just arrived for a 1 to 1 chat, unless this phone already has it (its
    /// copy may carry an edit or reactions the arriving one does not), it was deleted here, or the
    /// chat was emptied after it.
    @discardableResult
    public func add(_ message: SealedMessage) -> Added {
        if number("select count(*) from messages where id = ?1", [.text(message.id)]) != 0 { return .skipped }
        if isBuried(message.id, sender: message.senderId ?? "") { return .skipped }
        if let cleared = clearedAt(message.conversationId), message.createdAt.timeIntervalSince1970 <= cleared.timeIntervalSince1970 + Self.slack { return .skipped }
        keepOnDevices(message.conversationId)
        var saved = false
        transaction { saved = write(message) }
        return saved ? .saved : .failed
    }

    /// Dates lose their microseconds when written down: two that differ by less count as equal.
    public static let slack: TimeInterval = 0.001

    /// How many messages of a chat came from somebody else after `date` and are still there to read.
    public func unread(in conversationId: String, after date: Date?, mine myId: String) -> Int {
        number("select count(*) from messages where conversation = ?1 and created > ?2 and sender <> ?3 and gone = 0 and seq > ?4",
               [.text(conversationId), .real((date?.timeIntervalSince1970 ?? 0) + Self.slack), .text(myId), .int(floor(of: conversationId))]) ?? 0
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

    /// Removes messages of a 1 to 1 chat for good: a copy still on its way will not bring them back.
    /// `by` is whoever deleted them, and only a message of that person stays away ("" for any sender:
    /// this account deleted it for itself).
    @discardableResult
    public func bury(ids: [String], by: String, at date: Date = Date()) -> Bool {
        guard !ids.isEmpty else { return true }
        var done = true
        transaction {
            for id in ids {
                run("delete from messages where id = ?1", [.text(id)])
                run("insert into buried (id, by, at) values (?1, ?2, ?3) on conflict (id) do update set by = excluded.by, at = excluded.at", [.text(id), .text(by), .real(date.timeIntervalSince1970)])
                if sqlite3_changes(db) == 0 || number("select count(*) from messages where id = ?1", [.text(id)]) != 0 { done = false }
            }
        }
        return done
    }

    public func isBuried(_ id: String, sender: String) -> Bool {
        guard case .text(let by)? = query("select by from buried where id = ?1", [.text(id)]).first?.first else { return false }
        return by.isEmpty || by == sender
    }

    /// Puts back messages exactly as they were: the way out of something undone or refused.
    public func restore(_ messages: [SealedMessage]) {
        guard !messages.isEmpty else { return }
        transaction {
            for message in messages {
                run("delete from buried where id = ?1", [.text(message.id)])
                write(message)
            }
        }
    }

    /// Empties a chat. With a date, only up to that moment, and what is older and arrives late
    /// stays out. Answers the ids of the files the removed messages had.
    @discardableResult
    public func clear(_ conversationId: String, through date: Date? = nil) -> [String] {
        let limit = date.map { $0.timeIntervalSince1970 + Self.slack } ?? Double.greatestFiniteMagnitude
        let files = query("select id, body from messages where conversation = ?1 and created <= ?2", [.text(conversationId), .real(limit)])
            .compactMap(open).flatMap(\.mediaIds)
        run("delete from messages where conversation = ?1 and created <= ?2", [.text(conversationId), .real(limit)])
        if let date, date > (clearedAt(conversationId) ?? .distantPast) {
            setNote(String(date.timeIntervalSince1970), for: Self.clearedNote(conversationId))
        }
        return files
    }

    /// Up to when this chat was last emptied on purpose.
    public func clearedAt(_ conversationId: String) -> Date? {
        note(Self.clearedNote(conversationId)).flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
    }

    private static func clearedNote(_ conversationId: String) -> String { "cleared:\(conversationId)" }

    /// Forgets a chat altogether, with what was noted about it.
    public func forget(_ conversationId: String) {
        run("delete from messages where conversation = ?1", [.text(conversationId)])
        run("delete from notes where name like ?1", [.text("%:\(conversationId)")])
        run("delete from device_only where conversation = ?1", [.text(conversationId)])
        deviceOnly.remove(conversationId)
    }

    /// Every file id the messages of a chat mention.
    public func files(in conversationId: String) -> [String] {
        query("select id, body from messages where conversation = ?1", [.text(conversationId)]).compactMap(open).flatMap(\.mediaIds)
    }

    /// Drops the messages between two seqs (both included) that are not among the ones still
    /// standing on the server. Answers the ids of the ones dropped.
    public func keepOnly(_ seqs: [Int], in conversationId: String, from: Int, through: Int) -> [String] {
        // The server has none of the messages of such a chat: its answer says nothing about them.
        if deviceOnly.contains(conversationId) { return [] }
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
        run("delete from buried")
        run("delete from device_only")
        deviceOnly = []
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

    private nonisolated func open(_ row: [Value]) -> SealedMessage? {
        guard row.count == 2, case .text(let id) = row[0], case .blob(let body) = row[1],
              let plain = E2E.open(body, key: key, aad: id) else { return nil }
        return try? JSONCoding.decoder.decode(SealedMessage.self, from: plain)
    }

    private nonisolated func transaction(_ work: () -> Void) {
        sqlite3_exec(db, "begin immediate", nil, nil, nil)
        work()
        sqlite3_exec(db, "commit", nil, nil, nil)
    }

    private nonisolated func prepared(_ sql: String) -> OpaquePointer? {
        if let ready = connection.statements[sql] { return ready }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        connection.statements[sql] = statement
        return statement
    }

    private nonisolated func bind(_ values: [Value], to statement: OpaquePointer) {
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

    private nonisolated func run(_ sql: String, _ values: [Value] = []) {
        _ = query(sql, values)
    }

    private nonisolated func number(_ sql: String, _ values: [Value]) -> Int? {
        guard case .int(let value)? = query(sql, values).first?.first else { return nil }
        return value
    }

    private nonisolated func query(_ sql: String, _ values: [Value] = []) -> [[Value]] {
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
