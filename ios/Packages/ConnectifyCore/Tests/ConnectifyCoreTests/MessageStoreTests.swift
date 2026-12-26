import XCTest
@testable import ConnectifyCore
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

final class MessageStoreTests: XCTestCase {
    /// Built the way one arrives: from the server's JSON.
    func message(_ seq: Int, in chat: String = "chat-a", at seconds: Int = 0, id: String? = nil) -> SealedMessage {
        let stamp = String(format: "2027-01-15T08:%02d:%02dZ", seconds / 60, seconds % 60)
        let json = """
            {"id":"\(id ?? "m-\(chat)-\(seq)")","seq":\(seq),"conversationId":"\(chat)","senderId":"ana","clientId":"c-\(seq)",
             "ciphertext":"AAAA\(seq)","epoch":0,"keyVersions":[1,1],"mediaIds":[],"ephemeral":false,"createdAt":"\(stamp)","reactions":[]}
            """
        return try! JSONCoding.decoder.decode(SealedMessage.self, from: Data(json.utf8))
    }

    func store() -> MessageStore { MessageStore(file: nil, key: E2E.newGroupKey()) }

    func testPagesComeInOrderAndByChat() async {
        let store = store()
        await store.put((1...150).shuffled().map { message($0) })
        await store.put([message(500, in: "chat-b")])
        let newest = await store.page(in: "chat-a", limit: 60)
        XCTAssertEqual(newest.map(\.seq), Array(91...150))
        let older = await store.page(in: "chat-a", before: 91, limit: 60)
        XCTAssertEqual(older.map(\.seq), Array(31...90))
        let oldest = await store.page(in: "chat-a", before: 31, limit: 60)
        XCTAssertEqual(oldest.map(\.seq), Array(1...30))
        let count = await store.count(in: "chat-a")
        XCTAssertEqual(count, 150)
        let last = await store.last(in: "chat-b")
        XCTAssertEqual(last?.seq, 500)
        let low = await store.oldestSeq(in: "chat-a")
        let high = await store.newestSeq(in: "chat-a")
        XCTAssertEqual(low, 1)
        XCTAssertEqual(high, 150)
        let none = await store.oldestSeq(in: "nothing")
        XCTAssertNil(none)
    }

    func testANewerCopyReplacesTheOldOne() async {
        let store = store()
        var changed = message(7)
        await store.put([changed])
        changed.ciphertext = nil
        changed.unsentAt = changed.createdAt.addingTimeInterval(100)
        await store.put([changed])
        let count = await store.count(in: "chat-a")
        XCTAssertEqual(count, 1)
        let saved = await store.message(changed.id)
        XCTAssertEqual(saved, changed)
    }

    func testRemovingClearingAndChecking() async {
        let store = store()
        await store.put((1...10).map { message($0, at: $0) })
        await store.remove(ids: ["m-chat-a-3"])
        await store.clear("chat-a", through: message(5, at: 5).createdAt)
        var left = await store.page(in: "chat-a").map(\.seq)
        XCTAssertEqual(left, [6, 7, 8, 9, 10])
        // The server says 6, 8 and 10 stand; 11 arrived while it answered and is left alone.
        await store.put([message(11, at: 11)])
        let gone = await store.keepOnly([6, 8, 10], in: "chat-a", from: 6, through: 10)
        XCTAssertEqual(Set(gone), ["m-chat-a-7", "m-chat-a-9"])
        left = await store.page(in: "chat-a").map(\.seq)
        XCTAssertEqual(left, [6, 8, 10, 11])
        await store.setNote("1", for: "whole:chat-a")
        await store.forget("chat-a")
        let count = await store.count(in: "chat-a")
        XCTAssertEqual(count, 0)
        let note = await store.note("whole:chat-a")
        XCTAssertNil(note)
    }

    func testAnEmptiedChatShowsNothingOldEvenIfItArrivesLate() async {
        let store = store()
        await store.put((1...10).map { message($0) })
        await store.setFloor(10, of: "chat-a")
        // An answer that was already on its way, and one written afterwards.
        await store.put([message(9), message(11)])
        var shown = await store.page(in: "chat-a").map(\.seq)
        XCTAssertEqual(shown, [11])
        // The server refused: everything is still here.
        await store.setFloor(nil, of: "chat-a")
        shown = await store.page(in: "chat-a").map(\.seq)
        XCTAssertEqual(shown, Array(1...11))
    }

    func testADamagedFileIsMadeAgain() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("messages.db")
        try Data(repeating: 7, count: 9000).write(to: file)
        let store = MessageStore(file: file, key: E2E.newGroupKey())
        await store.put([message(1)])
        let count = await store.count(in: "chat-a")
        XCTAssertEqual(count, 1)
    }

    func testTheFileShowsNoMessageAndNeedsTheKey() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("messages.db")
        let key = E2E.newGroupKey()
        do {
            let store = MessageStore(file: file, key: key)
            await store.put([message(1)])
            await store.setNote("12|2026-12-25T21:00:00+00:00", for: "sync")
        }
        var bytes = try Data(contentsOf: file)
        if let wal = try? Data(contentsOf: URL(fileURLWithPath: file.path + "-wal")) { bytes += wal }
        XCTAssertNil(bytes.range(of: Data("AAAA1".utf8)))
        XCTAssertNil(bytes.range(of: Data("c-1".utf8)))
        // Opened again with the key it is all there; with another key, nothing opens.
        let again = MessageStore(file: file, key: key)
        let saved = await again.message("m-chat-a-1")
        XCTAssertEqual(saved, message(1))
        let note = await again.note("sync")
        XCTAssertEqual(note, "12|2026-12-25T21:00:00+00:00")
        let other = MessageStore(file: file, key: E2E.newGroupKey())
        let locked = await other.page(in: "chat-a")
        XCTAssertTrue(locked.isEmpty)
    }

    // MARK: Chats that live only on the devices

    func testAMessageThatArrivesAgainDoesNotReplaceTheOneHere() async {
        let store = store()
        var first = message(1)
        let added = await store.add(first)
        XCTAssertEqual(added, .saved)
        let only = await store.isDeviceOnly("chat-a")
        XCTAssertTrue(only)
        first.ciphertext = "other"
        let again = await store.add(first)
        XCTAssertEqual(again, .skipped)
        let kept = await store.message(first.id)
        XCTAssertEqual(kept?.ciphertext, "AAAA1")
    }

    func testWhatWasDeletedStaysAway() async {
        let store = store()
        await store.add(message(1))
        await store.add(message(2))
        // Deleted by its author: a late copy from the same person stays out; one from somebody else does not.
        await store.bury(ids: ["m-chat-a-1"], by: "ana")
        var back = await store.add(message(1))
        XCTAssertEqual(back, .skipped)
        let buried = await store.isBuried("m-chat-a-1", sender: "beto")
        XCTAssertFalse(buried)
        // Deleted for me: whoever sent it.
        await store.bury(ids: ["m-chat-a-2"], by: "")
        back = await store.add(message(2))
        XCTAssertEqual(back, .skipped)
        // Undone: it is back, exactly as it was.
        await store.restore([message(2)])
        let restored = await store.message("m-chat-a-2")
        XCTAssertEqual(restored, message(2))
        back = await store.add(message(2))
        XCTAssertEqual(back, .skipped, "already here")
    }

    func testAnEmptiedChatKeepsOutWhatIsOlder() async {
        let store = store()
        for seq in 1...4 { await store.add(message(seq, at: seq)) }
        let files = await store.clear("chat-a", through: message(3, at: 3).createdAt)
        XCTAssertEqual(files, [])
        let left = await store.page(in: "chat-a")
        XCTAssertEqual(left.map(\.seq), [4])
        let late = await store.add(message(2, at: 2))
        XCTAssertEqual(late, .skipped)
        let new = await store.add(message(5, at: 5))
        XCTAssertEqual(new, .saved)
    }

    func testNothingTheServerSaysTouchesADeviceOnlyChat() async {
        let store = store()
        await store.add(message(1))
        await store.putCopies([message(7, in: "group")])
        var forged = message(1)
        forged.ciphertext = nil
        await store.putCopies([forged])
        var moved = message(9, in: "group", id: "m-chat-a-1")
        moved.ciphertext = "moved"
        await store.putCopies([moved])
        let kept = await store.message("m-chat-a-1")
        XCTAssertEqual(kept, message(1))
        let removed = await store.removeCopies(ids: ["m-chat-a-1", "m-group-7"])
        XCTAssertEqual(removed, ["m-group-7"])
        let dropped = await store.keepOnly([], in: "chat-a", from: 0, through: 100)
        XCTAssertEqual(dropped, [])
        let count = await store.count(in: "chat-a")
        XCTAssertEqual(count, 1)
    }

    func testUnreadCountsWhatOthersSentAfterTheLastRead() async {
        let store = store()
        for seq in 1...5 { await store.add(message(seq, at: seq)) }
        var unread = await store.unread(in: "chat-a", after: message(2, at: 2).createdAt, mine: "yo")
        XCTAssertEqual(unread, 3)
        unread = await store.unread(in: "chat-a", after: nil, mine: "ana")
        XCTAssertEqual(unread, 0, "my own do not count")
        var deleted = message(5, at: 5)
        deleted.unsentAt = Date()
        deleted.ciphertext = nil
        await store.put([deleted])
        unread = await store.unread(in: "chat-a", after: message(2, at: 2).createdAt, mine: "yo")
        XCTAssertEqual(unread, 2, "a deleted one neither")
    }

    func testADamagedFileIsSetAsideNotDeleted() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("messages.sqlite")
        try Data("this is not a database, but it may be all there is".utf8).write(to: file)
        let store = MessageStore(file: file, key: E2E.newGroupKey())
        await store.add(message(1))
        let count = await store.count(in: "chat-a")
        XCTAssertEqual(count, 1)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("messages.sqlite.damaged-") }, "\(names)")
    }

    func testAnOlderFileIsBroughtUpToDate() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("messages.sqlite")
        let key = E2E.newGroupKey()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            create table messages (id text primary key, conversation text not null, seq integer not null, created real not null, body blob not null) without rowid;
            create unique index messages_order on messages (conversation, seq);
            create table notes (name text primary key, value text not null) without rowid;
            """, nil, nil, nil), SQLITE_OK)
        let old = message(3, at: 3)
        let body = try XCTUnwrap(E2E.seal(try JSONCoding.encoder.encode(old), key: SymmetricKey(data: key), aad: old.id))
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "insert into messages values ('\(old.id)', 'chat-a', 3, \(old.createdAt.timeIntervalSince1970), ?1)", -1, &statement, nil)
        body.withUnsafeBytes { _ = sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
        sqlite3_finalize(statement)
        sqlite3_close(db)

        let store = MessageStore(file: file, key: key)
        let kept = await store.message(old.id)
        XCTAssertEqual(kept, old)
        let unread = await store.unread(in: "chat-a", after: nil, mine: "yo")
        XCTAssertEqual(unread, 1, "who sent it is now outside the seal")
    }
}
