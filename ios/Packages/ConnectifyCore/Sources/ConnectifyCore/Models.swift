import Foundation

// The shapes the API answers with. Decoding is forgiving on purpose: a field the server adds or
// leaves empty must not stop the app from reading the rest.

extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, or fallback: T) -> T {
        ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
    }

    func optional<T: Decodable>(_ key: Key) -> T? {
        (try? decodeIfPresent(T.self, forKey: key)) ?? nil
    }
}

/// Somebody else, as the server shows them.
public struct User: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var username: String
    public var displayName: String
    public var bio: String
    public var avatarId: String?
    public var accentColor: String?
    /// X25519 public key, base64. Nil until the person finishes creating the profile.
    public var publicKey: String?
    public var keyVersion: Int
    /// The account that answers by itself, for trying the app out.
    public var demo: Bool
    public var lastSeenAt: Date?

    public init(
        id: String, username: String, displayName: String, bio: String = "", avatarId: String? = nil,
        accentColor: String? = nil, publicKey: String? = nil, keyVersion: Int = 0, demo: Bool = false, lastSeenAt: Date? = nil
    ) {
        self.id = id.lowercased()
        self.username = username
        self.displayName = displayName
        self.bio = bio
        self.avatarId = avatarId
        self.accentColor = accentColor
        self.publicKey = publicKey
        self.keyVersion = keyVersion
        self.demo = demo
        self.lastSeenAt = lastSeenAt
    }

    enum CodingKeys: String, CodingKey {
        case id, username, displayName, bio, avatarId, accentColor, publicKey, keyVersion, demo, lastSeenAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id).lowercased()
        username = c.value(.username, or: "")
        displayName = c.value(.displayName, or: username)
        bio = c.value(.bio, or: "")
        avatarId = c.optional(.avatarId)
        accentColor = c.optional(.accentColor)
        publicKey = c.optional(.publicKey)
        keyVersion = c.value(.keyVersion, or: 0)
        demo = c.value(.demo, or: false)
        lastSeenAt = c.optional(.lastSeenAt)
    }

    /// The name to show: the chosen one, or the username.
    public var name: String { displayName.isEmpty ? username : displayName }
    public var handle: String { "@\(username)" }
}

/// The signed-in account: what others see plus what only its owner does.
public struct Account: Codable, Sendable, Equatable {
    public var user: User
    /// `yyyy-MM-dd`
    public var birthDate: String?
    /// The fixed code others can add this account with.
    public var pin: String?
    public var role: String
    public var showLastSeen: Bool
    /// False until username, birth date and key are in place.
    public var onboarded: Bool
    public var createdAt: Date?
    /// "apple", "google"
    public var providers: [String]

    public var id: String { user.id }
    public var isAdmin: Bool { role == "admin" }

    enum CodingKeys: String, CodingKey {
        case birthDate, pin, role, showLastSeen, onboarded, createdAt, providers
    }

    public init(user: User, birthDate: String? = nil, pin: String? = nil, role: String = "user", showLastSeen: Bool = true, onboarded: Bool = true, createdAt: Date? = nil, providers: [String] = []) {
        self.user = user
        self.birthDate = birthDate
        self.pin = pin
        self.role = role
        self.showLastSeen = showLastSeen
        self.onboarded = onboarded
        self.createdAt = createdAt
        self.providers = providers
    }

    public init(from decoder: Decoder) throws {
        user = try User(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        birthDate = c.optional(.birthDate)
        pin = c.optional(.pin)
        role = c.value(.role, or: "user")
        showLastSeen = c.value(.showLastSeen, or: true)
        onboarded = c.value(.onboarded, or: false)
        createdAt = c.optional(.createdAt)
        providers = c.value(.providers, or: [])
    }

    public func encode(to encoder: Encoder) throws {
        try user.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(birthDate, forKey: .birthDate)
        try c.encodeIfPresent(pin, forKey: .pin)
        try c.encode(role, forKey: .role)
        try c.encode(showLastSeen, forKey: .showLastSeen)
        try c.encode(onboarded, forKey: .onboarded)
        try c.encodeIfPresent(createdAt, forKey: .createdAt)
        try c.encode(providers, forKey: .providers)
    }
}

public struct Friend: Codable, Sendable, Equatable, Identifiable {
    public var user: User
    public var favorite: Bool
    public var since: Date?

    public var id: String { user.id }

    enum CodingKeys: String, CodingKey { case favorite, since }

    public init(user: User, favorite: Bool = false, since: Date? = nil) {
        self.user = user
        self.favorite = favorite
        self.since = since
    }

    public init(from decoder: Decoder) throws {
        user = try User(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        favorite = c.value(.favorite, or: false)
        since = c.optional(.since)
    }

    public func encode(to encoder: Encoder) throws {
        try user.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(favorite, forKey: .favorite)
        try c.encodeIfPresent(since, forKey: .since)
    }
}

/// A request to be contacts, waiting for an answer.
public struct FriendRequest: Codable, Sendable, Equatable, Identifiable {
    public var user: User
    public var requestedAt: Date?

    public var id: String { user.id }

    enum CodingKeys: String, CodingKey { case requestedAt }

    public init(user: User, requestedAt: Date? = nil) {
        self.user = user
        self.requestedAt = requestedAt
    }

    public init(from decoder: Decoder) throws {
        user = try User(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestedAt = c.optional(.requestedAt)
    }

    public func encode(to encoder: Encoder) throws {
        try user.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(requestedAt, forKey: .requestedAt)
    }
}

public struct Contacts: Codable, Sendable, Equatable {
    public var friends: [Friend]
    public var incoming: [FriendRequest]
    public var outgoing: [FriendRequest]

    public init(friends: [Friend] = [], incoming: [FriendRequest] = [], outgoing: [FriendRequest] = []) {
        self.friends = friends
        self.incoming = incoming
        self.outgoing = outgoing
    }
}

public struct BlockedUser: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var username: String
    public var displayName: String
    public var avatarId: String?
    public var blockedAt: Date?

    enum CodingKeys: String, CodingKey { case id, username, displayName, avatarId, blockedAt }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id).lowercased()
        username = c.value(.username, or: "")
        displayName = c.value(.displayName, or: username)
        avatarId = c.optional(.avatarId)
        blockedAt = c.optional(.blockedAt)
    }
}

public struct Member: Codable, Sendable, Equatable, Identifiable {
    public var user: User
    /// "owner" or "member"
    public var role: String
    public var lastReadAt: Date?
    public var lastDeliveredAt: Date?

    public var id: String { user.id }
    public var isOwner: Bool { role == "owner" }

    enum CodingKeys: String, CodingKey { case role, lastReadAt, lastDeliveredAt }

    public init(user: User, role: String = "member", lastReadAt: Date? = nil, lastDeliveredAt: Date? = nil) {
        self.user = user
        self.role = role
        self.lastReadAt = lastReadAt
        self.lastDeliveredAt = lastDeliveredAt
    }

    public init(from decoder: Decoder) throws {
        user = try User(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = c.value(.role, or: "member")
        lastReadAt = c.optional(.lastReadAt)
        lastDeliveredAt = c.optional(.lastDeliveredAt)
    }

    public func encode(to encoder: Encoder) throws {
        try user.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(role, forKey: .role)
        try c.encodeIfPresent(lastReadAt, forKey: .lastReadAt)
        try c.encodeIfPresent(lastDeliveredAt, forKey: .lastDeliveredAt)
    }
}

/// A reaction as the server keeps it: who, and a sealed emoji.
public struct SealedReaction: Codable, Sendable, Equatable {
    public var userId: String
    public var ciphertext: String
    public var epoch: Int
    public var createdAt: Date?

    enum CodingKeys: String, CodingKey { case userId, ciphertext, epoch, createdAt }

    public init(userId: String, ciphertext: String, epoch: Int = 0, createdAt: Date? = nil) {
        self.userId = userId.lowercased()
        self.ciphertext = ciphertext
        self.epoch = epoch
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userId = try c.decode(String.self, forKey: .userId).lowercased()
        ciphertext = c.value(.ciphertext, or: "")
        epoch = c.value(.epoch, or: 0)
        createdAt = c.optional(.createdAt)
    }
}

/// The new text of a message of a 1 to 1 chat, sealed by its author like a message of its own.
/// Only the phones keep it, next to the message it changes.
public struct SealedEdit: Codable, Sendable, Equatable {
    /// The edit's own client id: part of what its seal is bound to.
    public var clientId: String
    public var ciphertext: String
    public var keyVersions: [Int]
    public var at: Date

    public init(clientId: String, ciphertext: String, keyVersions: [Int], at: Date) {
        self.clientId = clientId.lowercased()
        self.ciphertext = ciphertext
        self.keyVersions = keyVersions
        self.at = at
    }
}

/// A message as it travels and as the phone keeps it: sealed. `Messenger` turns it into a `ChatMessage`.
/// The server stores the ones of a group; the ones of a 1 to 1 chat only wait there to be delivered.
public struct SealedMessage: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var seq: Int
    public var conversationId: String
    public var senderId: String?
    public var clientId: String?
    /// Nil once unsent or expired.
    public var ciphertext: String?
    /// Which group key sealed it. 0 in a 1 to 1 chat.
    public var epoch: Int
    /// In a 1 to 1 chat: the key version of the sender and of the other person when it was sealed.
    public var keyVersions: [Int]
    public var mediaIds: [String]
    /// Disappears for everyone once the other person has seen it.
    public var ephemeral: Bool
    public var expiredAt: Date?
    public var unsentAt: Date?
    public var createdAt: Date
    public var reactions: [SealedReaction]
    /// The last edit, in a 1 to 1 chat. The server never sends it inside a message: the phone adds it.
    public var edit: SealedEdit?

    enum CodingKeys: String, CodingKey {
        case id, seq, conversationId, senderId, clientId, ciphertext, epoch, keyVersions, mediaIds, ephemeral, expiredAt, unsentAt, createdAt, reactions, edit
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id).lowercased()
        seq = c.value(.seq, or: 0)
        conversationId = try c.decode(String.self, forKey: .conversationId).lowercased()
        senderId = (c.optional(.senderId) as String?)?.lowercased()
        clientId = (c.optional(.clientId) as String?)?.lowercased()
        ciphertext = c.optional(.ciphertext)
        epoch = c.value(.epoch, or: 0)
        keyVersions = c.value(.keyVersions, or: [])
        mediaIds = c.value(.mediaIds, or: [])
        ephemeral = c.value(.ephemeral, or: false)
        expiredAt = c.optional(.expiredAt)
        unsentAt = c.optional(.unsentAt)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        reactions = c.value(.reactions, or: [])
        edit = c.optional(.edit)
    }

    /// Deleted for everyone or already seen: only the mark is left.
    public var isGone: Bool { unsentAt != nil || expiredAt != nil }
}

/// Something waiting for this device in its queue on the server: a message of a 1 to 1 chat, or
/// what was done to one. Once the device has it on disk it says so and the server forgets it.
public struct QueueItem: Decodable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable { case message, edit, delete, reaction, hide, clear, expire }

    public var id: String
    /// Nil when this version of the app does not know the kind.
    public var kind: Kind?
    public var conversationId: String
    public var messageId: String?
    public var senderId: String
    public var at: Date
    public var message: SealedMessage?
    public var clientId: String?
    public var ciphertext: String?
    public var keyVersions: [Int]

    enum CodingKeys: String, CodingKey { case id, kind, conversationId, messageId, senderId, at, message, clientId, ciphertext, keyVersions }

    public init(id: String, kind: Kind, conversationId: String, messageId: String? = nil, senderId: String, at: Date, message: SealedMessage? = nil, clientId: String? = nil, ciphertext: String? = nil, keyVersions: [Int] = []) {
        self.id = id.lowercased()
        self.kind = kind
        self.conversationId = conversationId.lowercased()
        self.messageId = messageId?.lowercased()
        self.senderId = senderId.lowercased()
        self.at = at
        self.message = message
        self.clientId = clientId?.lowercased()
        self.ciphertext = ciphertext
        self.keyVersions = keyVersions
    }

    /// Never fails once there is an id: an item this app cannot read still has to be confirmed,
    /// or it would stand in the way of the rest of the queue.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id).lowercased()
        kind = (c.optional(.kind) as String?).flatMap(Kind.init(rawValue:))
        conversationId = ((c.optional(.conversationId) as String?) ?? "").lowercased()
        messageId = (c.optional(.messageId) as String?)?.lowercased()
        senderId = ((c.optional(.senderId) as String?) ?? "").lowercased()
        at = c.optional(.at) ?? Date()
        message = try? c.decodeIfPresent(SealedMessage.self, forKey: .message)
        clientId = (c.optional(.clientId) as String?)?.lowercased()
        ciphertext = c.optional(.ciphertext)
        keyVersions = c.value(.keyVersions, or: [])
    }
}

public struct Conversation: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable { case direct, group }

    public var id: String
    public var kind: Kind
    public var title: String?
    public var avatarEmoji: String?
    public var createdBy: String?
    /// The number of the group key in use. Goes up with every change of members.
    public var epoch: Int
    /// Somebody left: the next member who writes makes a new key first.
    public var needsRotation: Bool
    public var createdAt: Date?
    public var lastMessageAt: Date?
    public var mutedUntil: Date?
    public var archived: Bool
    /// False in a 1 to 1 chat with somebody who is no longer a contact, or blocked.
    public var canSend: Bool
    public var members: [Member]
    public var unread: Int
    public var lastMessage: SealedMessage?

    enum CodingKeys: String, CodingKey {
        case id, kind, title, avatarEmoji, createdBy, epoch, needsRotation, createdAt, lastMessageAt, mutedUntil, archived, canSend, members, unread, lastMessage
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id).lowercased()
        kind = c.value(.kind, or: .direct)
        title = c.optional(.title)
        avatarEmoji = c.optional(.avatarEmoji)
        createdBy = (c.optional(.createdBy) as String?)?.lowercased()
        epoch = c.value(.epoch, or: 0)
        needsRotation = c.value(.needsRotation, or: false)
        createdAt = c.optional(.createdAt)
        lastMessageAt = c.optional(.lastMessageAt)
        mutedUntil = c.optional(.mutedUntil)
        archived = c.value(.archived, or: false)
        canSend = c.value(.canSend, or: true)
        members = c.value(.members, or: [])
        unread = c.value(.unread, or: 0)
        lastMessage = c.optional(.lastMessage)
    }

    public var isGroup: Bool { kind == .group }

    public func isMuted(now: Date = Date()) -> Bool {
        guard let mutedUntil else { return false }
        return mutedUntil > now
    }

    public func member(_ userId: String) -> Member? {
        members.first { $0.id == userId }
    }

    /// In a 1 to 1 chat, the other person.
    public func peer(of myId: String) -> Member? {
        guard kind == .direct else { return nil }
        return members.first { $0.id != myId }
    }

    public func name(for myId: String) -> String {
        if kind == .group { return title ?? "Grupo" }
        return peer(of: myId)?.user.name ?? "Cuenta eliminada"
    }

    /// When the list sorts by: the last message, or when it was made.
    public var sortDate: Date { lastMessageAt ?? createdAt ?? .distantPast }
}

public struct GroupKeyEntry: Codable, Sendable, Equatable {
    public var epoch: Int
    /// Who made that key and sealed this copy. Nil once that person deleted the account.
    public var wrappedBy: String?
    /// The public key it was sealed with, as the server noted it then.
    public var wrapperKey: String?
    public var wrappedKey: String
}

public struct WrappedKey: Codable, Sendable, Equatable {
    public var userId: String
    public var wrappedKey: String

    public init(userId: String, wrappedKey: String) {
        self.userId = userId
        self.wrappedKey = wrappedKey
    }
}

public struct Presence: Codable, Sendable, Equatable {
    public var online: Bool
    public var lastSeenAt: Date?

    public init(online: Bool = false, lastSeenAt: Date? = nil) {
        self.online = online
        self.lastSeenAt = lastSeenAt
    }
}

public struct ServerConfig: Codable, Sendable, Equatable {
    public var minAge: Int
    public var contactEmail: String?
    public var googleClientIds: [String]
    /// The domain passkeys belong to. Nil when the server has none set up.
    public var passkeyDomain: String?
    public var maxBlobBytes: Int
    public var maxAvatarBytes: Int
}

public struct IceServer: Codable, Sendable, Equatable {
    public var urls: [String]
    public var username: String?
    public var credential: String?

    enum CodingKeys: String, CodingKey { case urls, username, credential }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let many = try? c.decode([String].self, forKey: .urls) {
            urls = many
        } else {
            urls = [try c.decode(String.self, forKey: .urls)]
        }
        username = c.optional(.username)
        credential = c.optional(.credential)
    }
}

public enum ReportReason: String, Codable, Sendable, CaseIterable, Identifiable {
    case spam, harassment, sexual, minor, violence, other

    public var id: String { rawValue }

    /// A photo that may show a minor is never copied to the server, which refuses it too.
    public var allowsFiles: Bool { self != .minor }

    public var label: String {
        switch self {
        case .spam: "Spam o estafa"
        case .harassment: "Acoso o amenazas"
        case .sexual: "Contenido sexual no deseado"
        case .minor: "Pone en riesgo a un menor"
        case .violence: "Violencia u odio"
        case .other: "Otro motivo"
        }
    }
}

public enum ReportTarget: Sendable, Equatable {
    case user(id: String)
    case message(id: String, conversationId: String, text: String?)
    case group(conversationId: String)
}

// MARK: Live events

/// What the server pushes over the open connection.
public enum LiveEvent: Sendable, Equatable {
    /// A contact changed their profile or their key.
    case user(User)
    case userGone(userId: String)
    case friendRequest(User)
    case friendAccepted(User)
    case friendRemoved(userId: String)
    /// A chat is new or changed (members, name, key).
    case conversation(Conversation)
    case conversationGone(conversationId: String)
    /// A message of a group is new or changed (unsent, reaction, expired).
    case message(SealedMessage)
    /// Something new in this device's queue: a message of a 1 to 1 chat or what was done to one.
    case item(QueueItem)
    case receipt(conversationId: String, userId: String, lastDeliveredAt: Date?, lastReadAt: Date?)
    case typing(conversationId: String, userId: String)
    case presence(userId: String, online: Bool, lastSeenAt: Date?)
    case unknown(String)
}

public enum LiveFrame: Sendable, Equatable, Decodable {
    case ready(seq: Int?)
    case pong
    case event(LiveEvent, seq: Int?)

    enum CodingKeys: String, CodingKey {
        case type, seq, user, userId, conversation, conversationId, message, item, lastDeliveredAt, lastReadAt, online, lastSeenAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        let seq: Int? = c.optional(.seq)
        func id(_ key: CodingKeys) throws -> String { try c.decode(String.self, forKey: key).lowercased() }
        switch type {
        case "ready": self = .ready(seq: seq)
        case "ping", "pong": self = .pong
        case "user": self = .event(.user(try c.decode(User.self, forKey: .user)), seq: seq)
        case "user_gone": self = .event(.userGone(userId: try id(.userId)), seq: seq)
        case "friend_request": self = .event(.friendRequest(try c.decode(User.self, forKey: .user)), seq: seq)
        case "friend_accepted": self = .event(.friendAccepted(try c.decode(User.self, forKey: .user)), seq: seq)
        case "friend_removed": self = .event(.friendRemoved(userId: try id(.userId)), seq: seq)
        case "conversation": self = .event(.conversation(try c.decode(Conversation.self, forKey: .conversation)), seq: seq)
        case "conversation_gone": self = .event(.conversationGone(conversationId: try id(.conversationId)), seq: seq)
        case "message": self = .event(.message(try c.decode(SealedMessage.self, forKey: .message)), seq: seq)
        case "item": self = .event(.item(try c.decode(QueueItem.self, forKey: .item)), seq: seq)
        case "receipt":
            self = .event(.receipt(conversationId: try id(.conversationId), userId: try id(.userId), lastDeliveredAt: c.optional(.lastDeliveredAt), lastReadAt: c.optional(.lastReadAt)), seq: seq)
        case "typing": self = .event(.typing(conversationId: try id(.conversationId), userId: try id(.userId)), seq: seq)
        case "presence": self = .event(.presence(userId: try id(.userId), online: c.value(.online, or: false), lastSeenAt: c.optional(.lastSeenAt)), seq: seq)
        default: self = .event(.unknown(type), seq: seq)
        }
    }
}
