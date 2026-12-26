import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The public keys this phone has seen for each person, by version. A contact who changes key
/// (new phone) keeps the old one here, so the messages from before still open.
public struct KeyBook: Codable, Sendable, Equatable {
    public private(set) var keys: [String: [Int: String]] = [:]

    public init() {}

    /// True when the person already had a different key: worth telling the user.
    @discardableResult
    public mutating func learn(_ user: User) -> Bool {
        guard let key = user.publicKey else { return false }
        let known = keys[user.id] ?? [:]
        // Whatever version the server gives it: a new key under an old number is a change too.
        let changed = !known.isEmpty && !known.values.contains(key)
        keys[user.id, default: [:]][user.keyVersion] = key
        return changed
    }

    public func key(of userId: String, version: Int?) -> String? {
        guard let known = keys[userId] else { return nil }
        if let version, let exact = known[version] { return exact }
        return known.max { $0.key < $1.key }?.value
    }

    /// Newest first.
    public func allKeys(of userId: String) -> [String] {
        (keys[userId] ?? [:]).sorted { $0.key > $1.key }.map(\.value)
    }
}

/// Opens what arrives and seals what goes out. The only place where keys and messages meet.
public actor Messenger {
    /// What is worth keeping between launches: seen keys and opened group keys.
    public struct Memory: Codable, Sendable, Equatable {
        public var book = KeyBook()
        /// chat id → epoch → group key (base64)
        public var groupKeys: [String: [Int: String]] = [:]
        /// chat id → epochs whose key was opened with a public key only the server vouches for.
        /// They are good for reading what was said, never for writing.
        public var readOnly: [String: Set<Int>]?

        public init() {}
    }

    public let api: APIClient
    public let myId: String
    private var identity: E2E.Identity
    private var myKeyVersion: Int
    private var memory: Memory
    private var directKeys: [String: SymmetricKey] = [:]
    /// The group epoch each chat's keys were last fetched at, so a missing key is not asked for twice.
    private var fetchedAt: [String: Int] = [:]
    private var changedKeys: Set<String> = []

    public init(api: APIClient, account: Account, identity: E2E.Identity, memory: Memory = Memory()) {
        self.api = api
        myId = account.id
        self.identity = identity
        myKeyVersion = account.user.keyVersion
        self.memory = memory
        self.memory.book.learn(account.user)
    }

    public func snapshot() -> Memory { memory }

    public var publicKey: String { identity.publicKey }

    /// Whether this phone holds the key the server lists for the account.
    public func matches(_ account: Account) -> Bool {
        account.user.publicKey == identity.publicKey
    }

    /// Remembers the keys of the people in view.
    public func learn(_ users: [User]) {
        for user in users where memory.book.learn(user) { changedKeys.insert(user.id) }
    }

    /// Who changed key since the last time this was asked: worth a line in their chat.
    public func takeKeyChanges() -> Set<String> {
        defer { changedKeys = [] }
        return changedKeys
    }

    public func learn(_ conversations: [Conversation]) {
        for conversation in conversations { learn(conversation.members.map(\.user)) }
    }

    public func update(account: Account) {
        myKeyVersion = account.user.keyVersion
        memory.book.learn(account.user)
    }

    // MARK: Keys

    private func directKey(_ conversation: Conversation, peerVersion: Int?) -> SymmetricKey? {
        guard let peer = conversation.peer(of: myId) else { return nil }
        guard let theirs = memory.book.key(of: peer.id, version: peerVersion) ?? peer.user.publicKey else { return nil }
        let name = "\(conversation.id)|\(theirs)"
        if let ready = directKeys[name] { return ready }
        let key = E2E.directKey(identity, theirPublic: theirs, conversationId: conversation.id)
        directKeys[name] = key
        return key
    }

    private func groupKey(_ conversation: Conversation, epoch: Int) async -> Data? {
        if let known = memory.groupKeys[conversation.id]?[epoch], let data = Data(base64Encoded: known) { return data }
        // Already asked at this epoch or a later one and it was not there: asking again changes nothing.
        if let asked = fetchedAt[conversation.id], asked >= max(epoch, conversation.epoch) { return nil }
        guard let entries = try? await api.groupKeys(conversation.id) else { return nil }
        fetchedAt[conversation.id] = max(epoch, conversation.epoch)
        for entry in entries where memory.groupKeys[conversation.id]?[entry.epoch] == nil {
            let wrapper = entry.wrappedBy?.lowercased() ?? ""
            var candidates = memory.book.allKeys(of: wrapper)
            if let current = conversation.member(wrapper)?.user.publicKey, !candidates.contains(current) { candidates.insert(current, at: 0) }
            // Whoever sealed it may have left, changed key or deleted the account before this phone met them.
            let known = Set(candidates)
            if let noted = entry.wrapperKey, !known.contains(noted) { candidates.append(noted) }
            for candidate in candidates {
                if let key = E2E.unwrapGroupKey(entry.wrappedKey, for: identity, wrapperPublic: candidate, conversationId: conversation.id, epoch: entry.epoch, myId: myId) {
                    remember(key, for: conversation.id, epoch: entry.epoch)
                    if !known.contains(candidate) { memory.readOnly = (memory.readOnly ?? [:]).merging([conversation.id: [entry.epoch]]) { $0.union($1) } }
                    break
                }
            }
        }
        return memory.groupKeys[conversation.id]?[epoch].flatMap { Data(base64Encoded: $0) }
    }

    /// The group with a key this phone can write with: a new one if somebody left since the last was
    /// made, or if the current one came from a person this phone knows nothing about.
    private func writable(_ conversation: Conversation, evenIfMarked: Bool = true) async throws -> Conversation {
        guard conversation.isGroup else { return conversation }
        if conversation.needsRotation, evenIfMarked { return try await rotate(conversation) }
        _ = await groupKey(conversation, epoch: conversation.epoch)
        guard memory.readOnly?[conversation.id]?.contains(conversation.epoch) == true else { return conversation }
        return try await rotate(conversation)
    }

    private func messageKey(_ conversation: Conversation, epoch: Int, peerVersion: Int?) async -> SymmetricKey? {
        if conversation.isGroup {
            return await groupKey(conversation, epoch: epoch).map { E2E.groupMessageKey($0, conversationId: conversation.id) }
        }
        return directKey(conversation, peerVersion: peerVersion)
    }

    // MARK: Opening

    public func open(_ sealed: SealedMessage, in conversation: Conversation) async -> ChatMessage {
        learn(conversation.members.map(\.user))
        let senderId = sealed.senderId ?? ""
        func gone(_ body: ChatMessage.Body) -> ChatMessage {
            ChatMessage(
                id: sealed.id, seq: sealed.seq, conversationId: sealed.conversationId, senderId: senderId, clientId: sealed.clientId ?? sealed.id,
                createdAt: sealed.createdAt, body: body, ephemeral: sealed.ephemeral
            )
        }
        if sealed.unsentAt != nil { return gone(.unsent) }
        if sealed.expiredAt != nil { return gone(.expired) }
        guard let ciphertext = sealed.ciphertext, let clientId = sealed.clientId else { return gone(.locked) }
        // In a 1 to 1 chat the message says which key version each side had: [sender, the other].
        let peerVersion: Int? = sealed.keyVersions.count == 2 ? (senderId == myId ? sealed.keyVersions[1] : sealed.keyVersions[0]) : nil
        guard let key = await messageKey(conversation, epoch: sealed.epoch, peerVersion: peerVersion),
              let payload = E2E.openMessage(ciphertext, key: key, conversationId: sealed.conversationId, senderId: senderId, clientId: clientId),
              payload.kind.isMessage else {
            return gone(.locked)
        }
        var reactions: [ChatMessage.Reaction] = []
        for reaction in sealed.reactions {
            // In a 1 to 1 chat the reaction may be newer than a change of key that came after the message.
            let keys = conversation.isGroup
                ? [await messageKey(conversation, epoch: reaction.epoch, peerVersion: nil)]
                : [key, directKey(conversation, peerVersion: nil)]
            for case let reactionKey? in keys {
                guard let emoji = E2E.openReaction(reaction.ciphertext, key: reactionKey, conversationId: sealed.conversationId, userId: reaction.userId, messageId: sealed.id) else { continue }
                reactions.append(.init(userId: reaction.userId, emoji: emoji))
                break
            }
        }
        var message = ChatMessage(payload: payload, sealed: sealed, senderId: senderId, reactions: reactions)
        // The edit is sealed by the same author as the message. One that does not open, or is about
        // something else, is ignored: the original text stays.
        if let edit = sealed.edit, case .text = message.body,
           let changed = openAction(ciphertext: edit.ciphertext, clientId: edit.clientId, senderId: senderId, keyVersions: edit.keyVersions, in: conversation),
           changed.kind == .edit, changed.target == sealed.id, let text = changed.text {
            message.body = .text(text)
            message.editedAt = edit.at
        }
        return message
    }

    // MARK: Actions on messages of a 1 to 1 chat

    public struct SealedAction: Sendable, Equatable {
        public var ciphertext: String
        public var keyVersions: [Int]
    }

    private static let noKey = APIError(status: 0, message: "No se pudo cifrar en este teléfono.", code: "no_key")

    /// Seals an edit or a "delete for both" for the other person and for my other devices.
    public func sealAction(_ payload: Payload, in conversation: Conversation, clientId: String) throws -> SealedAction {
        guard !conversation.isGroup, payload.kind == .edit || payload.kind == .delete, let peer = conversation.peer(of: myId),
              let key = directKey(conversation, peerVersion: peer.user.keyVersion),
              let ciphertext = E2E.sealMessage(payload, key: key, conversationId: conversation.id, senderId: myId, clientId: clientId) else {
            throw Self.noKey
        }
        return SealedAction(ciphertext: ciphertext, keyVersions: [myKeyVersion, peer.user.keyVersion])
    }

    /// Opens an edit or a delete that `senderId` sealed. Nil unless that person, with a key this
    /// phone knows as theirs, sealed it for this chat under that client id.
    public func openAction(ciphertext: String, clientId: String, senderId: String, keyVersions: [Int], in conversation: Conversation) -> Payload? {
        guard !conversation.isGroup, conversation.member(senderId) != nil else { return nil }
        let peerVersion: Int? = keyVersions.count == 2 ? (senderId == myId ? keyVersions[1] : keyVersions[0]) : nil
        // The key may have changed between the message and what was done to it.
        for key in [directKey(conversation, peerVersion: peerVersion), directKey(conversation, peerVersion: nil)] {
            guard let key, let payload = E2E.openMessage(ciphertext, key: key, conversationId: conversation.id, senderId: senderId, clientId: clientId) else { continue }
            return payload
        }
        return nil
    }

    /// Seals a "delete for me" or an "empty the chat" for my other devices. Nobody else can open
    /// it or make one, the server included.
    public func sealOwn(_ payload: Payload, conversationId: String, clientId: String) throws -> SealedAction {
        guard payload.kind == .hide || payload.kind == .clear, let key = E2E.selfKey(identity, conversationId: conversationId),
              let ciphertext = E2E.sealMessage(payload, key: key, conversationId: conversationId, senderId: myId, clientId: clientId) else {
            throw Self.noKey
        }
        return SealedAction(ciphertext: ciphertext, keyVersions: [myKeyVersion])
    }

    public func openOwn(ciphertext: String, clientId: String, conversationId: String) -> Payload? {
        guard let key = E2E.selfKey(identity, conversationId: conversationId) else { return nil }
        return E2E.openMessage(ciphertext, key: key, conversationId: conversationId, senderId: myId, clientId: clientId)
    }

    /// Seals a reaction for a 1 to 1 chat.
    public func sealReaction(_ emoji: String, to messageId: String, in conversation: Conversation) throws -> String {
        guard !conversation.isGroup, let key = directKey(conversation, peerVersion: conversation.peer(of: myId)?.user.keyVersion),
              let sealed = E2E.sealReaction(emoji, key: key, conversationId: conversation.id, userId: myId, messageId: messageId) else {
            throw APIError(status: 0, message: "No se pudo cifrar la reacción en este teléfono.", code: "no_key")
        }
        return sealed
    }

    /// In the order given.
    public func open(_ sealed: [SealedMessage], in conversation: Conversation) async -> [ChatMessage] {
        var opened: [ChatMessage] = []
        opened.reserveCapacity(sealed.count)
        for message in sealed { opened.append(await open(message, in: conversation)) }
        return opened
    }

    // MARK: Sending

    public struct Sent: Sendable {
        public var sealed: SealedMessage
        public var message: ChatMessage
        /// The chat as it is now, when sending had to change it (a new group key).
        public var conversation: Conversation?
    }

    /// Seals and sends. In a group whose key is out of date it makes the new key first, and if the
    /// group changed in the meantime it tries once more with the fresh state.
    public func send(_ payload: Payload, to conversation: Conversation, clientId: String, ephemeral: Bool = false) async throws -> Sent {
        do {
            return try await sendOnce(payload, to: conversation, clientId: clientId, ephemeral: ephemeral)
        } catch let error as APIError where error.code == "stale_epoch" || error.code == "keys_mismatch" {
            let fresh = try await api.conversation(conversation.id)
            learn(fresh.members.map(\.user))
            var sent = try await sendOnce(payload, to: fresh, clientId: clientId, ephemeral: ephemeral)
            sent.conversation = sent.conversation ?? fresh
            return sent
        }
    }

    private func sendOnce(_ payload: Payload, to given: Conversation, clientId: String, ephemeral: Bool) async throws -> Sent {
        var conversation = given
        var changed: Conversation?
        learn(conversation.members.map(\.user))
        let ready = try await writable(conversation)
        if ready.epoch != conversation.epoch {
            conversation = ready
            changed = ready
        }
        let peer = conversation.peer(of: myId)
        guard let key = await messageKey(conversation, epoch: conversation.epoch, peerVersion: peer?.user.keyVersion),
              let ciphertext = E2E.sealMessage(payload, key: key, conversationId: conversation.id, senderId: myId, clientId: clientId) else {
            throw APIError(status: 0, message: "No se pudo cifrar el mensaje en este teléfono.", code: "no_key")
        }
        let sealed = try await api.sendMessage(
            to: conversation.id, clientId: clientId, ciphertext: ciphertext, epoch: conversation.isGroup ? conversation.epoch : 0,
            keyVersions: peer.map { [myKeyVersion, $0.user.keyVersion] } ?? [myKeyVersion],
            mediaIds: (payload.media ?? []).map(\.id), ephemeral: ephemeral
        )
        return Sent(sealed: sealed, message: await open(sealed, in: conversation), conversation: changed)
    }

    /// Nil emoji takes the reaction away.
    public func react(_ emoji: String?, to message: ChatMessage, in given: Conversation) async throws -> SealedMessage {
        guard let emoji else { return try await api.react(to: message.id, ciphertext: nil, epoch: 0) }
        let conversation = try await writable(given, evenIfMarked: false)
        guard let key = await messageKey(conversation, epoch: conversation.epoch, peerVersion: conversation.peer(of: myId)?.user.keyVersion),
              let sealed = E2E.sealReaction(emoji, key: key, conversationId: conversation.id, userId: myId, messageId: message.id) else {
            throw APIError(status: 0, message: "No se pudo cifrar la reacción en este teléfono.", code: "no_key")
        }
        return try await api.react(to: message.id, ciphertext: sealed, epoch: conversation.isGroup ? conversation.epoch : 0)
    }

    // MARK: Files

    /// Seals a file on the phone and uploads the sealed bytes. The key only ever travels inside a message.
    public func upload(_ bytes: Data, mime: String, width: Int? = nil, height: Int? = nil, durationMs: Int? = nil, waveform: [Int]? = nil) async throws -> Payload.Media {
        guard let sealed = E2E.sealFile(bytes) else {
            throw APIError(status: 0, message: "No se pudo cifrar el archivo en este teléfono.", code: "no_key")
        }
        let id = try await api.upload(blob: sealed.blob)
        return Payload.Media(id: id, key: sealed.key, mime: mime, width: width, height: height, durationMs: durationMs, waveform: waveform)
    }

    public func download(_ media: Payload.Media) async throws -> Data {
        let blob = try await api.download(mediaId: media.id)
        guard let bytes = E2E.openFile(blob, key: media.key) else {
            throw APIError(status: 0, message: "El archivo no se puede abrir.", code: "no_key")
        }
        return bytes
    }

    // MARK: Groups

    /// A fresh key for the next epoch, sealed for each member.
    private func newEpoch(conversationId: String, epoch: Int, members: [User]) throws -> (key: Data, wrapped: [WrappedKey]) {
        let key = E2E.newGroupKey()
        var wrapped: [WrappedKey] = []
        for member in members {
            let theirs = member.id == myId ? identity.publicKey : member.publicKey
            guard let theirs, let box = E2E.wrapGroupKey(key, by: identity, memberPublic: theirs, conversationId: conversationId, epoch: epoch, memberId: member.id) else {
                throw APIError(status: 0, message: "\(member.name) todavía no puede recibir mensajes cifrados.", code: "no_key")
            }
            wrapped.append(WrappedKey(userId: member.id, wrappedKey: box))
        }
        return (key, wrapped)
    }

    private func remember(_ key: Data, for conversationId: String, epoch: Int) {
        memory.groupKeys[conversationId, default: [:]][epoch] = key.base64EncodedString()
        memory.readOnly?[conversationId]?.remove(epoch)
    }

    public func createGroup(title: String, avatarEmoji: String?, members: [User]) async throws -> Conversation {
        let id = UUID().uuidString.lowercased()
        let everyone = [User(id: myId, username: "", displayName: "", publicKey: identity.publicKey)] + members.filter { $0.id != myId }
        learn(members)
        let fresh = try newEpoch(conversationId: id, epoch: 1, members: everyone)
        let conversation = try await api.createGroup(id: id, title: title, avatarEmoji: avatarEmoji, memberIds: members.map(\.id).filter { $0 != myId }, keys: fresh.wrapped)
        remember(fresh.key, for: conversation.id, epoch: conversation.epoch)
        return conversation
    }

    /// The new key is sealed for the members and keys the group has now, not the ones on screen.
    public func addMembers(_ users: [User], to given: Conversation) async throws -> Conversation {
        let conversation = try await api.conversation(given.id)
        learn(conversation.members.map(\.user) + users)
        let epoch = conversation.epoch + 1
        let everyone = conversation.members.map(\.user) + users.filter { conversation.member($0.id) == nil }
        let fresh = try newEpoch(conversationId: conversation.id, epoch: epoch, members: everyone)
        let updated = try await api.addMembers(users.map(\.id), to: conversation.id, epoch: epoch, keys: fresh.wrapped)
        remember(fresh.key, for: conversation.id, epoch: epoch)
        return updated
    }

    /// Only the owner can. The rest get a key the removed person never sees.
    public func removeMember(_ userId: String, from given: Conversation) async throws {
        let conversation = try await api.conversation(given.id)
        learn(conversation.members.map(\.user))
        let epoch = conversation.epoch + 1
        let rest = conversation.members.map(\.user).filter { $0.id != userId }
        let fresh = try newEpoch(conversationId: conversation.id, epoch: epoch, members: rest)
        try await api.removeMember(userId, from: conversation.id, epoch: epoch, keys: fresh.wrapped)
        remember(fresh.key, for: conversation.id, epoch: epoch)
    }

    public func leave(_ conversation: Conversation) async throws {
        try await api.leaveGroup(conversation.id, myId: myId)
        forget(conversationId: conversation.id)
    }

    /// Makes the new key after somebody left or changed their own.
    public func rotate(_ conversation: Conversation) async throws -> Conversation {
        let epoch = conversation.epoch + 1
        let fresh = try newEpoch(conversationId: conversation.id, epoch: epoch, members: conversation.members.map(\.user))
        let updated = try await api.rotateGroup(conversation.id, epoch: epoch, keys: fresh.wrapped)
        remember(fresh.key, for: conversation.id, epoch: epoch)
        return updated
    }

    public func forget(conversationId: String) {
        memory.groupKeys[conversationId] = nil
        memory.readOnly?[conversationId] = nil
        fetchedAt[conversationId] = nil
    }
}
