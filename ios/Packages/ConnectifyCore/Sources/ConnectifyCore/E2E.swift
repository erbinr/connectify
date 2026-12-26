import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// End-to-end encryption, protocol v1. The written definition is docs/e2e.md and the reference is
/// server/src/e2e.ts; the vectors in docs/e2e-vectors.json have to open here.
///
///     identity      X25519 key pair per account
///     direct chat   HKDF-SHA256(X25519(mine, theirs), salt = chat id, info = "connectify/v1/direct")
///     own devices   HKDF-SHA256(X25519(mine, my public), salt = chat id, info = "connectify/v1/self")
///     group chat    random 32-byte key per epoch, wrapped for each member
///     sealing       AES-256-GCM. Box: 0x01 | nonce (12) | ciphertext | tag (16)
public enum E2E: Sendable {
    public static let version: UInt8 = 1
    static let directInfo = "connectify/v1/direct"
    static let selfInfo = "connectify/v1/self"
    static let groupInfo = "connectify/v1/group"
    static let wrapInfo = "connectify/v1/group-wrap"
    static let fileAad = "connectify/v1/file"

    /// The account's key pair. The private half never leaves the phone's keychain.
    public struct Identity: Sendable {
        /// The 32 raw bytes, as the keychain keeps them.
        public let privateKey: Data
        public let publicKey: String

        public init() {
            let key = Curve25519.KeyAgreement.PrivateKey()
            privateKey = key.rawRepresentation
            publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        }

        public init?(privateKey: Data) {
            guard privateKey.count == 32, let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey) else { return nil }
            self.privateKey = key.rawRepresentation
            publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        }

        func shared(with theirPublic: String) -> SharedSecret? {
            guard let raw = Data(base64Encoded: theirPublic), raw.count == 32,
                  let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw),
                  let mine = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey) else { return nil }
            return try? mine.sharedSecretFromKeyAgreement(with: theirs)
        }
    }

    // MARK: Keys

    public static func directKey(_ identity: Identity, theirPublic: String, conversationId: String) -> SymmetricKey? {
        identity.shared(with: theirPublic)?.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: Data(conversationId.lowercased().utf8), sharedInfo: Data(directInfo.utf8), outputByteCount: 32
        )
    }

    /// For what one device tells the same person's other devices: "delete for me" and "empty the chat".
    /// Only somebody with the account's private key can make it, so the server cannot forge either.
    public static func selfKey(_ identity: Identity, conversationId: String) -> SymmetricKey? {
        identity.shared(with: identity.publicKey)?.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: Data(conversationId.lowercased().utf8), sharedInfo: Data(selfInfo.utf8), outputByteCount: 32
        )
    }

    public static func newGroupKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    /// The key the messages of a group epoch are sealed with, from that epoch's group key.
    public static func groupMessageKey(_ groupKey: Data, conversationId: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: groupKey), salt: Data(conversationId.lowercased().utf8), info: Data(groupInfo.utf8), outputByteCount: 32
        )
    }

    static func wrapKey(_ identity: Identity, theirPublic: String, conversationId: String) -> SymmetricKey? {
        identity.shared(with: theirPublic)?.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: Data(conversationId.lowercased().utf8), sharedInfo: Data(wrapInfo.utf8), outputByteCount: 32
        )
    }

    // MARK: Boxes

    public static func seal(_ plain: Data, key: SymmetricKey, aad: String, nonce: Data? = nil) -> Data? {
        let chosen = nonce.flatMap { try? AES.GCM.Nonce(data: $0) } ?? AES.GCM.Nonce()
        if nonce != nil, nonce?.count != 12 { return nil }
        guard let box = try? AES.GCM.seal(plain, using: key, nonce: chosen, authenticating: Data(aad.utf8)) else { return nil }
        var out = Data([version])
        out.append(contentsOf: chosen)
        out.append(box.ciphertext)
        out.append(box.tag)
        return out
    }

    /// Nil when the box was not sealed with this key for this place, or was altered.
    public static func open(_ box: Data, key: SymmetricKey, aad: String) -> Data? {
        let bytes = Data(box)
        guard bytes.count >= 1 + 12 + 16, bytes[0] == version else { return nil }
        guard let nonce = try? AES.GCM.Nonce(data: bytes[1..<13]) else { return nil }
        let tagStart = bytes.count - 16
        guard let sealed = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: bytes[13..<tagStart], tag: bytes[tagStart...]) else { return nil }
        return try? AES.GCM.open(sealed, using: key, authenticating: Data(aad.utf8))
    }

    public static func messageAad(conversationId: String, senderId: String, clientId: String) -> String {
        "\(conversationId)|\(senderId)|\(clientId)".lowercased()
    }

    public static func reactionAad(conversationId: String, userId: String, messageId: String) -> String {
        "\(conversationId)|\(userId)|\(messageId)|reaction".lowercased()
    }

    public static func wrapAad(conversationId: String, epoch: Int, memberId: String) -> String {
        "\(conversationId)|\(epoch)|\(memberId)|wrap".lowercased()
    }

    // MARK: Messages

    public static func sealMessage(_ payload: Payload, key: SymmetricKey, conversationId: String, senderId: String, clientId: String, nonce: Data? = nil) -> String? {
        guard let plain = try? JSONEncoder().encode(payload) else { return nil }
        return seal(plain, key: key, aad: messageAad(conversationId: conversationId, senderId: senderId, clientId: clientId), nonce: nonce)?.base64EncodedString()
    }

    public static func openMessage(_ ciphertext: String, key: SymmetricKey, conversationId: String, senderId: String, clientId: String) -> Payload? {
        guard let box = Data(base64Encoded: ciphertext),
              let plain = open(box, key: key, aad: messageAad(conversationId: conversationId, senderId: senderId, clientId: clientId)),
              let payload = try? JSONDecoder().decode(Payload.self, from: plain), payload.v == 1 else { return nil }
        return payload
    }

    public static func sealReaction(_ emoji: String, key: SymmetricKey, conversationId: String, userId: String, messageId: String) -> String? {
        seal(Data(emoji.utf8), key: key, aad: reactionAad(conversationId: conversationId, userId: userId, messageId: messageId))?.base64EncodedString()
    }

    public static func openReaction(_ ciphertext: String, key: SymmetricKey, conversationId: String, userId: String, messageId: String) -> String? {
        guard let box = Data(base64Encoded: ciphertext),
              let plain = open(box, key: key, aad: reactionAad(conversationId: conversationId, userId: userId, messageId: messageId)) else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    // MARK: Group keys

    /// A group key for one member, sealed by whoever made the epoch.
    public static func wrapGroupKey(_ groupKey: Data, by identity: Identity, memberPublic: String, conversationId: String, epoch: Int, memberId: String, nonce: Data? = nil) -> String? {
        guard let key = wrapKey(identity, theirPublic: memberPublic, conversationId: conversationId) else { return nil }
        return seal(groupKey, key: key, aad: wrapAad(conversationId: conversationId, epoch: epoch, memberId: memberId), nonce: nonce)?.base64EncodedString()
    }

    public static func unwrapGroupKey(_ wrapped: String, for identity: Identity, wrapperPublic: String, conversationId: String, epoch: Int, myId: String) -> Data? {
        guard let box = Data(base64Encoded: wrapped), let key = wrapKey(identity, theirPublic: wrapperPublic, conversationId: conversationId) else { return nil }
        let plain = open(box, key: key, aad: wrapAad(conversationId: conversationId, epoch: epoch, memberId: myId))
        return plain?.count == 32 ? plain : nil
    }

    // MARK: Files

    /// A photo or a voice note: sealed with its own random key, which travels inside the message.
    public static func sealFile(_ bytes: Data) -> (blob: Data, key: String)? {
        let key = SymmetricKey(size: .bits256)
        guard let blob = seal(bytes, key: key, aad: fileAad) else { return nil }
        return (blob, key.withUnsafeBytes { Data($0) }.base64EncodedString())
    }

    public static func openFile(_ blob: Data, key: String) -> Data? {
        guard let raw = Data(base64Encoded: key), raw.count == 32 else { return nil }
        return open(blob, key: SymmetricKey(data: raw), aad: fileAad)
    }
}

/// What is inside a message once it is open.
public struct Payload: Codable, Sendable, Equatable {
    /// The first three are messages. The rest act on messages of a 1 to 1 chat that are already on
    /// the phones: `edit` and `delete` come from their author, `hide` and `clear` from another
    /// device of the same person.
    public enum Kind: String, Codable, Sendable {
        case text, photo, voice, edit, delete, hide, clear

        public var isMessage: Bool { self == .text || self == .photo || self == .voice }
    }

    public struct Media: Codable, Sendable, Equatable, Identifiable {
        /// The file's id on the server.
        public var id: String
        /// The key that opens it: 32 bytes, base64.
        public var key: String
        public var mime: String
        public var width: Int?
        public var height: Int?
        public var durationMs: Int?
        /// 50 bars from 0 to 255.
        public var waveform: [Int]?

        public init(id: String, key: String, mime: String, width: Int? = nil, height: Int? = nil, durationMs: Int? = nil, waveform: [Int]? = nil) {
            self.id = id
            self.key = key
            self.mime = mime
            self.width = width
            self.height = height
            self.durationMs = durationMs
            self.waveform = waveform
        }
    }

    public var v: Int
    public var kind: Kind
    public var text: String?
    /// The id of the message this one answers.
    public var replyTo: String?
    public var media: [Media]?
    /// The id of the message an edit or a delete is about.
    public var target: String?
    /// `hide`: the ids of the messages to take out of this person's view.
    public var targets: [String]?
    /// `clear`: everything in the chat up to this moment goes. Unix seconds.
    public var through: Double?

    public init(kind: Kind, text: String? = nil, replyTo: String? = nil, media: [Media]? = nil) {
        v = 1
        self.kind = kind
        self.text = text
        self.replyTo = replyTo
        self.media = media
    }

    public static func edit(_ messageId: String, text: String) -> Payload {
        var payload = Payload(kind: .edit, text: text)
        payload.target = messageId.lowercased()
        return payload
    }

    public static func delete(_ messageId: String) -> Payload {
        var payload = Payload(kind: .delete)
        payload.target = messageId.lowercased()
        return payload
    }

    public static func hide(_ messageIds: [String]) -> Payload {
        var payload = Payload(kind: .hide)
        payload.targets = messageIds.map { $0.lowercased() }
        return payload
    }

    public static func clear(through date: Date) -> Payload {
        var payload = Payload(kind: .clear)
        payload.through = date.timeIntervalSince1970
        return payload
    }

    public static func text(_ text: String, replyTo: String? = nil) -> Payload {
        Payload(kind: .text, text: text, replyTo: replyTo)
    }
}
