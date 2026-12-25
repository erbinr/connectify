import XCTest
@testable import ConnectifyCore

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
}
