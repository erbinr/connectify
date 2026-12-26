import Foundation

/// The 1 to 1 chats of this device. Their messages exist only on the devices: the server holds
/// each one, and each thing done to one, just until every device has confirmed it.
///
/// What arrives is applied here and nowhere else, and only after checking who it comes from:
/// - a message, an edit and a "delete for both" are sealed by their author for this chat;
/// - an edit or a delete only touches a message of the same author;
/// - "delete for me" and "empty the chat" open only with the account's own key;
/// - a reaction is sealed under the name of whoever reacts.
/// The server's word alone never changes or removes a message.
public actor DeviceQueue {
    /// The chat as the app knows it now. Nil if it does not.
    public typealias Lookup = @Sendable (String) async -> Conversation?
    /// Saves the files of a message on the phone. True once they are all there, or never will be.
    public typealias Keeper = @Sendable (ChatMessage) async -> Bool

    /// Something this device did and the server has to pass on. It is kept until the server has it,
    /// with what is needed to take it back if the person undoes it or the server refuses.
    public struct Action: Codable, Sendable, Equatable, Identifiable {
        public var kind: QueueItem.Kind
        public var conversationId: String
        public var clientId: String
        public var messageId: String?
        public var ciphertext: String?
        public var keyVersions: [Int]
        public var at: Date
        /// The messages as they were before.
        public var before: [SealedMessage]
        /// Files to delete from the phone once the server has taken the action.
        public var files: [String]
        /// False while it is only on screen: "empty the chat" touches the disk when its five seconds pass.
        public var applied: Bool

        public var id: String { clientId }

        var item: QueueItem {
            QueueItem(id: clientId, kind: kind, conversationId: conversationId, messageId: messageId, senderId: "", at: at, clientId: clientId, ciphertext: ciphertext, keyVersions: keyVersions)
        }
    }

    /// How long after sending a message its text can still be changed.
    public static let editWindow: TimeInterval = 15 * 60

    private let api: APIClient
    private let store: MessageStore
    private let messenger: Messenger
    private let myId: String
    private var draining: Task<ChatSync.Changes, Error>?
    private var again = false
    /// Ids of what this device itself sent or did: hearing of them again needs no trip to the server.
    private var mine: Set<String> = []

    public init(api: APIClient, store: MessageStore, messenger: Messenger, myId: String) {
        self.api = api
        self.store = store
        self.messenger = messenger
        self.myId = myId
    }

    // MARK: Receiving

    /// Brings everything waiting for this device, in order, saves it and confirms it. A message
    /// whose files could not be saved yet stays in the queue and comes again next time.
    public func drain(lookup: @escaping Lookup, keep: @escaping Keeper) async throws -> ChatSync.Changes {
        if let draining {
            again = true
            return try await draining.value
        }
        let task = Task { () throws -> ChatSync.Changes in
            var all = ChatSync.Changes()
            repeat {
                self.again = false
                all.add(try await self.drainOnce(lookup: lookup, keep: keep))
            } while self.again
            return all
        }
        draining = task
        defer { draining = nil }
        return try await task.value
    }

    private func drainOnce(lookup: Lookup, keep: Keeper) async throws -> ChatSync.Changes {
        var all = ChatSync.Changes()
        var after = 0
        for _ in 0..<500 {
            let page = try await api.queue(after: after)
            var confirmed: [String] = []
            for item in page.items {
                let result = try await receive(item, lookup: lookup, keep: keep)
                all.add(result.changes)
                if result.confirmed { confirmed.append(item.id) }
            }
            try await api.acknowledge(confirmed)
            after = page.after
            if !page.more { break }
        }
        return all
    }

    /// Whether a live notice is about something this device does not have yet. If so, `drain`:
    /// the queue is the only place that gives things in order.
    public func isNews(_ item: QueueItem) -> Bool {
        !mine.contains(item.id)
    }

    private func receive(_ item: QueueItem, lookup: Lookup, keep: Keeper) async throws -> (changes: ChatSync.Changes, confirmed: Bool) {
        guard item.kind != nil, !item.conversationId.isEmpty else { return (.init(), true) }
        var conversation = await lookup(item.conversationId)
        if conversation == nil {
            do {
                conversation = try await api.conversation(item.conversationId)
            } catch let error as APIError where error.status == 403 || error.status == 404 {
                // No longer a chat of this account: nothing to do with it.
                return (.init(), true)
            }
        }
        guard let conversation else { return (.init(), true) }
        let applied = await apply(item, in: conversation, now: nil)
        if applied.failed { return (.init(), false) }
        // The server deletes the files once every device confirms: they have to be on the phone first.
        if item.kind == .message, let id = item.message?.id, let saved = await store.message(id), !saved.isGone, !saved.mediaIds.isEmpty {
            let open = await messenger.open(saved, in: conversation)
            if !open.files.isEmpty, !(await keep(open)) { return (applied.changes, false) }
        }
        return (applied.changes, true)
    }

    // MARK: Applying

    struct Applied: Sendable {
        var changes = ChatSync.Changes()
        var before: [SealedMessage] = []
        /// False when the item was not acted on: not valid, or about nothing this phone has.
        var took = false
        /// The disk did not take it. The item stays in the queue and comes again.
        var failed = false
    }

    private func isRead(_ message: SealedMessage, in conversation: Conversation) -> Bool {
        // My message: has the other person read it. Theirs: have I.
        let reader = message.senderId == myId ? conversation.peer(of: myId) : conversation.member(myId)
        guard let read = reader?.lastReadAt else { return false }
        return read.timeIntervalSince1970 + MessageStore.slack >= message.createdAt.timeIntervalSince1970
    }

    /// `now` is set when this device itself is doing it; otherwise the item came from the server
    /// and says who sent it.
    func apply(_ given: QueueItem, in conversation: Conversation, now: Date?) async -> Applied {
        var item = given
        if now != nil { item.senderId = myId }
        var result = Applied()
        guard let kind = item.kind, !conversation.isGroup, conversation.id == item.conversationId, conversation.member(myId) != nil,
              conversation.member(item.senderId) != nil else { return result }
        await store.keepOnDevices(conversation.id)

        /// Nothing changed and nothing may be confirmed.
        func failure() -> Applied {
            var failed = Applied()
            failed.failed = true
            return failed
        }

        func target() async -> SealedMessage? {
            guard let id = item.messageId, let message = await store.message(id), message.conversationId == conversation.id else { return nil }
            return message
        }

        switch kind {
        case .message:
            guard var message = item.message, message.id == (item.messageId ?? item.id), message.conversationId == conversation.id,
                  message.senderId == item.senderId, message.clientId != nil, message.ciphertext != nil else { return result }
            // Only the phones add these.
            message.edit = nil
            message.reactions = []
            message.unsentAt = nil
            message.expiredAt = nil
            switch await store.add(message) {
            case .saved:
                result.changes.messages = [message]
                result.took = true
            case .skipped: break
            case .failed: result.failed = true
            }

        case .edit:
            guard var message = await target(), message.senderId == item.senderId, !message.isGone,
                  let ciphertext = item.ciphertext, let clientId = item.clientId else { return result }
            let elapsed = (now ?? item.at).timeIntervalSince(message.createdAt)
            // The server allows a minute more: what the app holds so that it can be undone, and the trip.
            guard elapsed <= Self.editWindow + (now == nil ? 60 : 0) else { return result }
            if let last = message.edit, last.at >= item.at { return result }
            guard let payload = await messenger.openAction(ciphertext: ciphertext, clientId: clientId, senderId: item.senderId, keyVersions: item.keyVersions, in: conversation),
                  payload.kind == .edit, payload.target == message.id, let text = payload.text, !text.isEmpty else { return result }
            var plain = message
            plain.edit = nil
            guard case .text = await messenger.open(plain, in: conversation).body else { return result }
            result.before = [message]
            message.edit = SealedEdit(clientId: clientId, ciphertext: ciphertext, keyVersions: item.keyVersions, at: item.at)
            guard await store.put([message]) else { return failure() }
            result.changes.messages = [message]
            result.took = true

        case .delete:
            guard let id = item.messageId, let ciphertext = item.ciphertext, let clientId = item.clientId,
                  let payload = await messenger.openAction(ciphertext: ciphertext, clientId: clientId, senderId: item.senderId, keyVersions: item.keyVersions, in: conversation),
                  payload.kind == .delete, payload.target == id else { return result }
            guard var message = await store.message(id) else {
                // Not here yet, or never was. If it is on its way from the same person, it stays away.
                guard await store.bury(ids: [id], by: item.senderId, at: item.at) else { return failure() }
                return result
            }
            guard message.conversationId == conversation.id, message.senderId == item.senderId, message.unsentAt == nil else { return result }
            result.before = [message]
            result.changes.files = message.mediaIds
            if isRead(message, in: conversation) {
                // Already read: its place stays, saying it was deleted.
                message.unsentAt = item.at
                message.ciphertext = nil
                message.edit = nil
                message.reactions = []
                message.mediaIds = []
                guard await store.put([message]) else { return failure() }
                result.changes.messages = [message]
            } else {
                guard await store.bury(ids: [id], by: item.senderId, at: item.at) else { return failure() }
                result.changes.removed = [id]
            }
            result.took = true

        case .reaction:
            guard var message = await target(), !message.isGone else { return result }
            if message.reactions.contains(where: { $0.userId == item.senderId && ($0.createdAt ?? .distantPast) > item.at }) { return result }
            result.before = [message]
            message.reactions.removeAll { $0.userId == item.senderId }
            if let ciphertext = item.ciphertext {
                message.reactions.append(SealedReaction(userId: item.senderId, ciphertext: ciphertext, createdAt: item.at))
            }
            guard await store.put([message]) else { return failure() }
            result.changes.messages = [message]
            result.took = true

        case .hide:
            guard item.senderId == myId, let ciphertext = item.ciphertext, let clientId = item.clientId,
                  let payload = await messenger.openOwn(ciphertext: ciphertext, clientId: clientId, conversationId: conversation.id),
                  payload.kind == .hide, let ids = payload.targets, !ids.isEmpty, ids.count <= 200 else { return result }
            var gone: [String] = []
            for id in ids.map({ $0.lowercased() }) {
                if let message = await store.message(id) {
                    guard message.conversationId == conversation.id else { continue }
                    result.before.append(message)
                    result.changes.files += message.mediaIds
                    result.changes.removed.append(id)
                }
                gone.append(id)
            }
            guard await store.bury(ids: gone, by: "", at: item.at) else { return failure() }
            result.took = true

        case .clear:
            guard item.senderId == myId, let ciphertext = item.ciphertext, let clientId = item.clientId,
                  let payload = await messenger.openOwn(ciphertext: ciphertext, clientId: clientId, conversationId: conversation.id),
                  payload.kind == .clear, let through = payload.through, through.isFinite, through > 0 else { return result }
            let date = Date(timeIntervalSince1970: through)
            result.changes.files = await store.clear(conversation.id, through: date)
            result.changes.cleared[conversation.id] = date
            result.took = true

        case .expire:
            // Only whoever received a photo that goes away opens it, and that is what makes it go.
            guard var message = await target(), message.ephemeral, !message.isGone, message.senderId != item.senderId else { return result }
            result.before = [message]
            result.changes.files = message.mediaIds
            message.expiredAt = item.at
            message.ciphertext = nil
            message.edit = nil
            message.reactions = []
            message.mediaIds = []
            guard await store.put([message]) else { return failure() }
            result.changes.messages = [message]
            result.took = true
        }
        return result
    }

    // MARK: Doing

    /// A message this device just sent: the server's answer is its copy for good.
    @discardableResult
    public func sent(_ sealed: SealedMessage, in conversation: Conversation) async -> Bool {
        mine.insert(sealed.id)
        let item = QueueItem(id: sealed.id, kind: .message, conversationId: sealed.conversationId, messageId: sealed.id, senderId: myId, at: sealed.createdAt, message: sealed)
        return await apply(item, in: conversation, now: Date()).took
    }

    private func refused(_ message: String) -> APIError { APIError(status: 0, message: message, code: "not_possible") }

    private func act(_ kind: QueueItem.Kind, in conversation: Conversation, messageId: String? = nil, sealed: Messenger.SealedAction? = nil, clientId: String, apply now: Bool = true) async throws -> (action: Action, changes: ChatSync.Changes) {
        var action = Action(
            kind: kind, conversationId: conversation.id, clientId: clientId, messageId: messageId, ciphertext: sealed?.ciphertext,
            keyVersions: sealed?.keyVersions ?? [], at: Date(), before: [], files: [], applied: false
        )
        guard now else { return (action, .init()) }
        let applied = await apply(action.item, in: conversation, now: action.at)
        if applied.failed { throw refused("No se pudo guardar en este teléfono. Revisa el espacio libre.") }
        guard applied.took else { throw refused("Ya no se puede hacer eso con este mensaje.") }
        mine.insert(clientId)
        action.before = applied.before
        action.files = applied.changes.files
        action.applied = true
        var changes = applied.changes
        // The files wait until the server has taken it: undone or refused, the message comes back whole.
        changes.files = []
        return (action, changes)
    }

    /// Changes the text of a message of mine, on this phone at once. `send` passes it on.
    public func edit(_ messageId: String, text: String, in conversation: Conversation) async throws -> (action: Action, changes: ChatSync.Changes) {
        let clientId = UUID().uuidString.lowercased()
        let sealed = try await messenger.sealAction(.edit(messageId, text: text), in: conversation, clientId: clientId)
        return try await act(.edit, in: conversation, messageId: messageId, sealed: sealed, clientId: clientId)
    }

    /// Deletes a message of mine for both. If the other person had read it, its mark stays.
    public func deleteForBoth(_ messageId: String, in conversation: Conversation) async throws -> (action: Action, changes: ChatSync.Changes) {
        let clientId = UUID().uuidString.lowercased()
        let sealed = try await messenger.sealAction(.delete(messageId), in: conversation, clientId: clientId)
        return try await act(.delete, in: conversation, messageId: messageId, sealed: sealed, clientId: clientId)
    }

    /// Takes messages out of this account's view, on all its devices.
    public func deleteForMe(_ messageIds: [String], in conversation: Conversation) async throws -> (action: Action, changes: ChatSync.Changes) {
        let clientId = UUID().uuidString.lowercased()
        let sealed = try await messenger.sealOwn(.hide(messageIds), conversationId: conversation.id, clientId: clientId)
        return try await act(.hide, in: conversation, sealed: sealed, clientId: clientId)
    }

    /// Empties the chat for this account up to the newest message this phone has. Nothing is
    /// touched yet: `settle` does it, once the time to undo has passed. Nil when there is nothing to empty.
    public func emptying(_ conversation: Conversation) async throws -> Action? {
        guard let newest = await store.last(in: conversation.id) else { return nil }
        let clientId = UUID().uuidString.lowercased()
        let sealed = try await messenger.sealOwn(.clear(through: newest.createdAt), conversationId: conversation.id, clientId: clientId)
        return try await act(.clear, in: conversation, sealed: sealed, clientId: clientId, apply: false).action
    }

    /// Nil emoji takes my reaction away.
    public func react(_ emoji: String?, to messageId: String, in conversation: Conversation) async throws -> (action: Action, changes: ChatSync.Changes) {
        let clientId = UUID().uuidString.lowercased()
        var sealed: Messenger.SealedAction?
        if let emoji {
            sealed = .init(ciphertext: try await messenger.sealReaction(emoji, to: messageId, in: conversation), keyVersions: [])
        }
        return try await act(.reaction, in: conversation, messageId: messageId, sealed: sealed, clientId: clientId)
    }

    /// A photo that goes away was opened here.
    public func expire(_ messageId: String, in conversation: Conversation) async throws -> (action: Action, changes: ChatSync.Changes) {
        try await act(.expire, in: conversation, messageId: messageId, clientId: UUID().uuidString.lowercased())
    }

    /// Does on this phone what an action left for later (emptying the chat). Safe to repeat.
    public func settle(_ action: Action, in conversation: Conversation) async -> (action: Action, changes: ChatSync.Changes) {
        guard !action.applied else { return (action, .init()) }
        var done = action
        let applied = await apply(action.item, in: conversation, now: action.at)
        mine.insert(action.clientId)
        done.applied = true
        return (done, applied.changes)
    }

    /// Passes an action on to the server. Sending it twice changes nothing.
    /// Once it returns, the files in `action.files` can be deleted from the phone.
    public func send(_ action: Action) async throws {
        mine.insert(action.clientId)
        try await api.act(action.kind, in: action.conversationId, clientId: action.clientId, messageId: action.messageId, ciphertext: action.ciphertext, keyVersions: action.keyVersions)
    }

    /// Takes back what an action did on this phone: the person undid it, or the server said no.
    public func undo(_ action: Action) async -> ChatSync.Changes {
        guard action.applied else { return .init() }
        await store.restore(action.before)
        var changes = ChatSync.Changes()
        changes.messages = action.before
        return changes
    }

    // MARK: The list of chats

    /// The line under the name of a 1 to 1 chat and its count of unread: only this phone knows them.
    public func summary(of conversation: Conversation) async -> (last: SealedMessage?, unread: Int) {
        let read = conversation.member(myId)?.lastReadAt
        return (await store.last(in: conversation.id), await store.unread(in: conversation.id, after: read, mine: myId))
    }
}
