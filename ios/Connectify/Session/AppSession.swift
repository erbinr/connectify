import ConnectifyCore
import Foundation
import Observation
import SwiftUI
import UIKit
import UserNotifications

/// Something just done to a message that can still be taken back.
struct Undoable: Equatable, Identifiable {
    static let seconds = 5.0

    var id: String
    var label: String
}

/// The messages of one chat, as far as they have been loaded. Oldest first.
struct ChatThread {
    var messages: [ChatMessage] = []
    var hasMore = true
    var loaded = false
    var loadingOlder = false
}

/// Everything the screens show, and every action they can take. One per app.
@MainActor
@Observable
final class AppSession {
    enum Phase: Equatable {
        case loading
        case signedOut
        /// Signed in, but still without username, birth date and key.
        case onboarding
        /// The account exists but its private key is not on this phone.
        case keyMissing
        /// Suspended by moderation: it can only be deleted or signed out of.
        case suspended
        case ready
    }

    private(set) var phase: Phase = .loading
    private(set) var account: Account?
    private(set) var config: ServerConfig?
    var contacts = Contacts()
    var conversations: [Conversation] = []
    /// The last message of each chat, already open, for the list.
    var previews: [String: ChatMessage] = [:]
    var threads: [String: ChatThread] = [:]
    @ObservationIgnored private var laterFlush: Task<Void, Never>?
    var pending: [PendingMessage] = []
    /// chat id → who is typing → until when
    var typing: [String: [String: Date]] = [:]
    var presence: [String: Presence] = [:]
    /// What was left half written in each chat. Sealed on disk like everything else.
    private(set) var drafts: [String: String] = [:]
    /// Contacts whose key changed, with the moment this phone noticed.
    var keyChanges: [String: Date] = [:]
    private(set) var connected = false
    /// Without connection for long enough to say so. The cuts that heal by themselves are not told.
    private(set) var offline = false
    /// A short notice over whatever is on screen.
    var notice: String?
    /// The chat on screen, so that what arrives there counts as read.
    var activeConversationId: String?
    /// A chat to open as soon as the list is on screen (from a notification).
    var conversationToOpen: String?

    let api: APIClient
    let disk: SealedDisk
    /// Photos and voice notes of the groups, and pictures of people: all of it can be downloaded again.
    let media: SealedDisk
    /// Photos and voice notes of the 1 to 1 chats. The server deletes its copy once they are here,
    /// so this is not a cache: nothing in it can be asked for again.
    let files: SealedDisk
    /// Every message of every chat, on this phone. Those of the 1 to 1 chats exist nowhere else.
    let store: MessageStore
    private let sync: ChatSync
    /// What reaches the 1 to 1 chats and what is done in them.
    private(set) var queue: DeviceQueue?
    private let secrets: KeychainStore
    /// The last thing done to a message that can still be taken back.
    private(set) var undoable: Undoable?
    /// What was done in 1 to 1 chats and the server has not taken yet. Sealed on disk, so that
    /// leaving the app does not lose it.
    @ObservationIgnored private var actions: [DeviceQueue.Action] = []
    /// The ones still inside their five seconds: client id → the clock that lets them go.
    @ObservationIgnored private var held: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var sendingActions = false
    @ObservationIgnored private var deviceRegistered = false
    /// 1 to 1 chats the server no longer has (the other account is gone) and this phone still does.
    @ObservationIgnored private var closed: Set<String> = []
    @ObservationIgnored private var backfill: Task<Void, Never>?
    private let identities: IdentityStore
    private(set) var messenger: Messenger?
    private var socket: LiveSocket?
    private var socketTask: Task<Void, Never>?
    @ObservationIgnored private var flushing = false
    @ObservationIgnored private var isActive = true
    /// Signing out: what a suspended account is refused on the way does not bring its screen back.
    @ObservationIgnored private var leaving = false
    @ObservationIgnored private var connectionWatch: Task<Void, Never>?
    /// chat id → the last message there was when it was emptied. Whatever arrives late from before that is ignored.
    @ObservationIgnored private var clearedUpTo: [String: Int] = [:]
    /// Deleted for me, even if an answer already on its way still brings them.
    @ObservationIgnored private var hiding: Set<String> = []
    @ObservationIgnored private var storing: Task<Void, Never>?
    @ObservationIgnored private var lastTypingSent: [String: Date] = [:]
    @ObservationIgnored private var pushToken: String?

    init() {
        let local = KeychainStore(service: AppConfig.keychainService)
        // The private key travels with iCloud Keychain, so a new iPhone can still read old chats.
        let synced = KeychainStore(service: AppConfig.keychainService, synced: true)
        api = APIClient(baseURL: AppConfig.apiBase, sessions: SessionStore(secrets: local))
        identities = IdentityStore(secrets: synced)
        let key = SealedDisk.key(in: local)
        let manager = FileManager.default
        let support = (manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? manager.temporaryDirectory).appendingPathComponent("Connectify", isDirectory: true)
        let caches = (manager.urls(for: .cachesDirectory, in: .userDomainMask).first ?? manager.temporaryDirectory).appendingPathComponent("ConnectifyMedia", isDirectory: true)
        secrets = local
        disk = SealedDisk(directory: support, key: key)
        media = SealedDisk(directory: caches, key: key)
        // Not in Caches: iOS empties that folder when it wants, and these exist nowhere else.
        var kept = support.deletingLastPathComponent().appendingPathComponent("ConnectifyFiles", isDirectory: true)
        files = SealedDisk(directory: kept, key: key)
        // Sealed with a key that never leaves this phone: a backup of them would open nowhere.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? kept.setResourceValues(values)
        // In a folder of its own: signing out deletes the other one whole, and this file stays open.
        store = MessageStore(file: support.deletingLastPathComponent().appendingPathComponent("ConnectifyMessages/messages.db"), key: key)
        sync = ChatSync(api: api, store: store)
        api.whenSignedOut { [weak self] in
            Task { @MainActor in self?.sessionEnded() }
        }
        api.whenSuspended { [weak self] in
            Task { @MainActor in await self?.suspend() }
        }
    }

    var me: String { account?.id ?? "" }

    // MARK: Starting and signing in

    func start() async {
        guard phase == .loading else { return }
        Task { config = try? await api.config() }
        guard api.isSignedIn else {
            phase = .signedOut
            return
        }
        if let saved = await disk.load(Account.self, from: "account.json") {
            account = saved
            await route()
        }
        do {
            let fresh = try await api.me()
            await accept(fresh)
            if phase == .loading || phase == .onboarding || phase == .keyMissing { await route() }
        } catch let error as APIError where error.isUnauthorized {
            sessionEnded()
        } catch let error as APIError where error.isSuspended {
            await suspend()
        } catch {
            // No connection: carry on with what was saved, if anything.
            if account == nil { phase = .signedOut }
        }
    }

    func signedIn(_ result: APIClient.SignIn) async {
        await accept(result.user)
        await route()
    }

    private func accept(_ fresh: Account) async {
        account = fresh
        await disk.save(fresh, as: "account.json")
        await messenger?.update(account: fresh)
    }

    /// Decides which screen comes next from what the account has and what this phone holds.
    private func route() async {
        guard let account else {
            phase = .signedOut
            return
        }
        guard account.onboarded else {
            phase = .onboarding
            return
        }
        guard let identity = identities.load(for: account.id), identity.publicKey == account.user.publicKey else {
            phase = .keyMissing
            return
        }
        if messenger == nil {
            await claim(for: account.id)
            let memory = await disk.load(Messenger.Memory.self, from: "keys.json") ?? Messenger.Memory()
            let made = Messenger(api: api, account: account, identity: identity, memory: memory)
            messenger = made
            queue = DeviceQueue(api: api, store: store, messenger: made, myId: account.id)
        }
        if phase != .ready {
            phase = .ready
            await enter()
        }
    }

    /// Signing out leaves the chats on the phone: the 1 to 1 ones exist nowhere else, and they are
    /// there again when the same person signs back in. If somebody else signs in, they go first.
    private func claim(for accountId: String) async {
        let owner = await store.note(Self.ownerNote)
        if let owner, owner != accountId {
            await sync.reset()
            await files.removeAll()
            await media.removeAll()
            await disk.remove("keys.json")
            await disk.remove("actions.json")
        }
        if owner != accountId { await store.setNote(accountId, for: Self.ownerNote) }
    }

    private static let ownerNote = "owner"

    /// The key is made on the phone and saved before the server hears of it, so it cannot be lost on the way.
    func finishOnboarding(username: String, birthDate: Date, displayName: String) async throws {
        guard let account else { return }
        let identity = identities.load(for: account.id) ?? E2E.Identity()
        try identities.save(identity, for: account.id)
        let fresh = try await api.onboard(username: username, birthDate: Rules.dayString(birthDate), displayName: displayName, publicKey: identity.publicKey)
        await accept(fresh)
        await route()
    }

    /// Looks again: iCloud Keychain can take a moment to bring the key to a new phone.
    func retryKey() async {
        await route()
    }

    /// Starts over with a new key. What was sent to the old one stays unreadable on this phone.
    func replaceKey() async throws {
        guard let account else { return }
        let previous = identities.load(for: account.id)
        let identity = E2E.Identity()
        try identities.save(identity, for: account.id)
        let fresh: Account
        do {
            fresh = try await api.setPublicKey(identity.publicKey)
        } catch {
            // The answer may have been lost after the server took the key: then the new one is good.
            if let now = try? await api.me(), now.user.publicKey == identity.publicKey {
                fresh = now
            } else {
                // Not accepted: the key that was in the keychain goes back, it may still be of use.
                if let previous { try? identities.save(previous, for: account.id) } else { identities.remove(for: account.id) }
                throw error
            }
        }
        messenger = nil
        queue = nil
        await disk.remove("keys.json")
        await accept(fresh)
        await route()
    }

    func signOut() async {
        // The chats leave the screen now. The server gets a few seconds to hear about it, no more.
        leaving = true
        defer { leaving = false }
        phase = .loading
        let goodbye = Task { [api, pushToken] in
            if let pushToken { try? await api.unregisterPush(token: pushToken) }
            await api.signOut()
        }
        let limit = Task {
            try? await Task.sleep(for: .seconds(4))
            goodbye.cancel()
        }
        await goodbye.value
        limit.cancel()
        await wipe(everything: false)
    }

    func deleteAccount() async throws {
        let id = account?.id
        try await api.deleteAccount()
        // A suspended account that has just signed in never got to say who it is.
        if let id { identities.remove(for: id) }
        await wipe(everything: true)
    }

    /// Moderation suspended the account. The chats leave the screen but stay on this phone, in case it was a mistake.
    private func suspend() async {
        guard !leaving, phase != .signedOut || api.isSignedIn else { return }
        phase = .suspended
        socketTask?.cancel()
        await socket?.stop()
        socket = nil
    }

    private func sessionEnded() {
        guard phase != .signedOut else { return }
        Task { await wipe(everything: false) }
    }

    /// Takes the account off the screen. With `everything` (the account was deleted) nothing of it
    /// stays on this phone. Otherwise the messages, their files and the keys that open them stay,
    /// sealed, for when the same person signs in again: those of the 1 to 1 chats exist nowhere else.
    private func wipe(everything: Bool) async {
        socketTask?.cancel()
        await socket?.stop()
        socket = nil
        if !everything { await saveKeys() }
        for clock in held.values { clock.cancel() }
        held = [:]
        undoable = nil
        actions = []
        clearing = [:]
        closed = []
        deviceRegistered = false
        messenger = nil
        queue = nil
        account = nil
        contacts = Contacts()
        conversations = []
        previews = [:]
        threads = [:]
        pending = []
        typing = [:]
        presence = [:]
        keyChanges = [:]
        drafts = [:]
        Transcripts.shared.forgetAll()
        lastTypingSent = [:]
        backfill?.cancel()
        backfill = nil
        connectionWatch?.cancel()
        clearedUpTo = [:]
        hiding = []
        await storing?.value
        Pictures.shared.forgetAll()
        connected = false
        offline = false
        activeConversationId = nil
        if everything {
            await sync.reset()
            await disk.removeAll()
            await media.removeAll()
            await files.removeAll()
        } else {
            await sync.pause()
            let keys = await disk.read("keys.json")
            let waiting = await disk.read("actions.json")
            await disk.removeAll()
            if let keys { await disk.write(keys, as: "keys.json") }
            if let waiting { await disk.write(waiting, as: "actions.json") }
        }
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        try? await UNUserNotificationCenter.current().setBadgeCount(0)
        phase = .signedOut
    }

    // MARK: Loading

    private func enter() async {
        if let saved = await disk.load([Conversation].self, from: "chats.json") {
            conversations = saved
            await openPreviews(for: saved)
        }
        if let saved = await disk.load(Contacts.self, from: "contacts.json") { contacts = saved }
        pending = await disk.load([PendingMessage].self, from: "outbox.json") ?? []
        // Whatever is here was done before the app closed: its time to be undone is over.
        actions = await disk.load([DeviceQueue.Action].self, from: "actions.json") ?? []
        drafts = await disk.load([String: String].self, from: "drafts.json") ?? [:]
        await Transcripts.shared.load(from: disk)
        await openSavedThreads()
        startSocket()
        await refresh()
        await flush()
        await sendActions()
        // Last and apart: the question can stay unanswered on screen for as long as the person wants.
        Task { await Push.shared.enable(for: self) }
    }

    /// Loads contacts and chats again. Safe to call at any time.
    func refresh() async {
        guard phase == .ready else { return }
        await registerDevice()
        async let freshContacts = try? api.contacts()
        async let freshChats = try? api.conversations()
        let (people, chats) = await (freshContacts, freshChats)
        if let people {
            contacts = people
            await messenger?.learn(people.friends.map(\.user))
            await disk.save(people, as: "contacts.json")
        }
        guard phase == .ready else { return }
        if let answer = chats {
            // The answer may be from before a chat was emptied: that does not come back.
            var chats: [Conversation] = []
            for chat in answer { chats.append(settled(await withLocalSummary(chat))) }
            chats = chats.filter { clearedUpTo[$0.id] == nil || $0.isGroup || $0.lastMessage != nil }
            chats += await unlisted(besides: chats)
            guard phase == .ready else { return }
            conversations = chats
            await messenger?.learn(chats)
            await openPreviews(for: chats)
            await disk.save(chats, as: "chats.json")
            // "It reached my phone", for the second tick on the other side.
            for chat in chats where chat.unread > 0 && chat.id != activeConversationId { markDelivered(chat) }
        }
        await pullChanges()
        await drainQueue()
        await noteKeyChanges()
        await saveKeys()
        updateBadge()
        bringHistory()
    }

    /// The server leaves out of its list a 1 to 1 chat nobody has written in, and knows nothing of
    /// one whose other account is gone. A chat stays here anyway if it is on screen, if its first
    /// message is on the way out, or if this phone has messages of it: they exist nowhere else.
    private func unlisted(besides listed: [Conversation]) async -> [Conversation] {
        let known = Set(listed.map(\.id))
        var kept: [Conversation] = []
        for chat in conversations where chat.kind == .direct && !known.contains(chat.id) && clearedUpTo[chat.id] == nil {
            let hasMessages = await store.count(in: chat.id) > 0
            guard hasMessages || chat.id == activeConversationId || pending.contains(where: { $0.conversationId == chat.id }) else { continue }
            if closed.contains(chat.id) {
                kept.append(chat)
                continue
            }
            do {
                let fresh = try await api.conversation(chat.id)
                kept.append(settled(await withLocalSummary(fresh)))
            } catch let error as APIError where error.status == 404 {
                guard hasMessages else { continue }
                // Gone from the server. What was said stays to be read; nothing more can be written.
                closed.insert(chat.id)
                var left = chat
                left.canSend = false
                kept.append(left)
            } catch {
                kept.append(chat)
            }
        }
        return kept
    }

    /// The server has neither the last message nor the count of unread of a 1 to 1 chat: this phone does.
    private func withLocalSummary(_ given: Conversation) async -> Conversation {
        guard given.kind == .direct, let queue else { return given }
        await store.keepOnDevices(given.id)
        var chat = given
        let summary = await queue.summary(of: chat)
        chat.lastMessage = summary.last
        chat.unread = chat.id == activeConversationId && isActive ? 0 : summary.unread
        // My own "read" may be newer here than what the server had when it answered.
        if let mine = chat.members.firstIndex(where: { $0.id == me }), let local = conversation(chat.id)?.member(me)?.lastReadAt,
           local > (chat.members[mine].lastReadAt ?? .distantPast) {
            chat.members[mine].lastReadAt = local
            chat.unread = chat.id == activeConversationId && isActive ? 0 : await store.unread(in: chat.id, after: local, mine: me)
        }
        return chat
    }

    /// Works the line under the name and the count of a 1 to 1 chat out again, after something changed in it.
    private func summarize(_ conversationId: String) async {
        guard let current = conversation(conversationId), current.kind == .direct else { return }
        let fresh = await withLocalSummary(current)
        guard let index = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        conversations[index].lastMessage = fresh.lastMessage
        conversations[index].unread = fresh.unread
        if let last = fresh.lastMessage { conversations[index].lastMessageAt = max(conversations[index].lastMessageAt ?? .distantPast, last.createdAt) }
        await openPreviews(for: [conversations[index]])
    }

    /// "It reached my phone", for the second tick on the other side.
    private func markDelivered(_ chat: Conversation) {
        let through = chat.kind == .direct ? chat.lastMessage?.createdAt : nil
        Task { try? await api.mark(chat.id, read: false, through: through) }
    }

    /// The server keeps a queue for each device, under an id the device gives itself. Until it has
    /// heard it in this session, nothing of a 1 to 1 chat comes or goes.
    private func registerDevice() async {
        guard !deviceRegistered, api.isSignedIn else { return }
        // The model ("iPhone"), not the name the person gave the phone.
        if (try? await api.registerDevice(id: DeviceIdentity.id(in: secrets), name: UIDevice.current.model)) != nil { deviceRegistered = true }
    }

    // MARK: The 1 to 1 chats, which live on the devices

    /// Brings what waits for this device, saves it with its files and only then tells the server,
    /// which forgets it. Safe to call at any time.
    private func drainQueue() async {
        guard phase == .ready, let queue, let messenger else { return }
        await registerDevice()
        await storing?.value
        let files = files
        do {
            let changes = try await queue.drain(
                lookup: { [weak self] id in await self?.conversation(id) },
                keep: { message in
                    for item in message.files {
                        if await files.has(item.id) { continue }
                        do {
                            await files.write(try await messenger.download(item), as: item.id)
                            // Not written (a full disk): the server keeps it until it is.
                            if !(await files.has(item.id)) { return false }
                        } catch let error as APIError where error.status == 404 || error.status == 403 || error.code == "no_key" {
                            // It is not on the server any more, or does not open: waiting changes nothing.
                            continue
                        } catch {
                            return false
                        }
                    }
                    return true
                }
            )
            await apply(changes, arrived: true)
        } catch let error as APIError where error.code == "device_required" {
            deviceRegistered = false
        } catch {
            // No connection: it all waits on the server.
        }
    }

    /// Shows what changed in the 1 to 1 chats. `arrived`: it came from somebody else, so what is
    /// new counts as unread and as delivered.
    private func apply(_ changes: ChatSync.Changes, arrived: Bool) async {
        guard let messenger, !changes.isEmpty else { return }
        for id in changes.files {
            await files.remove(id)
            await media.remove(id)
        }
        var touched = Set(changes.cleared.keys)
        for id in changes.cleared.keys where threads[id] != nil {
            guard let chat = conversation(id) else { continue }
            let left = await messenger.open(await store.page(in: id, limit: Self.pageSize), in: chat)
            threads[id]?.messages = left
            threads[id]?.hasMore = false
        }
        if !changes.removed.isEmpty {
            drop(Set(changes.removed))
            // Which chats they were in is not said: every 1 to 1 chat gets its line worked out again.
            touched.formUnion(conversations.filter { $0.kind == .direct }.map(\.id))
        }
        var news: Set<String> = []
        for sealed in changes.messages {
            let id = sealed.conversationId
            var chat = conversation(id)
            if chat == nil, let fetched = try? await api.conversation(id) {
                await adopt(fetched)
                chat = fetched
            }
            guard let chat else { continue }
            touched.insert(id)
            let known = threads[id]?.messages.contains { $0.id == sealed.id } ?? false
            let isNew = !known && !sealed.isGone && (chat.lastMessage?.seq ?? -1) < sealed.seq
            let message = await messenger.open(sealed, in: chat)
            if threads[id] != nil, !isGone(sealed) {
                if id == activeConversationId {
                    withAnimation(.snappy(duration: 0.28)) { put(message, in: id) }
                } else {
                    put(message, in: id)
                }
            }
            pending.removeAll { $0.clientId == message.clientId }
            guard arrived, isNew, message.senderId != me else { continue }
            typing[id]?[message.senderId] = nil
            news.insert(id)
            if case .voice(let item) = message.body { Transcripts.shared.consider(item, in: id, session: self) }
        }
        for id in touched { await summarize(id) }
        for id in news {
            if activeConversationId == id, UIApplication.shared.applicationState == .active {
                markRead(id)
            } else if let chat = conversation(id) {
                markDelivered(chat)
            }
        }
        updateBadge()
        saveChats()
        await saveKeys()
    }

    private func saveActions() {
        let snapshot = actions
        Task { await disk.save(snapshot, as: "actions.json") }
    }

    /// Does something in a 1 to 1 chat: on this phone at once, and then on its way to the other
    /// devices. With a label it waits five seconds first, in which it can be undone.
    private func act(undo label: String? = nil, _ make: (DeviceQueue) async throws -> (action: DeviceQueue.Action, changes: ChatSync.Changes)) async {
        guard let queue else { return }
        await storing?.value
        do {
            let done = try await make(queue)
            await apply(done.changes, arrived: false)
            actions.append(done.action)
            saveActions()
            if let label {
                hold(done.action, label: label)
            } else {
                await sendActions()
            }
        } catch {
            show(error)
        }
    }

    /// Five seconds to take it back. Nothing leaves the phone before.
    private func hold(_ action: DeviceQueue.Action, label: String) {
        // One thing at a time can be undone: the one before goes on its way now.
        if let previous = undoable { release(previous.id) }
        withAnimation(.snappy(duration: 0.25)) { undoable = Undoable(id: action.clientId, label: label) }
        held[action.clientId] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Undoable.seconds))
            guard !Task.isCancelled else { return }
            self?.release(action.clientId)
        }
    }

    private func release(_ id: String) {
        held[id]?.cancel()
        held[id] = nil
        if undoable?.id == id { withAnimation(.snappy(duration: 0.25)) { undoable = nil } }
        Task { await sendActions() }
    }

    /// Takes back the last thing done, while its five seconds last. Nobody else ever heard of it.
    func undoLast() async {
        guard let undoable, let queue, let index = actions.firstIndex(where: { $0.clientId == undoable.id }), held[undoable.id] != nil else { return }
        held[undoable.id]?.cancel()
        held[undoable.id] = nil
        withAnimation(.snappy(duration: 0.25)) { self.undoable = nil }
        let action = actions.remove(at: index)
        saveActions()
        if action.kind == .clear {
            await unclear(action.conversationId)
        } else {
            await apply(await queue.undo(action), arrived: false)
        }
    }

    /// Passes on what is waiting, in order. What the server refuses is taken back with a notice.
    private func sendActions() async {
        guard !sendingActions, phase == .ready, let queue else { return }
        sendingActions = true
        defer { sendingActions = false }
        await registerDevice()
        while var action = actions.first(where: { held[$0.clientId] == nil }) {
            let id = action.clientId
            if !action.applied {
                // Emptying the chat: only now does it touch the disk.
                guard let chat = conversation(action.conversationId) else {
                    actions.removeAll { $0.clientId == id }
                    saveActions()
                    continue
                }
                let settled = await queue.settle(action, in: chat)
                action = settled.action
                if let index = actions.firstIndex(where: { $0.clientId == id }) { actions[index] = action }
                saveActions()
                clearing[action.conversationId] = nil
                clearedUpTo[action.conversationId] = nil
                await store.setFloor(nil, of: action.conversationId)
                await apply(settled.changes, arrived: false)
            }
            do {
                try await queue.send(action)
                actions.removeAll { $0.clientId == id }
                saveActions()
                for file in action.files {
                    await files.remove(file)
                    await media.remove(file)
                }
            } catch let error as APIError where error.status == 0 {
                // No connection: it goes out when there is one.
                break
            } catch let error as APIError where error.code == "device_required" {
                deviceRegistered = false
                await registerDevice()
                if !deviceRegistered { break }
            } catch {
                actions.removeAll { $0.clientId == id }
                saveActions()
                // "Delete for me" and "empty the chat" are this account's own business: they stand.
                guard action.kind != .hide, action.kind != .clear else { continue }
                await apply(await queue.undo(action), arrived: false)
                show(error)
            }
        }
    }

    // MARK: The copy on this phone

    /// The chats at the top of the list are ready before anybody touches them.
    private func openSavedThreads() async {
        for chat in visibleConversations.prefix(20) { await openSaved(chat) }
    }

    private func openSaved(_ chat: Conversation) async {
        guard threads[chat.id] == nil, let messenger else { return }
        let saved = await store.page(in: chat.id, limit: Self.pageSize).filter { !isGone($0) }
        let opened = await messenger.open(saved, in: chat)
        guard threads[chat.id] == nil, phase == .ready else { return }
        threads[chat.id] = ChatThread(messages: opened, loaded: !opened.isEmpty)
    }

    /// Saves one that arrived or changed. One after another, so that the last change is the one that stays.
    /// In a 1 to 1 chat only what this phone itself just sent is saved this way (`mine`): everything
    /// else comes through the queue, checked.
    private func keep(_ message: SealedMessage, mine: Bool = false) {
        let chat = conversation(message.conversationId)
        storing = Task { [store, queue, storing] in
            await storing?.value
            if let chat, chat.kind == .direct {
                if mine { await queue?.sent(message, in: chat) }
            } else {
                await store.putCopies([message])
            }
        }
    }

    /// Emptied or deleted here, even if the server had not heard yet when it wrote its answer.
    private func isGone(_ message: SealedMessage) -> Bool {
        hiding.contains(message.id) || message.seq <= clearedUpTo[message.conversationId] ?? -1
    }

    /// The chat without its last message, if it is one of those.
    private func settled(_ chat: Conversation) -> Conversation {
        guard let last = chat.lastMessage, last.seq <= clearedUpTo[chat.id] ?? -1 else { return chat }
        var chat = chat
        chat.lastMessage = nil
        chat.unread = 0
        return chat
    }

    /// Asks the server what changed since the last time and shows it in the chats that are open.
    /// What is not on screen is already in the store by the time this returns.
    private func pullChanges() async {
        await storing?.value
        guard phase == .ready, let messenger, let changes = try? await sync.pull(), !changes.isEmpty else { return }
        for id in changes.cleared.keys where threads[id] != nil {
            guard let chat = conversation(id) else {
                threads[id] = nil
                continue
            }
            let left = await messenger.open(await store.page(in: id, limit: Self.pageSize), in: chat)
            threads[id]?.messages = left
            threads[id]?.hasMore = false
        }
        if !changes.removed.isEmpty {
            let gone = Set(changes.removed)
            drop(gone)
        }
        for sealed in changes.messages {
            let id = sealed.conversationId
            // Older than what is on screen: it is in the store and shows when the person scrolls up.
            guard !isGone(sealed), let thread = threads[id], let chat = conversation(id), sealed.seq >= (thread.messages.first?.seq ?? 0) else { continue }
            let message = await messenger.open(sealed, in: chat)
            put(message, in: id)
            pending.removeAll { $0.clientId == message.clientId }
        }
    }

    /// Takes messages that no longer exist out of whatever chat shows them.
    private func drop(_ ids: Set<String>) {
        for (id, thread) in threads where thread.messages.contains(where: { ids.contains($0.id) }) {
            withAnimation(.snappy(duration: 0.22)) { threads[id]?.messages.removeAll { ids.contains($0.id) } }
            if let preview = previews[id], ids.contains(preview.id) { previews[id] = threads[id]?.messages.last }
        }
    }

    /// Downloads the older history of every chat, most recent chats first, without getting in
    /// the way: a page at a time, with a pause between pages.
    private func bringHistory() {
        guard backfill == nil else { return }
        // Only the groups have a history on the server.
        let order = conversations.filter(\.isGroup).sorted { ($0.lastMessageAt ?? .distantPast) > ($1.lastMessageAt ?? .distantPast) }.map(\.id)
        let sync = sync
        backfill = Task(priority: .utility) { [weak self] in
            for id in order {
                while !Task.isCancelled, await !sync.isWhole(id) {
                    guard (try? await sync.backfill(id)) != nil else { break }
                    try? await Task.sleep(for: .milliseconds(120))
                }
                if Task.isCancelled { break }
            }
            await MainActor.run { self?.backfill = nil }
        }
    }

    /// Whether there is anything older than what the chat shows, here or on the server.
    private func hasOlder(_ conversationId: String, than seq: Int? = nil) async -> Bool {
        if conversation(conversationId)?.kind != .direct, await !sync.isWhole(conversationId) { return true }
        guard let oldest = seq ?? threads[conversationId]?.messages.first?.seq, let stored = await store.oldestSeq(in: conversationId) else { return false }
        return stored < oldest
    }

    private static let pageSize = 60

    /// The account as the server has just answered it.
    func adopt(account fresh: Account) async {
        await accept(fresh)
    }

    func refreshAccount() async {
        if let fresh = try? await api.me() { await accept(fresh) }
    }

    private func openPreviews(for chats: [Conversation]) async {
        guard let messenger else { return }
        for chat in chats {
            guard let last = chat.lastMessage else {
                previews[chat.id] = nil
                continue
            }
            if let shown = previews[chat.id], shown.id == last.id, shown.body != .locked, last.reactions.isEmpty, last.unsentAt == nil, last.expiredAt == nil, last.edit == nil { continue }
            previews[chat.id] = await messenger.open(last, in: chat)
        }
    }

    private func noteKeyChanges() async {
        guard let changed = await messenger?.takeKeyChanges() else { return }
        for id in changed where id != me { keyChanges[id] = Date() }
    }

    private func saveKeys() async {
        if let memory = await messenger?.snapshot() { await disk.save(memory, as: "keys.json") }
    }

    private func saveChats() {
        let snapshot = conversations
        Task { await disk.save(snapshot, as: "chats.json") }
    }

    private func updateBadge() {
        let count = conversations.filter { !$0.isMuted() && !$0.archived }.reduce(0) { $0 + $1.unread } + contacts.incoming.count
        Task { try? await UNUserNotificationCenter.current().setBadgeCount(count) }
    }

    // MARK: Looking things up

    func conversation(_ id: String) -> Conversation? {
        conversations.first { $0.id == id }
    }

    func friend(_ id: String) -> Friend? {
        contacts.friends.first { $0.id == id }
    }

    /// The freshest copy of a person this phone has.
    func user(_ id: String) -> User? {
        if id == me { return account?.user }
        if let friend = friend(id) { return friend.user }
        for chat in conversations {
            if let member = chat.member(id) { return member.user }
        }
        return nil
    }

    var visibleConversations: [Conversation] {
        conversations.filter { !$0.archived && !isBlank($0) }.sorted { $0.sortDate > $1.sortDate }
    }

    /// A 1 to 1 chat nobody has written in yet. It exists, but the list has nothing to say about it.
    private func isBlank(_ chat: Conversation) -> Bool {
        chat.kind == .direct && chat.lastMessage == nil && !pending.contains { $0.conversationId == chat.id }
    }

    var archivedConversations: [Conversation] {
        conversations.filter(\.archived).sorted { $0.sortDate > $1.sortDate }
    }

    var unreadTotal: Int {
        conversations.filter { !$0.archived }.reduce(0) { $0 + ($1.unread > 0 ? 1 : 0) }
    }

    func isOnline(_ userId: String) -> Bool {
        presence[userId]?.online ?? false
    }

    func typists(in conversationId: String, now: Date = Date()) -> [String] {
        (typing[conversationId] ?? [:]).filter { $0.value > now && $0.key != me }.map(\.key)
    }

    /// What the chat shows: what the server has, then what is still on its way out.
    func messages(in conversationId: String) -> [ChatMessage] {
        let sent = threads[conversationId]?.messages ?? []
        let known = Set(sent.map(\.clientId))
        let waiting = pending.filter { $0.conversationId == conversationId && !known.contains($0.clientId) }.map { $0.message(senderId: me) }
        return sent + waiting
    }

    func show(_ error: Error) {
        if error is CancellationError { return }
        // It has a screen of its own.
        if (error as? APIError)?.isSuspended == true { return }
        // Nobody asked for anything from a closed app: a cut connection is not news on coming back.
        if !isActive, (error as? APIError)?.status == 0 { return }
        notice = (error as? APIError)?.message ?? "Algo ha fallado."
    }

    /// Runs an action and shows its error, if any. Answers whether it worked.
    @discardableResult
    func attempt(_ action: () async throws -> Void) async -> Bool {
        do {
            try await action()
            return true
        } catch {
            show(error)
            return false
        }
    }

    func keepDraft(_ text: String, in conversationId: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard drafts[conversationId] ?? "" != trimmed else { return }
        drafts[conversationId] = trimmed.isEmpty ? nil : trimmed
        let snapshot = drafts
        Task { await disk.save(snapshot, as: "drafts.json") }
    }

    // MARK: Chats

    private func upsert(_ given: Conversation) {
        var chat = settled(given)
        if let index = conversations.firstIndex(where: { $0.id == chat.id }) {
            if chat.kind == .direct {
                // The server knows neither of these for a 1 to 1 chat: what this phone worked out stays.
                let known = conversations[index]
                chat.lastMessage = known.lastMessage
                chat.unread = known.unread
                if let mine = chat.members.firstIndex(where: { $0.id == me }), let read = known.member(me)?.lastReadAt, read > (chat.members[mine].lastReadAt ?? .distantPast) {
                    chat.members[mine].lastReadAt = read
                }
                if closed.contains(chat.id) { chat.canSend = false }
            }
            conversations[index] = chat
        } else {
            conversations.append(chat)
        }
        saveChats()
        updateBadge()
    }

    private func adopt(_ chat: Conversation) async {
        upsert(chat)
        await messenger?.learn(chat.members.map(\.user))
        if chat.kind == .direct {
            await summarize(chat.id)
        } else {
            await openPreviews(for: [settled(chat)])
        }
        await noteKeyChanges()
    }

    func openDirect(with userId: String) async throws -> Conversation {
        if let existing = conversations.first(where: { $0.kind == .direct && $0.member(userId) != nil }) { return existing }
        let chat = try await api.openDirect(with: userId)
        await adopt(chat)
        return chat
    }

    /// Shows a chat from what this phone already has, at once, and then catches up with the server.
    func loadThread(_ conversationId: String) async {
        guard let messenger, let chat = conversation(conversationId) else { return }
        await openSaved(chat)
        if chat.kind == .direct {
            // All there is of it is on this phone, plus whatever still waits in the queue.
            threads[conversationId]?.loaded = true
            let more = await hasOlder(conversationId)
            threads[conversationId]?.hasMore = more
            await drainQueue()
            await saveKeys()
            return
        }
        // Little or nothing here yet (a new phone, a chat never opened): bring the newest page now.
        if (threads[conversationId]?.messages.count ?? 0) < Self.pageSize, await !sync.isWhole(conversationId) {
            if (try? await sync.backfill(conversationId, limit: Self.pageSize)) != nil {
                let saved = await store.page(in: conversationId, limit: Self.pageSize).filter { !isGone($0) }
                let opened = await messenger.open(saved, in: conversation(conversationId) ?? chat)
                add(opened, to: conversationId)
                threads[conversationId]?.loaded = true
            }
        } else {
            threads[conversationId]?.loaded = true
        }
        let more = await hasOlder(conversationId)
        threads[conversationId]?.hasMore = more
        await pullChanges()
        await saveKeys()
        // Last, and seldom: drop what this phone still has and the server no longer does.
        if let gone = try? await sync.validate(conversationId), !gone.isEmpty { drop(Set(gone)) }
    }

    /// `adding` runs right before the older messages go on screen.
    func loadOlder(_ conversationId: String, adding: () -> Void = {}) async {
        guard let messenger, let chat = conversation(conversationId), let thread = threads[conversationId],
              thread.loaded, thread.hasMore, !thread.loadingOlder, let oldest = thread.messages.first else { return }
        threads[conversationId]?.loadingOlder = true
        defer { threads[conversationId]?.loadingOlder = false }
        var page = await store.page(in: conversationId, before: oldest.seq, limit: Self.pageSize)
        if page.isEmpty, chat.isGroup, await !sync.isWhole(conversationId) {
            guard (try? await sync.backfill(conversationId)) != nil else { return }
            page = await store.page(in: conversationId, before: oldest.seq, limit: Self.pageSize)
        }
        let opened = await messenger.open(page.filter { !isGone($0) }, in: chat)
        let more = await hasOlder(conversationId, than: page.first?.seq)
        // All in one step: the list asks for the next page as soon as it sees this one.
        adding()
        add(opened, to: conversationId)
        threads[conversationId]?.hasMore = more
    }

    /// The new list is worked out before writing. `threads[id]?.x = …` opens the write first and only
    /// then looks at the right side, so reading `threads` or waiting there stops the app.
    private func add(_ opened: [ChatMessage], to conversationId: String) {
        guard let current = threads[conversationId]?.messages else { return }
        threads[conversationId]?.messages = merge(current, with: opened)
    }

    /// One list, oldest first, with the newer copy of each message winning.
    private func merge(_ current: [ChatMessage], with incoming: [ChatMessage]) -> [ChatMessage] {
        var byId: [String: ChatMessage] = [:]
        for message in current { byId[message.id] = message }
        for message in incoming { byId[message.id] = message }
        return byId.values.sorted { $0.seq < $1.seq }
    }

    func markRead(_ conversationId: String) {
        guard let index = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        guard conversations[index].unread > 0 || previews[conversationId].map({ $0.senderId != me }) == true else { return }
        conversations[index].unread = 0
        updateBadge()
        if conversations[index].kind == .direct {
            // Up to the newest message this phone has: the server cannot know which that is.
            let through = conversations[index].lastMessage?.createdAt
            if let through, let mine = conversations[index].members.firstIndex(where: { $0.id == me }) {
                conversations[index].members[mine].lastReadAt = max(conversations[index].members[mine].lastReadAt ?? .distantPast, through)
            }
            Task { try? await api.mark(conversationId, read: true, through: through) }
        } else {
            Task { try? await api.mark(conversationId, read: true) }
        }
        UNUserNotificationCenter.current().getDeliveredNotifications { notices in
            let mine = notices.filter { $0.request.content.threadIdentifier == conversationId }.map(\.request.identifier)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: mine)
        }
    }

    // Every action below shows its result at once and lets the server catch up. If the server
    // says no, the screen goes back to what it was and a notice says why.

    /// Changes one chat on screen now. Answers the chat as it was, to put back if the server refuses.
    private func change(_ conversationId: String, _ edit: (inout Conversation) -> Void) -> Conversation? {
        guard let index = conversations.firstIndex(where: { $0.id == conversationId }) else { return nil }
        let before = conversations[index]
        edit(&conversations[index])
        updateBadge()
        return before
    }

    func setMute(_ conversationId: String, _ mute: APIClient.Mute) async {
        let before = change(conversationId) { chat in
            switch mute {
            case .off: chat.mutedUntil = nil
            case .until(let date): chat.mutedUntil = date
            case .forever: chat.mutedUntil = .distantFuture
            }
        }
        do {
            upsert(try await api.mute(conversationId, mute))
        } catch {
            if let before { upsert(before) }
            show(error)
        }
    }

    func setArchived(_ conversationId: String, _ archived: Bool) async {
        let before = change(conversationId) { $0.archived = archived }
        do {
            upsert(try await api.archive(conversationId, archived))
        } catch {
            if let before { upsert(before) }
            show(error)
        }
    }

    /// Empties the chat on this account only. The other side keeps its copy.
    ///
    /// It is empty from this moment, whatever the server or the disk still bring from before. The
    /// copies on this phone are cleaned up behind, once the server has accepted.
    func clearChat(_ conversationId: String) async {
        guard let before = conversation(conversationId) else { return }
        if before.kind == .direct {
            await clearDirect(before)
            return
        }
        let thread = threads[conversationId]
        let preview = previews[conversationId]
        let waiting = pending.filter { $0.conversationId == conversationId }
        clearedUpTo[conversationId] = max(before.lastMessage?.seq ?? 0, thread?.messages.last?.seq ?? 0)
        threads[conversationId] = ChatThread(messages: [], hasMore: false, loaded: true)
        previews[conversationId] = nil
        pending.removeAll { $0.conversationId == conversationId }
        if before.isGroup {
            _ = change(conversationId) {
                $0.unread = 0
                $0.lastMessage = nil
            }
        } else {
            conversations.removeAll { $0.id == conversationId }
        }
        await store.setFloor(clearedUpTo[conversationId], of: conversationId)
        do {
            let chat = try await api.clear(conversationId)
            if chat.isGroup { upsert(chat) }
            saveChats()
            savePending()
            await storing?.value
            await store.clear(conversationId)
            for item in waiting { for file in item.files { await media.remove(file.name) } }
        } catch {
            clearedUpTo[conversationId] = nil
            await store.setFloor(nil, of: conversationId)
            if let thread { threads[conversationId] = ChatThread(messages: merge(thread.messages, with: threads[conversationId]?.messages ?? []), hasMore: thread.hasMore, loaded: thread.loaded) }
            previews[conversationId] = previews[conversationId] ?? preview
            pending = waiting + pending
            upsert(before)
            show(error)
        }
    }

    /// A 1 to 1 chat is emptied on the phones, not on the server. It looks empty at once; the disk is
    /// touched when the five seconds to undo it are over, and then the other devices of this
    /// account are told, sealed, up to which message.
    private func clearDirect(_ before: Conversation) async {
        guard let queue else { return }
        let id = before.id
        await storing?.value
        do {
            guard let action = try await queue.emptying(before) else { return }
            clearing[id] = Clearing(chat: before, thread: threads[id], preview: previews[id])
            clearedUpTo[id] = max(before.lastMessage?.seq ?? 0, threads[id]?.messages.last?.seq ?? 0)
            await store.setFloor(clearedUpTo[id], of: id)
            threads[id] = ChatThread(messages: [], hasMore: false, loaded: true)
            previews[id] = nil
            _ = change(id) {
                $0.unread = 0
                $0.lastMessage = nil
            }
            actions.append(action)
            saveActions()
            hold(action, label: "Chat vaciado")
        } catch {
            show(error)
        }
    }

    /// The chat as it was before it was emptied, to put back if that is undone.
    private struct Clearing {
        var chat: Conversation
        var thread: ChatThread?
        var preview: ChatMessage?
    }

    @ObservationIgnored private var clearing: [String: Clearing] = [:]

    private func unclear(_ conversationId: String) async {
        clearedUpTo[conversationId] = nil
        await store.setFloor(nil, of: conversationId)
        if let saved = clearing.removeValue(forKey: conversationId) {
            if let thread = saved.thread {
                threads[conversationId] = ChatThread(messages: merge(thread.messages, with: threads[conversationId]?.messages ?? []), hasMore: thread.hasMore, loaded: thread.loaded)
            } else {
                threads[conversationId] = nil
            }
            previews[conversationId] = previews[conversationId] ?? saved.preview
        } else {
            threads[conversationId] = nil
        }
        await summarize(conversationId)
        saveChats()
    }

    func noteTyping(in conversationId: String) {
        let now = Date()
        if let last = lastTypingSent[conversationId], now.timeIntervalSince(last) < 3 { return }
        lastTypingSent[conversationId] = now
        Task { await api.typing(in: conversationId) }
    }

    func watchPresence(in conversationId: String) async {
        guard let chat = conversation(conversationId), let peer = chat.peer(of: me) else { return }
        if let fresh = try? await api.presence(in: conversationId) { presence[peer.id] = fresh }
    }

    // MARK: Groups

    func createGroup(title: String, emoji: String?, members: [User]) async throws -> Conversation {
        guard let messenger else { throw APIError.signedOut }
        let chat = try await messenger.createGroup(title: title, avatarEmoji: emoji, members: members)
        await adopt(chat)
        await saveKeys()
        return chat
    }

    func renameGroup(_ id: String, title: String, emoji: String?) async throws {
        await adopt(try await api.updateGroup(id, title: title, avatarEmoji: emoji))
    }

    func addMembers(_ users: [User], to id: String) async throws {
        guard let messenger, let chat = conversation(id) else { return }
        await adopt(try await messenger.addMembers(users, to: chat))
        await saveKeys()
    }

    func removeMember(_ userId: String, from id: String) async throws {
        guard let messenger, let chat = conversation(id) else { return }
        try await messenger.removeMember(userId, from: chat)
        await adopt(try await api.conversation(id))
        await saveKeys()
    }

    func leaveGroup(_ id: String) async throws {
        guard let messenger, let chat = conversation(id) else { return }
        try await messenger.leave(chat)
        forget(conversationId: id)
    }

    private func forget(conversationId: String) {
        conversations.removeAll { $0.id == conversationId }
        threads[conversationId] = nil
        previews[conversationId] = nil
        pending.removeAll { $0.conversationId == conversationId }
        saveChats()
        savePending()
        Task {
            await storing?.value
            await sync.forget(conversationId)
            await messenger?.forget(conversationId: conversationId)
        }
    }

    // MARK: Contacts

    func refreshContacts() async {
        guard let people = try? await api.contacts() else { return }
        contacts = people
        await messenger?.learn(people.friends.map(\.user))
        await disk.save(people, as: "contacts.json")
        updateBadge()
    }

    /// By username or by PIN. Answers what happened, to tell the person.
    func addContact(username: String? = nil, pin: String? = nil) async throws -> APIClient.RequestResult {
        let result: APIClient.RequestResult
        if let pin { result = try await api.requestFriend(pin: pin) } else { result = try await api.requestFriend(username: username ?? "") }
        await refreshContacts()
        return result
    }

    func respond(to userId: String, accept: Bool) async {
        let before = contacts
        if let request = contacts.incoming.first(where: { $0.id == userId }) {
            contacts.incoming.removeAll { $0.id == userId }
            if accept {
                contacts.friends.append(Friend(user: request.user, since: Date()))
                contacts.friends.sort { $0.user.name.localizedCaseInsensitiveCompare($1.user.name) == .orderedAscending }
            }
            updateBadge()
        }
        do {
            _ = try await api.respond(to: userId, accept: accept)
            await refresh()
        } catch {
            contacts = before
            updateBadge()
            show(error)
        }
    }

    func cancelRequest(to userId: String) async {
        let before = contacts
        contacts.outgoing.removeAll { $0.id == userId }
        do {
            try await api.removeFriend(userId)
        } catch {
            contacts = before
            show(error)
        }
    }

    /// Takes the person out of the lists now. Their 1 to 1 chat stays, but nobody can write in it.
    private func dropLocally(_ userId: String) {
        contacts.friends.removeAll { $0.id == userId }
        contacts.incoming.removeAll { $0.id == userId }
        contacts.outgoing.removeAll { $0.id == userId }
        for index in conversations.indices where conversations[index].kind == .direct && conversations[index].member(userId) != nil {
            conversations[index].canSend = false
        }
        updateBadge()
    }

    func removeContact(_ userId: String) async {
        let (people, chats) = (contacts, conversations)
        dropLocally(userId)
        do {
            try await api.removeFriend(userId)
            await refresh()
        } catch {
            (contacts, conversations) = (people, chats)
            show(error)
        }
    }

    func setFavorite(_ userId: String, _ on: Bool) async {
        guard let index = contacts.friends.firstIndex(where: { $0.id == userId }) else { return }
        contacts.friends[index].favorite = on
        do {
            try await api.setFavorite(userId, on: on)
        } catch {
            if let again = contacts.friends.firstIndex(where: { $0.id == userId }) { contacts.friends[again].favorite = !on }
            show(error)
        }
    }

    @discardableResult
    func block(_ userId: String) async -> Bool {
        let (people, chats) = (contacts, conversations)
        dropLocally(userId)
        do {
            try await api.block(userId)
            Task { await refresh() }
            return true
        } catch {
            (contacts, conversations) = (people, chats)
            show(error)
            return false
        }
    }

    // MARK: Profile

    func updateProfile(_ patch: APIClient.ProfilePatch) async throws {
        let before = account
        if var shown = account {
            if let value = patch.username { shown.user.username = value }
            if let value = patch.displayName { shown.user.displayName = value }
            if let value = patch.bio { shown.user.bio = value }
            if let value = patch.accentColor { shown.user.accentColor = value }
            if let value = patch.showLastSeen { shown.showLastSeen = value }
            account = shown
        }
        do {
            await accept(try await api.updateProfile(patch))
        } catch {
            account = before
            throw error
        }
    }

    func setAvatar(_ jpeg: Data?) async throws {
        if let jpeg {
            await accept(try await api.setAvatar(jpeg: jpeg))
        } else {
            await accept(try await api.removeAvatar())
        }
    }

    func regeneratePin() async throws {
        await accept(try await api.regeneratePin())
    }

    // MARK: Sending

    private func savePending() {
        let snapshot = pending
        Task { await disk.save(snapshot, as: "outbox.json") }
    }

    func send(text: String, replyTo: String? = nil, in conversationId: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        enqueue(PendingMessage(conversationId: conversationId, kind: .text, text: trimmed, replyTo: replyTo))
    }

    /// Photos already reduced and re-encoded, so they carry no camera metadata.
    func send(photos: [PreparedPhoto], caption: String?, ephemeral: Bool, in conversationId: String) async {
        var files: [PendingMessage.File] = []
        for photo in photos {
            let name = "out.\(UUID().uuidString.lowercased())"
            await media.write(photo.jpeg, as: name)
            files.append(.init(name: name, mime: "image/jpeg", width: photo.width, height: photo.height))
        }
        let text = caption?.trimmingCharacters(in: .whitespacesAndNewlines)
        enqueue(PendingMessage(conversationId: conversationId, kind: .photo, text: text?.isEmpty == false ? text : nil, files: files, ephemeral: ephemeral))
    }

    func send(voice data: Data, durationMs: Int, waveform: [Int], in conversationId: String) async {
        let name = "out.\(UUID().uuidString.lowercased())"
        await media.write(data, as: name)
        enqueue(PendingMessage(conversationId: conversationId, kind: .voice, files: [.init(name: name, mime: "audio/mp4", durationMs: durationMs, waveform: waveform)]))
    }

    private func enqueue(_ message: PendingMessage) {
        pending.append(message)
        savePending()
        Task { await flush() }
    }

    func retry(_ clientId: String) {
        guard let index = pending.firstIndex(where: { $0.clientId == clientId }) else { return }
        pending[index].error = nil
        savePending()
        Task { await flush() }
    }

    func discard(_ clientId: String) {
        guard let index = pending.firstIndex(where: { $0.clientId == clientId }) else { return }
        let gone = pending.remove(at: index)
        savePending()
        Task { for file in gone.files { await media.remove(file.name) } }
    }

    /// Sends what is waiting, in order. One at a time, so that messages arrive as they were written.
    func flush() async {
        guard !flushing, let messenger else { return }
        flushing = true
        await registerDevice()
        // Leaving the app right after writing does not leave the message halfway.
        let extra = BackgroundTime()
        defer {
            flushing = false
            extra.end()
        }
        while let next = pending.first(where: { $0.error == nil }) {
            var known = conversation(next.conversationId)
            if known == nil {
                // Not in the list does not mean it is gone: only the server can say that.
                do {
                    let fetched = try await api.conversation(next.conversationId)
                    await adopt(fetched)
                    known = fetched
                } catch let error as APIError where error.status == 404 {
                    discard(next.clientId)
                    continue
                } catch {
                    flushLater()
                    break
                }
            }
            guard let chat = known else { break }
            do {
                var item = next
                var uploaded: [Payload.Media] = []
                for index in item.files.indices {
                    if let ready = item.files[index].uploaded {
                        uploaded.append(ready)
                        continue
                    }
                    let file = item.files[index]
                    guard let bytes = await media.read(file.name) else { throw APIError(status: 400, message: "El archivo ya no está en el teléfono.", code: "missing_file") }
                    let done = try await messenger.upload(bytes, mime: file.mime, width: file.width, height: file.height, durationMs: file.durationMs, waveform: file.waveform)
                    // The sender keeps the open copy under the real id: no need to download it back,
                    // nor to decode it again when the bubble changes from one id to the other.
                    // In a 1 to 1 chat it is also the only copy there will be once the other side has theirs.
                    await (chat.isGroup ? media : files).write(bytes, as: done.id)
                    Pictures.shared.copy(from: file.name, to: done.id)
                    item.files[index].uploaded = done
                    uploaded.append(done)
                    if let at = pending.firstIndex(where: { $0.clientId == item.clientId }) { pending[at] = item }
                    savePending()
                }
                let payload = Payload(kind: item.kind, text: item.text, replyTo: item.replyTo, media: uploaded.isEmpty ? nil : uploaded)
                let sent = try await messenger.send(payload, to: chat, clientId: item.clientId, ephemeral: item.ephemeral)
                if let changed = sent.conversation { upsert(changed) }
                place(sent.message, sealed: sent.sealed, mine: true)
                pending.removeAll { $0.clientId == item.clientId }
                savePending()
                for file in item.files { await media.remove(file.name) }
                await saveKeys()
            } catch {
                guard let index = pending.firstIndex(where: { $0.clientId == next.clientId }) else { continue }
                let problem = error as? APIError
                // Without connection it is not a failure: it keeps its clock and goes out by itself,
                // like the ones behind it, when the connection is back or a little later.
                if problem?.status == 0, problem?.code != "no_key" {
                    flushLater()
                    break
                }
                if problem?.code == "device_required" {
                    // The server did not know this device yet in this session: tell it and try again.
                    deviceRegistered = false
                    await registerDevice()
                    if deviceRegistered { continue }
                    flushLater()
                    break
                }
                pending[index].error = problem?.message ?? "No se pudo enviar."
                savePending()
            }
        }
    }

    private func flushLater() {
        laterFlush?.cancel()
        laterFlush = Task {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled, UIApplication.shared.applicationState == .active { await flush() }
        }
    }

    /// When the connection is back, what failed for lack of it goes out by itself.
    private func retryPending() {
        var any = false
        for index in pending.indices where pending[index].error != nil {
            pending[index].error = nil
            any = true
        }
        if any { savePending() }
        Task { await flush() }
    }

    /// Puts a message that the server has in its chat and in the list of chats.
    private func place(_ message: ChatMessage, sealed: SealedMessage, mine: Bool = false) {
        let id = message.conversationId
        guard !isGone(sealed) else { return }
        keep(sealed, mine: mine)
        if threads[id] != nil {
            if id == activeConversationId {
                withAnimation(.snappy(duration: 0.28)) { put(message, in: id) }
            } else {
                put(message, in: id)
            }
        }
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        let isLatest = (conversations[index].lastMessage?.seq ?? -1) <= sealed.seq
        if isLatest {
            conversations[index].lastMessage = sealed
            conversations[index].lastMessageAt = max(conversations[index].lastMessageAt ?? .distantPast, sealed.createdAt)
            previews[id] = message
        }
        saveChats()
    }

    /// Almost always the newest message or one already there: neither needs the whole list sorted again.
    private func put(_ message: ChatMessage, in id: String) {
        guard let messages = threads[id]?.messages else { return }
        if let index = messages.lastIndex(where: { $0.id == message.id }) {
            if messages[index] != message { threads[id]?.messages[index] = message }
        } else if (messages.last?.seq ?? -1) < message.seq {
            threads[id]?.messages.append(message)
        } else if threads[id]?.hasMore == true, message.seq < (messages.first?.seq ?? 0) {
            // Something changed in one further up than what is loaded: it comes out when scrolling there.
            return
        } else {
            threads[id]?.messages = merge(messages, with: [message])
        }
    }

    // MARK: Acting on messages

    /// Changes one message on screen now. Answers it as it was, to put back if the server refuses.
    private func change(_ message: ChatMessage, _ edit: (inout ChatMessage) -> Void) -> ChatMessage {
        var changed = message
        edit(&changed)
        show(changed)
        return message
    }

    private func show(_ message: ChatMessage) {
        let id = message.conversationId
        if let index = threads[id]?.messages.lastIndex(where: { $0.id == message.id }) {
            withAnimation(.snappy(duration: 0.22)) { threads[id]?.messages[index] = message }
        }
        if previews[id]?.id == message.id { previews[id] = message }
    }

    func react(_ emoji: String?, to message: ChatMessage) async {
        guard let messenger, let chat = conversation(message.conversationId) else { return }
        if chat.kind == .direct {
            await act { try await $0.react(emoji, to: message.id, in: chat) }
            return
        }
        let before = change(message) { shown in
            shown.reactions.removeAll { $0.userId == me }
            if let emoji { shown.reactions.append(.init(userId: me, emoji: emoji)) }
        }
        do {
            let sealed = try await messenger.react(emoji, to: message, in: chat)
            place(await messenger.open(sealed, in: chat), sealed: sealed)
        } catch {
            show(before)
            show(error)
        }
    }

    /// Whether the text of this message can still be changed: mine, in a 1 to 1 chat, sent less
    /// than fifteen minutes ago.
    func canEdit(_ message: ChatMessage, now: Date = Date()) -> Bool {
        guard message.senderId == me, message.delivery == .sent, case .text = message.body,
              let chat = conversation(message.conversationId), chat.kind == .direct, chat.canSend else { return false }
        return now.timeIntervalSince(message.createdAt) < DeviceQueue.editWindow
    }

    /// Changes the text of a message of mine. It can be undone for five seconds; then the other
    /// person gets the new text, sealed like a message.
    func edit(_ message: ChatMessage, text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != message.text, let chat = conversation(message.conversationId) else { return }
        guard canEdit(message) else {
            notice = "Ya pasó el tiempo para editar este mensaje."
            return
        }
        await act(undo: "Mensaje editado") { try await $0.edit(message.id, text: trimmed, in: chat) }
    }

    /// Deletes a message of mine for everyone.
    func unsend(_ message: ChatMessage) async {
        guard let messenger, let chat = conversation(message.conversationId) else { return }
        if chat.kind == .direct {
            // If the other person had read it, its place stays saying it was deleted; if not, nothing does.
            await act(undo: "Mensaje eliminado") { try await $0.deleteForBoth(message.id, in: chat) }
            return
        }
        let before = change(message) { shown in
            shown.body = .unsent
            shown.reactions = []
        }
        do {
            let sealed = try await api.unsend(message.id)
            place(await messenger.open(sealed, in: chat), sealed: sealed)
        } catch {
            show(before)
            show(error)
        }
    }

    /// Takes a message out of this account's view only.
    func hide(_ message: ChatMessage) async {
        let id = message.conversationId
        if let chat = conversation(id), chat.kind == .direct {
            await act(undo: "Eliminado para ti") { try await $0.deleteForMe([message.id], in: chat) }
            return
        }
        let preview = previews[id]
        hiding.insert(message.id)
        withAnimation(.snappy(duration: 0.22)) { threads[id]?.messages.removeAll { $0.id == message.id } }
        if preview?.id == message.id { previews[id] = threads[id]?.messages.last }
        do {
            try await api.hide(messageIds: [message.id])
            await storing?.value
            await store.remove(ids: [message.id])
            if preview?.id == message.id, let fresh = try? await api.conversation(id) { await adopt(fresh) }
        } catch {
            hiding.remove(message.id)
            put(message, in: id)
            if preview?.id == message.id { previews[id] = preview }
            show(error)
        }
    }

    /// A disappearing message was seen: it goes away for everyone.
    func expire(_ message: ChatMessage) async {
        guard let messenger, let chat = conversation(message.conversationId), message.ephemeral, message.senderId != me else { return }
        if chat.kind == .direct {
            await act { try await $0.expire(message.id, in: chat) }
            return
        }
        if let sealed = try? await api.expire(message.id) {
            place(await messenger.open(sealed, in: chat), sealed: sealed)
        }
    }

    /// `files`: the photos or the voice note of the message, only if the person agreed to share them.
    func report(_ target: ReportTarget, reason: ReportReason, details: String, files: [Payload.Media] = []) async -> Bool {
        var missing = 0
        let sent = await attempt {
            let id = try await api.report(target, reason: reason, details: details.isEmpty ? nil : details)
            for item in files where reason.allowsFiles {
                // The report is already in: a file that does not make it must not undo it.
                guard let bytes = await file(item), (try? await api.attach(bytes, mime: item.mime, toReport: id)) != nil else {
                    missing += 1
                    continue
                }
            }
        }
        if sent {
            notice = missing == 0 ? "Denuncia enviada. Gracias por avisar." : "Denuncia enviada, pero no pudimos adjuntar todos los archivos."
        }
        return sent
    }

    // MARK: Files

    /// A photo or a voice note, open. From this phone's sealed cache when it has been seen before.
    func file(_ item: Payload.Media) async -> Data? {
        if let kept = await files.read(item.id) { return kept }
        if let cached = await media.read(item.id) { return cached }
        guard !item.key.isEmpty, let messenger, let bytes = try? await messenger.download(item) else { return nil }
        await media.write(bytes, as: item.id)
        return bytes
    }

    func avatar(_ id: String) async -> Data? {
        let name = "avatar.\(id)"
        if let cached = await media.read(name) { return cached }
        guard let bytes = try? await api.download(mediaId: id) else { return nil }
        await media.write(bytes, as: name)
        return bytes
    }

    // MARK: Live

    private func startSocket() {
        guard socket == nil else { return }
        let api = api
        let socket = LiveSocket(request: { api.liveRequest() })
        self.socket = socket
        socketTask = Task { [weak self] in
            let signals = await socket.signals()
            await socket.start()
            for await signal in signals {
                await self?.handle(signal)
            }
        }
    }

    /// The app came back to the front or went away.
    func setActive(_ active: Bool) async {
        isActive = active
        guard phase == .ready, let socket else { return }
        watchConnection()
        if active {
            await socket.start()
            // What could not go out for lack of connection gets another try now, not at the next tap.
            retryPending()
            await refresh()
            if let activeConversationId { markRead(activeConversationId) }
        } else {
            await socket.stop()
        }
    }

    /// Coming back always finds the connection closed, because iOS closes it. It opens again in a
    /// moment, so it only counts as being offline when that takes too long with the app in front.
    private func watchConnection() {
        connectionWatch?.cancel()
        guard !connected, isActive else {
            offline = false
            return
        }
        connectionWatch = Task {
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled, !connected, isActive { offline = true }
        }
    }

    private func handle(_ signal: LiveSocket.Signal) async {
        switch signal {
        case .connected:
            connected = true
            watchConnection()
            retryPending()
            Task {
                await drainQueue()
                await sendActions()
            }
        case .disconnected:
            connected = false
            watchConnection()
        case .resync:
            await refresh()
        case .event(let event):
            await handle(event)
        }
    }

    private func handle(_ event: LiveEvent) async {
        switch event {
        case .message(let sealed):
            await receive(sealed)
        case .item(let item):
            // Only a call: the queue is what gives things whole and in order.
            if let queue, await queue.isNews(item) { await drainQueue() }
        case .conversation(let chat):
            await adopt(chat)
            await saveKeys()
        case .conversationGone(let id):
            if let chat = conversation(id), chat.kind == .direct, await store.count(in: id) > 0 {
                // The other account is gone. What was said stays to be read; nothing more can be written.
                closed.insert(id)
                _ = change(id) { $0.canSend = false }
                saveChats()
            } else {
                forget(conversationId: id)
            }
        case .receipt(let conversationId, let userId, let delivered, let read):
            guard let index = conversations.firstIndex(where: { $0.id == conversationId }),
                  let member = conversations[index].members.firstIndex(where: { $0.id == userId }) else { return }
            conversations[index].members[member].lastDeliveredAt = delivered
            conversations[index].members[member].lastReadAt = read
            if conversations[index].kind == .direct {
                // Read on another device of mine: the count is worked out again from what is here.
                if userId == me { await summarize(conversationId) }
                updateBadge()
                return
            }
            let last = conversations[index].lastMessage?.createdAt ?? .distantPast
            if userId == me, let read, read >= last, conversationId != activeConversationId {
                // Read on another device of mine. The date has to reach the last message: this also
                // comes for a plain "it arrived", with the date of the last time I did read.
                conversations[index].unread = 0
                updateBadge()
            }
        case .typing(let conversationId, let userId):
            typing[conversationId, default: [:]][userId] = Date().addingTimeInterval(5)
            // Nothing else redraws the screen when the five seconds are over.
            Task {
                try? await Task.sleep(for: .seconds(5.1))
                if let until = typing[conversationId]?[userId], until <= Date() { typing[conversationId]?[userId] = nil }
            }
        case .presence(let userId, let online, let lastSeenAt):
            presence[userId] = Presence(online: online, lastSeenAt: lastSeenAt)
        case .user(let user):
            await messenger?.learn([user])
            if let index = contacts.friends.firstIndex(where: { $0.id == user.id }) { contacts.friends[index].user = user }
            for chat in conversations.indices {
                if let member = conversations[chat].members.firstIndex(where: { $0.id == user.id }) { conversations[chat].members[member].user = user }
            }
            await noteKeyChanges()
            await saveKeys()
        case .friendRequest, .friendAccepted, .friendRemoved, .userGone:
            await refresh()
        case .unknown:
            break
        }
    }

    private func receive(_ sealed: SealedMessage) async {
        guard let messenger, !isGone(sealed) else { return }
        var chat = conversation(sealed.conversationId)
        if chat == nil, let fetched = try? await api.conversation(sealed.conversationId) {
            await adopt(fetched)
            chat = fetched
        }
        // A 1 to 1 message never comes this way: it comes through the queue, and only from there.
        guard let chat, chat.isGroup else { return }
        let known = threads[chat.id]?.messages.contains { $0.id == sealed.id } ?? false
        let isNew = !known && (chat.lastMessage?.seq ?? -1) < sealed.seq
        let message = await messenger.open(sealed, in: chat)
        place(message, sealed: sealed)
        pending.removeAll { $0.clientId == message.clientId }
        typing[chat.id]?[message.senderId] = nil
        guard isNew, message.senderId != me else { return }
        if case .voice(let item) = message.body { Transcripts.shared.consider(item, in: chat.id, session: self) }
        if activeConversationId == chat.id, UIApplication.shared.applicationState == .active {
            Task { try? await api.mark(chat.id, read: true) }
        } else {
            if let index = conversations.firstIndex(where: { $0.id == chat.id }) { conversations[index].unread += 1 }
            updateBadge()
            Task { try? await api.mark(chat.id, read: false) }
        }
        await saveKeys()
    }

    // MARK: Notices from Apple

    func registerPush(token: String) async {
        pushToken = token
        #if DEBUG
        let sandbox = true
        #else
        let sandbox = false
        #endif
        try? await api.registerPush(token: token, sandbox: sandbox)
    }
}

/// A few more seconds from iOS to finish sending when the app is left.
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "send") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
