import Foundation

/// A message as the chat shows it: open.
public struct ChatMessage: Sendable, Equatable, Identifiable {
    public enum Body: Sendable, Equatable {
        case text(String)
        case photos([Payload.Media], caption: String?)
        case voice(Payload.Media)
        /// Deleted for everyone by whoever sent it.
        case unsent
        /// A disappearing message that was already seen.
        case expired
        /// It cannot be opened on this phone: sealed with a key this phone does not have.
        case locked
    }

    public enum Delivery: Sendable, Equatable {
        case sending
        case failed(String)
        case sent
    }

    public struct Reaction: Sendable, Equatable {
        public var userId: String
        public var emoji: String

        public init(userId: String, emoji: String) {
            self.userId = userId
            self.emoji = emoji
        }
    }

    /// The server's id. While it is on its way out, the client id.
    public var id: String
    public var seq: Int
    public var conversationId: String
    public var senderId: String
    public var clientId: String
    public var createdAt: Date
    public var body: Body
    public var replyTo: String?
    public var reactions: [Reaction]
    public var ephemeral: Bool
    public var delivery: Delivery
    /// When its author last changed the text. Nil if never.
    public var editedAt: Date?

    public init(
        id: String, seq: Int = 0, conversationId: String, senderId: String, clientId: String, createdAt: Date, body: Body,
        replyTo: String? = nil, reactions: [Reaction] = [], ephemeral: Bool = false, delivery: Delivery = .sent
    ) {
        self.id = id
        self.seq = seq
        self.conversationId = conversationId
        self.senderId = senderId
        self.clientId = clientId
        self.createdAt = createdAt
        self.body = body
        self.replyTo = replyTo
        self.reactions = reactions
        self.ephemeral = ephemeral
        self.delivery = delivery
    }

    public var text: String? {
        switch body {
        case .text(let text): text
        case .photos(_, let caption): caption
        default: nil
        }
    }

    /// Its photos or its voice note.
    public var files: [Payload.Media] {
        switch body {
        case .photos(let items, _): items
        case .voice(let item): [item]
        default: []
        }
    }

    public var isGone: Bool {
        switch body {
        case .unsent, .expired: true
        default: false
        }
    }

    /// One line for the list of chats and for notices.
    public var preview: String {
        switch body {
        case .text(let text): text
        case .photos(let items, let caption):
            if let caption, !caption.isEmpty { "📷 \(caption)" } else { items.count > 1 ? "📷 \(items.count) fotos" : "📷 Foto" }
        case .voice: "🎤 Nota de voz"
        case .unsent: "Mensaje eliminado"
        case .expired: "Mensaje visto"
        case .locked: "Mensaje cifrado"
        }
    }

    public init(payload: Payload, sealed: SealedMessage, senderId: String, reactions: [Reaction]) {
        let body: Body
        let media = payload.media ?? []
        switch payload.kind {
        case .text: body = .text(payload.text ?? "")
        case .photo: body = media.isEmpty ? .locked : .photos(media, caption: payload.text)
        case .voice: body = media.first.map(Body.voice) ?? .locked
        // An action that came where a message goes is not a message.
        case .edit, .delete, .hide, .clear: body = .locked
        }
        self.init(
            id: sealed.id, seq: sealed.seq, conversationId: sealed.conversationId, senderId: senderId, clientId: sealed.clientId ?? sealed.id,
            createdAt: sealed.createdAt, body: body, replyTo: payload.replyTo?.lowercased(), reactions: reactions, ephemeral: sealed.ephemeral
        )
    }
}

/// A message that has not reached the server yet. It keeps the client id it was born with: the
/// server drops a second send with the same one, so trying again never duplicates anything.
public struct PendingMessage: Codable, Sendable, Equatable, Identifiable {
    /// A file still to be sealed and uploaded. Its bytes wait in the sealed disk under `name`.
    public struct File: Codable, Sendable, Equatable {
        public var name: String
        public var mime: String
        public var width: Int?
        public var height: Int?
        public var durationMs: Int?
        public var waveform: [Int]?
        /// Set once uploaded, so that a retry does not upload it twice.
        public var uploaded: Payload.Media?

        public init(name: String, mime: String, width: Int? = nil, height: Int? = nil, durationMs: Int? = nil, waveform: [Int]? = nil) {
            self.name = name
            self.mime = mime
            self.width = width
            self.height = height
            self.durationMs = durationMs
            self.waveform = waveform
        }
    }

    public var clientId: String
    public var conversationId: String
    public var kind: Payload.Kind
    public var text: String?
    public var replyTo: String?
    public var files: [File]
    public var ephemeral: Bool
    public var createdAt: Date
    public var error: String?

    public var id: String { clientId }

    public init(conversationId: String, kind: Payload.Kind, text: String? = nil, replyTo: String? = nil, files: [File] = [], ephemeral: Bool = false, createdAt: Date = Date()) {
        clientId = UUID().uuidString.lowercased()
        self.conversationId = conversationId
        self.kind = kind
        self.text = text
        self.replyTo = replyTo
        self.files = files
        self.ephemeral = ephemeral
        self.createdAt = createdAt
    }

    /// The bubble shown meanwhile. Files show from the phone's own copy, by their pending name.
    public func message(senderId: String) -> ChatMessage {
        let media = files.map { Payload.Media(id: $0.name, key: "", mime: $0.mime, width: $0.width, height: $0.height, durationMs: $0.durationMs, waveform: $0.waveform) }
        let body: ChatMessage.Body
        switch kind {
        case .text: body = .text(text ?? "")
        case .photo: body = .photos(media, caption: text)
        case .voice: body = media.first.map(ChatMessage.Body.voice) ?? .text("")
        case .edit, .delete, .hide, .clear: body = .text("")
        }
        return ChatMessage(
            id: clientId, seq: Int.max, conversationId: conversationId, senderId: senderId, clientId: clientId, createdAt: createdAt,
            body: body, replyTo: replyTo, ephemeral: ephemeral, delivery: error.map(ChatMessage.Delivery.failed) ?? .sending
        )
    }
}
