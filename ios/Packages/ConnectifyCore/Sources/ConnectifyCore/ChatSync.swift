import Foundation

/// Keeps the copy of the group chats on this phone equal to what the server has. The messages of
/// a 1 to 1 chat are not its business: they come through `DeviceQueue` and exist only on the
/// devices, so nothing here adds, changes or removes one.
///
/// Three moves, each safe to repeat:
/// - `pull` asks for what changed since the last time (new messages, unsent ones, reactions,
///   what was deleted or emptied on another device) and applies it.
/// - `backfill` brings the older history of one chat, a page at a time, until it is whole.
/// - `validate` asks which messages of one chat still exist and drops the rest.
public actor ChatSync {
    public struct Changes: Sendable {
        /// New or changed, oldest change first.
        public var messages: [SealedMessage] = []
        /// Ids that no longer exist for this account.
        public var removed: [String] = []
        /// Chats emptied, with the moment up to which.
        public var cleared: [String: Date] = [:]
        /// Ids of files whose messages are gone: the phone's copies have to go too.
        public var files: [String] = []

        public var isEmpty: Bool { messages.isEmpty && removed.isEmpty && cleared.isEmpty && files.isEmpty }

        mutating func add(_ other: Changes) {
            messages += other.messages
            removed += other.removed
            cleared.merge(other.cleared) { max($0, $1) }
            files += other.files
        }
    }

    private let api: APIClient
    private let store: MessageStore
    private var pulling: Task<Changes, Error>?
    private var checked: [String: Date] = [:]

    public init(api: APIClient, store: MessageStore) {
        self.api = api
        self.store = store
    }

    /// Brings everything that changed since the last pull. Two calls at once share one trip.
    public func pull() async throws -> Changes {
        if let pulling { return try await pulling.value }
        let task = Task { try await self.pullNow() }
        pulling = task
        defer { pulling = nil }
        return try await task.value
    }

    private func pullNow() async throws -> Changes {
        var changes = Changes()
        guard var cursor = await cursor() else {
            // First time: only a starting point. The history comes with `backfill`.
            let start = try await api.sync()
            await store.setNote("\(start.after)|\(start.since)", for: Self.cursorNote)
            return changes
        }
        for _ in 0..<200 {
            let answer = try await api.sync(since: cursor.since, after: cursor.after)
            await store.putCopies(answer.messages)
            for message in answer.messages where !(await store.isDeviceOnly(message.conversationId)) { changes.messages.append(message) }
            changes.removed += await store.removeCopies(ids: answer.hidden)
            for item in answer.cleared where !(await store.isDeviceOnly(item.conversationId)) {
                await store.clear(item.conversationId, through: item.clearedAt)
                changes.cleared[item.conversationId] = item.clearedAt
            }
            cursor = (answer.since, answer.after)
            await store.setNote("\(answer.after)|\(answer.since)", for: Self.cursorNote)
            if !answer.more { break }
        }
        return changes
    }

    private func cursor() async -> (since: String, after: Int)? {
        guard let note = await store.note(Self.cursorNote), let bar = note.firstIndex(of: "|"),
              let after = Int(note[..<bar]) else { return nil }
        return (String(note[note.index(after: bar)...]), after)
    }

    /// Whether the whole history of a chat is already on this phone.
    public func isWhole(_ conversationId: String) async -> Bool {
        await store.note(Self.wholeNote(conversationId)) != nil
    }

    /// Brings one more page of older messages. Answers the page, oldest first; empty when the chat is whole.
    @discardableResult
    public func backfill(_ conversationId: String, limit: Int = 100) async throws -> [SealedMessage] {
        if await isWhole(conversationId) { return [] }
        if await store.isDeviceOnly(conversationId) { return [] }
        let page = try await api.messages(in: conversationId, before: await store.oldestSeq(in: conversationId), limit: limit)
        await store.putCopies(page.messages)
        if !page.more { await store.setNote("1", for: Self.wholeNote(conversationId)) }
        return page.messages.reversed()
    }

    /// The history of this chat has to be asked for again (it was emptied here and the server said no).
    public func forgetWhole(_ conversationId: String) async {
        await store.setNote(nil, for: Self.wholeNote(conversationId))
    }

    /// Drops what this phone still has of a chat and the server no longer does. Answers the ids dropped.
    /// Asked at most once every `every` seconds per chat.
    public func validate(_ conversationId: String, every: TimeInterval = 600, now: Date = Date()) async throws -> [String] {
        if let last = checked[conversationId], now.timeIntervalSince(last) < every { return [] }
        if await store.isDeviceOnly(conversationId) { return [] }
        guard let from = await store.oldestSeq(in: conversationId), let through = await store.newestSeq(in: conversationId) else { return [] }
        checked[conversationId] = now
        do {
            let answer = try await api.standing(in: conversationId, from: from)
            return await store.keepOnly(answer.seqs, in: conversationId, from: from, through: through)
        } catch {
            checked[conversationId] = nil
            throw error
        }
    }

    public func forget(_ conversationId: String) async {
        checked[conversationId] = nil
        await store.forget(conversationId)
    }

    /// Stops what is on its way. The copy stays as it is.
    public func pause() {
        pulling?.cancel()
        checked = [:]
    }

    public func reset() async {
        pulling?.cancel()
        checked = [:]
        await store.removeAll()
    }

    private static let cursorNote = "sync"
    private static func wholeNote(_ conversationId: String) -> String { "whole:\(conversationId)" }
}
