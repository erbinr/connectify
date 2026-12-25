import XCTest
@testable import ConnectifyCore

final class BasicsTests: XCTestCase {
    func testTimestampsFromPostgresAndJavaScript() throws {
        let base = 1_798_227_000.0 // 2026-12-25T19:30:00Z
        XCTAssertEqual(Timestamp.parse("2026-12-25T19:30:00Z")?.timeIntervalSince1970, base)
        XCTAssertEqual(Timestamp.parse("2026-12-25T19:30:00.000Z")?.timeIntervalSince1970, base)
        XCTAssertEqual(Timestamp.parse("2026-12-25T19:30:00+00:00")?.timeIntervalSince1970, base)
        XCTAssertEqual(Timestamp.parse("2026-12-25T20:30:00+01:00")?.timeIntervalSince1970, base)
        XCTAssertEqual(Timestamp.parse("2026-12-25T14:00:00-05:30")?.timeIntervalSince1970, base)
        XCTAssertEqual(Timestamp.parse("2026-12-25 19:30:00+00")?.timeIntervalSince1970, base)
        XCTAssertEqual(try XCTUnwrap(Timestamp.parse("2026-12-25T19:30:00.123456+00:00")).timeIntervalSince1970, base + 0.123456, accuracy: 0.000_001)
        XCTAssertEqual(Timestamp.parse("2026-12-25")?.timeIntervalSince1970, base - 19.5 * 3600)
        XCTAssertEqual(Timestamp.parse("1969-12-31T23:59:59Z")?.timeIntervalSince1970, -1)
        XCTAssertEqual(Timestamp.parse("2024-02-29T00:00:00Z")?.timeIntervalSince1970, 1_709_164_800)
        for bad in ["", "ayer", "2026-13-01T00:00:00Z", "2026-12-25T19:30:00Zx", "2026-12-25T19:30:00.Z", "2026-12-25T25:00:00Z", "2026-12-25T19:30:00+1"] {
            XCTAssertNil(Timestamp.parse(bad), bad)
        }
    }

    func testTimestampFormatRoundTrips() {
        XCTAssertEqual(Timestamp.format(Date(timeIntervalSince1970: 1_798_227_000.123)), "2026-12-25T19:30:00.123Z")
        XCTAssertEqual(Timestamp.format(Date(timeIntervalSince1970: 0)), "1970-01-01T00:00:00.000Z")
        XCTAssertEqual(Timestamp.format(Date(timeIntervalSince1970: -0.5)), "1969-12-31T23:59:59.500Z")
        XCTAssertEqual(Timestamp.format(Date(timeIntervalSince1970: 1_709_164_799.9996)), "2024-02-29T00:00:00.000Z")
        for seconds in stride(from: -4_000_000_000.0, through: 8_000_000_000.0, by: 123_456_789.25) {
            let date = Date(timeIntervalSince1970: seconds)
            XCTAssertEqual(try XCTUnwrap(Timestamp.parse(Timestamp.format(date))).timeIntervalSince1970, seconds, accuracy: 0.001)
        }
    }

    func testSeqTracker() {
        var tracker = SeqTracker()
        tracker.reset(10)
        XCTAssertEqual(tracker.accept(11), .ok)
        XCTAssertEqual(tracker.accept(11), .stale)
        XCTAssertEqual(tracker.accept(nil), .ok)
        XCTAssertEqual(tracker.accept(14), .gap)
        XCTAssertEqual(tracker.accept(15), .ok)
    }

    func testBackoffStaysInRange() {
        XCTAssertEqual(Backoff.delayMs(attempt: 0, random: { 0 }), 500)
        XCTAssertEqual(Backoff.delayMs(attempt: 0, random: { 1 }), 1000)
        XCTAssertEqual(Backoff.delayMs(attempt: 3, random: { 1 }), 8000)
        XCTAssertEqual(Backoff.delayMs(attempt: 400, random: { 1 }), 30_000)
        XCTAssertEqual(Backoff.delayMs(attempt: -3, random: { 1 }), 1000)
    }

    func testRules() {
        XCTAssertEqual(Rules.cleanUsername("  @Ana_López 99 "), "ana_lpez99")
        XCTAssertTrue(Rules.isUsername("ana_99"))
        XCTAssertFalse(Rules.isUsername("an"))
        XCTAssertFalse(Rules.isUsername("Ana"))
        XCTAssertEqual(Rules.cleanPin("a1-e2 x9u7"), "A1E29U")
        XCTAssertTrue(Rules.isPin("A1E29U"))
        XCTAssertFalse(Rules.isPin("A1E29"))
        XCTAssertFalse(Rules.isPin("B1E29U"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let birth = Rules.date(fromDay: "2013-12-26", calendar: calendar)!
        XCTAssertEqual(Rules.dayString(birth, calendar: calendar), "2013-12-26")
        XCTAssertEqual(Rules.age(birth: birth, now: Timestamp.parse("2026-12-25T12:00:00Z")!, calendar: calendar), 12)
        XCTAssertEqual(Rules.age(birth: birth, now: Timestamp.parse("2026-12-26T12:00:00Z")!, calendar: calendar), 13)
    }

    func testWaveform() {
        XCTAssertEqual(Waveform.encode([]).count, 50)
        let bars = Waveform.encode((0..<500).map { Double($0) / 499 })
        XCTAssertEqual(bars.count, 50)
        XCTAssertEqual(bars.last, 255)
        XCTAssertEqual(Waveform.encode([0.5, 2, -1]).max(), 255)
        XCTAssertEqual(Waveform.heights([1, 2]).count, 50)
        XCTAssertEqual(Waveform.heights(Array(repeating: 255, count: 50)).first, 1)
    }

    func testTimeText() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Timestamp.parse("2026-12-25T19:30:00Z")!
        XCTAssertEqual(TimeText.short(Timestamp.parse("2026-12-25T08:05:00Z"), now: now, calendar: calendar), "08:05")
        XCTAssertEqual(TimeText.short(Timestamp.parse("2026-11-02T08:05:00Z"), now: now, calendar: calendar), "2 nov")
        XCTAssertEqual(TimeText.day(now, now: now, calendar: calendar), "Hoy")
        XCTAssertEqual(TimeText.day(Timestamp.parse("2026-12-24T23:00:00Z")!, now: now, calendar: calendar), "Ayer")
        XCTAssertEqual(TimeText.lastSeen(online: true, at: nil, now: now, calendar: calendar), "en línea")
        XCTAssertEqual(TimeText.lastSeen(online: false, at: Timestamp.parse("2026-12-25T19:20:00Z"), now: now, calendar: calendar), "últ. vez hace 10 min")
        XCTAssertNil(TimeText.lastSeen(online: false, at: nil, now: now, calendar: calendar))
        XCTAssertEqual(TimeText.duration(ms: 65_400), "1:05")
    }

    func testKeyBookKeepsOldKeys() {
        var book = KeyBook()
        var ana = User(id: "A1", username: "ana", displayName: "Ana", publicKey: "k1", keyVersion: 1)
        XCTAssertFalse(book.learn(ana))
        XCTAssertFalse(book.learn(ana))
        ana.publicKey = "k2"
        ana.keyVersion = 2
        XCTAssertTrue(book.learn(ana), "a changed key is reported once")
        XCTAssertFalse(book.learn(ana))
        XCTAssertEqual(book.key(of: "a1", version: 1), "k1")
        XCTAssertEqual(book.key(of: "a1", version: 2), "k2")
        XCTAssertEqual(book.key(of: "a1", version: nil), "k2")
        XCTAssertEqual(book.key(of: "a1", version: 9), "k2")
        XCTAssertEqual(book.allKeys(of: "a1"), ["k2", "k1"])
        XCTAssertNil(book.key(of: "nobody", version: 1))
    }

    func testModelsReadWhatTheServerWrites() throws {
        let json = #"""
        {"conversation":{"id":"0B0E1C2D-3F40-4A5B-8C6D-7E8F90A1B2C3","kind":"group","title":"Familia","avatarEmoji":"🏡","createdBy":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
         "epoch":2,"needsRotation":true,"createdAt":"2026-12-25T19:30:00.123456+00:00","lastMessageAt":null,"mutedUntil":null,"archived":false,"clearedAt":null,"canSend":true,
         "members":[{"id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","username":"ana","displayName":"Ana","bio":"","avatarId":null,"accentColor":null,"publicKey":"abc","keyVersion":1,"demo":false,"lastSeenAt":null,
                     "role":"owner","lastReadAt":"2026-12-25T19:31:00+00:00","lastDeliveredAt":null}],
         "unread":3,
         "lastMessage":{"id":"dddddddd-dddd-4ddd-8ddd-dddddddddddd","seq":41,"conversationId":"0b0e1c2d-3f40-4a5b-8c6d-7e8f90a1b2c3","senderId":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
                        "clientId":"cccccccc-cccc-4ccc-8ccc-cccccccccccc","ciphertext":null,"epoch":2,"keyVersions":[],"mediaIds":[],"ephemeral":false,"system":null,"expiredAt":null,
                        "unsentAt":"2026-12-25T19:32:00+00:00","createdAt":"2026-12-25T19:31:30+00:00","reactions":[]}}}
        """#
        struct Answer: Decodable { var conversation: Conversation }
        let conversation = try JSONCoding.decoder.decode(Answer.self, from: Data(json.utf8)).conversation
        XCTAssertEqual(conversation.id, "0b0e1c2d-3f40-4a5b-8c6d-7e8f90a1b2c3")
        XCTAssertTrue(conversation.isGroup)
        XCTAssertTrue(conversation.needsRotation)
        XCTAssertEqual(conversation.members.first?.user.name, "Ana")
        XCTAssertTrue(conversation.members.first?.isOwner == true)
        XCTAssertEqual(conversation.unread, 3)
        XCTAssertNotNil(conversation.lastMessage?.unsentAt)
        XCTAssertEqual(conversation.name(for: "x"), "Familia")
        // What is saved for the next launch reads back the same.
        let again = try JSONCoding.decoder.decode(Conversation.self, from: JSONCoding.encoder.encode(conversation))
        XCTAssertEqual(again.members, conversation.members)
        XCTAssertEqual(again.lastMessage?.id, conversation.lastMessage?.id)
    }

    func testAccountReadsFlatFields() throws {
        let json = #"{"user":{"id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","username":null,"displayName":null,"bio":null,"keyVersion":0,"demo":false,"birthDate":null,"pin":null,"role":"user","showLastSeen":true,"onboarded":false,"providers":["apple"]}}"#
        struct Answer: Decodable { var user: Account }
        let account = try JSONCoding.decoder.decode(Answer.self, from: Data(json.utf8)).user
        XCTAssertFalse(account.onboarded)
        XCTAssertEqual(account.user.username, "")
        XCTAssertEqual(account.providers, ["apple"])
        let again = try JSONCoding.decoder.decode(Account.self, from: JSONCoding.encoder.encode(account))
        XCTAssertEqual(again, account)
    }

    func testLiveFrames() throws {
        func frame(_ json: String) throws -> LiveFrame { try JSONCoding.decoder.decode(LiveFrame.self, from: Data(json.utf8)) }
        XCTAssertEqual(try frame(#"{"type":"ready","seq":7}"#), .ready(seq: 7))
        XCTAssertEqual(try frame(#"{"type":"pong"}"#), .pong)
        XCTAssertEqual(try frame(#"{"type":"typing","conversationId":"C1","userId":"U1"}"#), .event(.typing(conversationId: "c1", userId: "u1"), seq: nil))
        XCTAssertEqual(try frame(#"{"type":"friend_removed","userId":"U1","seq":3}"#), .event(.friendRemoved(userId: "u1"), seq: 3))
        XCTAssertEqual(try frame(#"{"type":"algo_nuevo","seq":4}"#), .event(.unknown("algo_nuevo"), seq: 4))
        XCTAssertEqual(try frame(#"{"type":"presence","userId":"u1","online":false,"lastSeenAt":"2026-12-25T19:30:00.000Z"}"#),
                       .event(.presence(userId: "u1", online: false, lastSeenAt: Date(timeIntervalSince1970: 1_798_227_000)), seq: nil))
    }

    func testLiveSocketNumbersAndResync() async throws {
        let socket = LiveSocket(request: { nil })
        let stream = await socket.signals()
        await socket.handle(#"{"type":"ready","seq":5}"#)
        await socket.handle(#"{"type":"friend_removed","userId":"u1","seq":6}"#)
        await socket.handle(#"{"type":"friend_removed","userId":"u1","seq":6}"#)
        await socket.handle(#"{"type":"friend_removed","userId":"u2","seq":9}"#)
        await socket.handle(#"{"type":"ready","seq":9}"#)
        var seen: [LiveSocket.Signal] = []
        for await signal in stream {
            seen.append(signal)
            if seen.count == 6 { break }
        }
        XCTAssertEqual(seen, [
            .connected,
            .event(.friendRemoved(userId: "u1")),
            .resync, .event(.friendRemoved(userId: "u2")),
            .connected, .resync,
        ])
    }

    func testSealedDiskKeepsNothingReadable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("connectify-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = MemorySecretStore()
        let key = SealedDisk.key(in: secrets)
        XCTAssertEqual(SealedDisk.key(in: secrets), key, "the key is made once")
        let disk = SealedDisk(directory: directory, key: key)
        await disk.save(["hola": "mundo secreto"], as: "chats/lista.json")
        let loaded = await disk.load([String: String].self, from: "chats/lista.json")
        XCTAssertEqual(loaded, ["hola": "mundo secreto"])
        let file = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("secreto"))
        // Another phone's key, or the file under another name, opens nothing.
        let other = SealedDisk(directory: directory, key: E2E.newGroupKey())
        let stolen = await other.load([String: String].self, from: "chats/lista.json")
        XCTAssertNil(stolen)
        await disk.remove("chats/lista.json")
        let gone = await disk.has("chats/lista.json")
        XCTAssertFalse(gone)
    }
}
