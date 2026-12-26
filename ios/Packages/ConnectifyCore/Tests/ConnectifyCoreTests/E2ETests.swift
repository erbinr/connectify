import XCTest
@testable import ConnectifyCore
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The boxes the server's reference implementation made (docs/e2e-vectors.json) have to open here,
/// and what is sealed here with the same inputs has to come out byte for byte the same.
final class E2ETests: XCTestCase {
    struct Vectors: Decodable {
        struct Person: Decodable {
            var id: String
            var privateKey: String
            var publicKey: String
        }
        struct Direct: Decodable {
            var nonce: String
            var payload: Payload
            var ciphertext: String
        }
        struct Group: Decodable {
            var epoch: Int
            var groupKey: String
            var wrappedForBobByAlice: String
            var messageNonce: String
            var payload: Payload
            var ciphertext: String
        }
        struct File: Decodable {
            var key: String
            var plaintextUtf8: String
            var blob: String
        }
        var alice: Person
        var bob: Person
        var conversationId: String
        var clientId: String
        var direct: Direct
        var group: Group
        var file: File
    }

    func vectors() throws -> Vectors {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "e2e-vectors", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }

    func identity(_ person: Vectors.Person) throws -> E2E.Identity {
        try XCTUnwrap(E2E.Identity(privateKey: XCTUnwrap(Data(base64Encoded: person.privateKey))))
    }

    func testPublicKeysMatchTheReference() throws {
        let v = try vectors()
        XCTAssertEqual(try identity(v.alice).publicKey, v.alice.publicKey)
        XCTAssertEqual(try identity(v.bob).publicKey, v.bob.publicKey)
    }

    func testDirectMessageOpensOnBothSides() throws {
        let v = try vectors()
        let alice = try XCTUnwrap(E2E.directKey(identity(v.alice), theirPublic: v.bob.publicKey, conversationId: v.conversationId))
        let bob = try XCTUnwrap(E2E.directKey(identity(v.bob), theirPublic: v.alice.publicKey, conversationId: v.conversationId))
        for key in [alice, bob] {
            let payload = E2E.openMessage(v.direct.ciphertext, key: key, conversationId: v.conversationId, senderId: v.alice.id, clientId: v.clientId)
            XCTAssertEqual(payload, v.direct.payload)
        }
        // Uppercase ids, as iOS writes UUIDs, give the same key and the same associated data.
        let upper = try XCTUnwrap(E2E.directKey(identity(v.bob), theirPublic: v.alice.publicKey, conversationId: v.conversationId.uppercased()))
        XCTAssertNotNil(E2E.openMessage(v.direct.ciphertext, key: upper, conversationId: v.conversationId.uppercased(), senderId: v.alice.id.uppercased(), clientId: v.clientId.uppercased()))
    }

    func testMovedOrAlteredBoxesDoNotOpen() throws {
        let v = try vectors()
        let key = try XCTUnwrap(E2E.directKey(identity(v.bob), theirPublic: v.alice.publicKey, conversationId: v.conversationId))
        XCTAssertNil(E2E.openMessage(v.direct.ciphertext, key: key, conversationId: v.conversationId, senderId: v.bob.id, clientId: v.clientId), "another author")
        XCTAssertNil(E2E.openMessage(v.direct.ciphertext, key: key, conversationId: v.conversationId, senderId: v.alice.id, clientId: v.alice.id), "another message")
        let other = try XCTUnwrap(E2E.directKey(identity(v.bob), theirPublic: v.alice.publicKey, conversationId: v.alice.id))
        XCTAssertNil(E2E.openMessage(v.direct.ciphertext, key: other, conversationId: v.alice.id, senderId: v.alice.id, clientId: v.clientId), "another chat")
        var box = try XCTUnwrap(Data(base64Encoded: v.direct.ciphertext))
        box[20] ^= 1
        XCTAssertNil(E2E.openMessage(box.base64EncodedString(), key: key, conversationId: v.conversationId, senderId: v.alice.id, clientId: v.clientId), "altered")
        box[0] = 2
        XCTAssertNil(E2E.open(box, key: key, aad: ""), "another protocol version")
    }

    func testSealingWithTheSameNonceGivesTheSameBytes() throws {
        let v = try vectors()
        let key = try XCTUnwrap(E2E.directKey(identity(v.alice), theirPublic: v.bob.publicKey, conversationId: v.conversationId))
        // The reference sealed JSON.stringify(payload): the same bytes are sealed here to compare the boxes.
        let plain = Data(#"{"v":1,"kind":"text","text":"Hola, ¿qué tal? 👋"}"#.utf8)
        let aad = E2E.messageAad(conversationId: v.conversationId, senderId: v.alice.id, clientId: v.clientId)
        let box = E2E.seal(plain, key: key, aad: aad, nonce: Data(base64Encoded: v.direct.nonce))
        XCTAssertEqual(box?.base64EncodedString(), v.direct.ciphertext)
    }

    func testGroupKeyUnwrapsAndOpensTheMessage() throws {
        let v = try vectors()
        let groupKey = try XCTUnwrap(E2E.unwrapGroupKey(
            v.group.wrappedForBobByAlice, for: identity(v.bob), wrapperPublic: v.alice.publicKey, conversationId: v.conversationId, epoch: v.group.epoch, myId: v.bob.id
        ))
        XCTAssertEqual(groupKey.base64EncodedString(), v.group.groupKey)
        let key = E2E.groupMessageKey(groupKey, conversationId: v.conversationId)
        XCTAssertEqual(E2E.openMessage(v.group.ciphertext, key: key, conversationId: v.conversationId, senderId: v.alice.id, clientId: v.clientId), v.group.payload)
        // A copy sealed for Bob does not open as anybody else's, nor as another epoch's.
        XCTAssertNil(E2E.unwrapGroupKey(v.group.wrappedForBobByAlice, for: try identity(v.bob), wrapperPublic: v.alice.publicKey, conversationId: v.conversationId, epoch: v.group.epoch + 1, myId: v.bob.id))
        XCTAssertNil(E2E.unwrapGroupKey(v.group.wrappedForBobByAlice, for: try identity(v.bob), wrapperPublic: v.alice.publicKey, conversationId: v.conversationId, epoch: v.group.epoch, myId: v.alice.id))
    }

    func testWrapRoundTrip() throws {
        let v = try vectors()
        let key = E2E.newGroupKey()
        let wrapped = try XCTUnwrap(E2E.wrapGroupKey(key, by: identity(v.alice), memberPublic: v.bob.publicKey, conversationId: v.conversationId, epoch: 7, memberId: v.bob.id))
        XCTAssertEqual(E2E.unwrapGroupKey(wrapped, for: try identity(v.bob), wrapperPublic: v.alice.publicKey, conversationId: v.conversationId, epoch: 7, myId: v.bob.id), key)
    }

    func testFileOpensAndRoundTrips() throws {
        let v = try vectors()
        let plain = E2E.openFile(try XCTUnwrap(Data(base64Encoded: v.file.blob)), key: v.file.key)
        XCTAssertEqual(plain.map { String(decoding: $0, as: UTF8.self) }, v.file.plaintextUtf8)
        let bytes = Data((0..<5000).map { UInt8($0 % 251) })
        let sealed = try XCTUnwrap(E2E.sealFile(bytes))
        XCTAssertNotEqual(sealed.blob, bytes)
        XCTAssertEqual(E2E.openFile(sealed.blob, key: sealed.key), bytes)
        XCTAssertNil(E2E.openFile(sealed.blob, key: v.file.key))
    }

    func testReactionRoundTrip() throws {
        let v = try vectors()
        let key = try XCTUnwrap(E2E.directKey(identity(v.alice), theirPublic: v.bob.publicKey, conversationId: v.conversationId))
        let sealed = try XCTUnwrap(E2E.sealReaction("❤️", key: key, conversationId: v.conversationId, userId: v.bob.id, messageId: v.clientId))
        XCTAssertEqual(E2E.openReaction(sealed, key: key, conversationId: v.conversationId, userId: v.bob.id, messageId: v.clientId), "❤️")
        XCTAssertNil(E2E.openReaction(sealed, key: key, conversationId: v.conversationId, userId: v.alice.id, messageId: v.clientId))
    }

    func testANewIdentityIsUsable() throws {
        let fresh = E2E.Identity()
        XCTAssertEqual(fresh.privateKey.count, 32)
        XCTAssertEqual(Data(base64Encoded: fresh.publicKey)?.count, 32)
        XCTAssertEqual(E2E.Identity(privateKey: fresh.privateKey)?.publicKey, fresh.publicKey)
        XCTAssertNil(E2E.Identity(privateKey: Data([1, 2, 3])))
    }

    func testAnotherKeyUnderTheSameVersionIsAChange() {
        var book = KeyBook()
        func user(_ key: String, _ version: Int) -> User { User(id: "ana", username: "ana", displayName: "Ana", publicKey: key, keyVersion: version) }
        XCTAssertFalse(book.learn(user("uno", 1)), "the first one is not a change")
        XCTAssertFalse(book.learn(user("uno", 1)))
        XCTAssertTrue(book.learn(user("otra", 1)), "swapped without raising the version")
        XCTAssertTrue(book.learn(user("dos", 2)))
        XCTAssertFalse(book.learn(user("dos", 2)))
    }
}
