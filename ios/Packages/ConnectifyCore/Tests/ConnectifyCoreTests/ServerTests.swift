import XCTest
@testable import ConnectifyCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The whole path against a real server: sign in, become contacts, and talk with messages only the
/// phones can read. It needs the development server of this repository:
///
///     cd server && npm run dev
///     CONNECTIFY_TEST_URL=http://127.0.0.1:8787 swift test
///
/// Without that variable these tests are skipped.
final class ServerTests: XCTestCase {
    struct Phone {
        var api: APIClient
        var account: Account
        var messenger: Messenger
        var identity: E2E.Identity
        var subject: String
        var store: MessageStore
        var queue: DeviceQueue
        var files = Files()
        var user: User { account.user }
        var id: String { account.id }

        /// Receives what waits for this device, as the app does: saves it, keeps its files, confirms it.
        @discardableResult
        func receive() async throws -> ChatSync.Changes {
            let api = api, messenger = messenger, files = files
            return try await queue.drain(
                lookup: { try? await api.conversation($0) },
                keep: { message in
                    for file in message.files {
                        guard let bytes = try? await messenger.download(file) else { return false }
                        await files.save(bytes, as: file.id)
                    }
                    return true
                }
            )
        }

        /// The chat as this phone shows it, oldest first.
        func thread(_ chat: Conversation) async throws -> [ChatMessage] {
            let fresh = try await api.conversation(chat.id)
            return await messenger.open(await store.page(in: chat.id), in: fresh)
        }
    }

    /// The files a phone keeps.
    actor Files {
        var saved: [String: Data] = [:]
        func save(_ bytes: Data, as id: String) { saved[id] = bytes }
        func bytes(_ id: String) -> Data? { saved[id] }
    }

    static let run = UUID().uuidString.prefix(6).lowercased()

    func base() throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment["CONNECTIFY_TEST_URL"], let url = URL(string: raw) else {
            throw XCTSkip("CONNECTIFY_TEST_URL is not set")
        }
        return url
    }

    /// A new account on its own "phone": its own session and its own private key.
    func phone(_ name: String) async throws -> Phone {
        let api = APIClient(baseURL: try base(), sessions: SessionStore(secrets: MemorySecretStore()))
        let subject = "\(name)-\(Self.run)-\(UUID().uuidString)"
        let opened = try await api.signInForDevelopment(subject: subject)
        XCTAssertTrue(opened.isNew)
        XCTAssertFalse(opened.user.onboarded)
        let identity = E2E.Identity()
        let username = "\(name)_\(UUID().uuidString.prefix(8).lowercased())"
        let account = try await api.onboard(username: username, birthDate: "1995-04-12", displayName: name.capitalized, publicKey: identity.publicKey)
        XCTAssertTrue(account.onboarded)
        XCTAssertTrue(Rules.isPin(account.pin ?? ""), "PIN: \(account.pin ?? "nil")")
        return try await device(api: api, account: account, identity: identity, subject: subject)
    }

    private func device(api: APIClient, account: Account, identity: E2E.Identity, subject: String) async throws -> Phone {
        try await api.registerDevice(id: UUID().uuidString.lowercased(), name: "iPhone de pruebas")
        let messenger = Messenger(api: api, account: account, identity: identity)
        let store = MessageStore(file: nil, key: E2E.newGroupKey())
        return Phone(
            api: api, account: account, messenger: messenger, identity: identity, subject: subject, store: store,
            queue: DeviceQueue(api: api, store: store, messenger: messenger, myId: account.id)
        )
    }

    /// Another device of the same person: the same account and key (it comes from iCloud), nothing else.
    func tablet(of phone: Phone) async throws -> Phone {
        let api = APIClient(baseURL: try base(), sessions: SessionStore(secrets: MemorySecretStore()))
        let opened = try await api.signInForDevelopment(subject: phone.subject)
        XCTAssertFalse(opened.isNew)
        return try await device(api: api, account: try await api.me(), identity: phone.identity, subject: phone.subject)
    }

    /// Sends and keeps the copy, as the app does.
    @discardableResult
    func say(_ phone: Phone, _ payload: Payload, in chat: Conversation, ephemeral: Bool = false) async throws -> ChatMessage {
        let sent = try await phone.messenger.send(payload, to: chat, clientId: UUID().uuidString, ephemeral: ephemeral)
        await phone.queue.sent(sent.sealed, in: chat)
        return sent.message
    }

    func befriend(_ a: Phone, _ b: Phone) async throws {
        let sent = try await a.api.requestFriend(pin: try XCTUnwrap(b.account.pin))
        XCTAssertEqual(sent.status, "sent")
        let accepted = try await b.api.respond(to: a.account.id, accept: true)
        XCTAssertEqual(accepted.status, "friends")
    }

    func refused(_ code: String, _ work: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("expected \(code)", file: file, line: line)
        } catch let error as APIError {
            XCTAssertEqual(error.code, code, error.message, file: file, line: line)
        } catch {
            XCTFail("\(error)", file: file, line: line)
        }
    }

    func testOnboardingRules() async throws {
        let api = APIClient(baseURL: try base(), sessions: SessionStore(secrets: MemorySecretStore()))
        _ = try await api.signInForDevelopment(subject: "rules-\(UUID().uuidString)")
        let key = E2E.Identity().publicKey
        let free = try await api.usernameFree("admin")
        XCTAssertEqual(free, .init(free: false, reason: "not_allowed"))
        await refused("too_young") { _ = try await api.onboard(username: "peque_\(Self.run)", birthDate: Rules.dayString(Date().addingTimeInterval(-12 * 365 * 86_400)), displayName: "", publicKey: key) }
        await refused("invalid_birth_date") { _ = try await api.onboard(username: "peque_\(Self.run)", birthDate: "2000-02-31", displayName: "", publicKey: key) }
        await refused("username_format") { _ = try await api.onboard(username: "No Vale", birthDate: "2000-02-01", displayName: "", publicKey: key) }
        await refused("onboarding_required") { _ = try await api.contacts() }
        let config = try await api.config()
        XCTAssertEqual(config.minAge, Rules.minAge)
    }

    func testDirectChatEndToEnd() async throws {
        let ana = try await phone("ana")
        let beto = try await phone("beto")
        try await befriend(ana, beto)
        let contacts = try await ana.api.contacts()
        XCTAssertEqual(contacts.friends.map(\.id), [beto.id])

        let chatOfAna = try await ana.api.openDirect(with: beto.id)
        let clientId = UUID().uuidString
        let sent = try await ana.messenger.send(.text("Hola Beto, ¿nos vemos a las 8? 🌮"), to: chatOfAna, clientId: clientId)
        await ana.queue.sent(sent.sealed, in: chatOfAna)
        XCTAssertEqual(sent.message.body, .text("Hola Beto, ¿nos vemos a las 8? 🌮"))
        XCTAssertEqual(sent.message.clientId, clientId.lowercased())
        XCTAssertFalse(try XCTUnwrap(sent.sealed.ciphertext).contains("Hola"))
        // Sent twice, after a lost answer: still one message.
        let again = try await ana.messenger.send(.text("Hola Beto, ¿nos vemos a las 8? 🌮"), to: chatOfAna, clientId: clientId)
        XCTAssertEqual(again.sealed.id, sent.sealed.id)

        // The server keeps none of it: no history to ask for, no last message, no count.
        var chatOfBeto = try await beto.api.conversation(chatOfAna.id)
        XCTAssertNil(chatOfBeto.lastMessage)
        let history = try await beto.api.messages(in: chatOfBeto.id)
        XCTAssertTrue(history.messages.isEmpty)
        XCTAssertEqual(chatOfBeto.name(for: beto.id), "Ana")

        // It waits in the queue of Beto's phone until the phone has it.
        let arrived = try await beto.receive()
        XCTAssertEqual(arrived.messages.map(\.id), [sent.sealed.id])
        let waiting = try await beto.api.queue()
        XCTAssertTrue(waiting.items.isEmpty, "confirmed: the server forgot it")
        var summary = await beto.queue.summary(of: chatOfBeto)
        XCTAssertEqual(summary.unread, 1)
        let preview = await beto.messenger.open(try XCTUnwrap(summary.last), in: chatOfBeto)
        XCTAssertEqual(preview.preview, "Hola Beto, ¿nos vemos a las 8? 🌮")

        // A reply with a reaction on the first one.
        let reaction = try await beto.queue.react("👍", to: sent.sealed.id, in: chatOfBeto)
        try await beto.queue.send(reaction.action)
        let reply = try await say(beto, .text("Va", replyTo: sent.sealed.id), in: chatOfBeto)
        try await beto.api.mark(chatOfBeto.id, read: true, through: sent.sealed.createdAt)
        chatOfBeto = try await beto.api.conversation(chatOfBeto.id)
        summary = await beto.queue.summary(of: chatOfBeto)
        XCTAssertEqual(summary.unread, 0)

        try await ana.receive()
        let fresh = try await ana.api.conversation(chatOfAna.id)
        XCTAssertNotNil(fresh.peer(of: ana.id)?.lastReadAt)
        var opened = try await ana.thread(fresh)
        XCTAssertEqual(opened.map(\.body), [.text("Hola Beto, ¿nos vemos a las 8? 🌮"), .text("Va")])
        XCTAssertEqual(opened[1].replyTo, sent.sealed.id)
        XCTAssertEqual(opened[0].reactions, [.init(userId: beto.id, emoji: "👍")])

        // Somebody who is not in the chat can do nothing to it.
        let carla = try await phone("carla")
        await refused("not_found") { _ = try await carla.api.messages(in: fresh.id) }
        await refused("not_found") { try await carla.api.act(.expire, in: fresh.id, clientId: UUID().uuidString.lowercased(), messageId: reply.id) }

        // Ana edits her message: the new text reaches Beto sealed like a message.
        let edit = try await ana.queue.edit(sent.sealed.id, text: "Hola Beto, ¿nos vemos a las 9? 🌮", in: fresh)
        try await ana.queue.send(edit.action)
        opened = try await ana.thread(fresh)
        XCTAssertEqual(opened[0].body, .text("Hola Beto, ¿nos vemos a las 9? 🌮"))
        XCTAssertNotNil(opened[0].editedAt)
        try await beto.receive()
        var forBeto = try await beto.thread(chatOfBeto)
        XCTAssertEqual(forBeto[0].body, .text("Hola Beto, ¿nos vemos a las 9? 🌮"))
        XCTAssertNotNil(forBeto[0].editedAt)
        XCTAssertEqual(forBeto[0].reactions, [.init(userId: beto.id, emoji: "👍")], "the edit keeps the reactions")
        // Beto cannot edit what Ana wrote, here or on the server.
        do {
            _ = try await beto.queue.edit(sent.sealed.id, text: "No dije eso", in: chatOfBeto)
            XCTFail("It had to refuse")
        } catch {}

        // Deleted for both after Beto read it: its place stays, saying so.
        let read = try await ana.queue.deleteForBoth(sent.sealed.id, in: fresh)
        try await ana.queue.send(read.action)
        try await beto.receive()
        forBeto = try await beto.thread(chatOfBeto)
        XCTAssertEqual(forBeto.map(\.body), [.unsent, .text("Va")])
        opened = try await ana.thread(fresh)
        XCTAssertEqual(opened.map(\.body), [.unsent, .text("Va")])

        // Deleted for both before Beto read it: nothing is left, on either side.
        let unread = try await say(ana, .text("Mejor no"), in: fresh)
        try await beto.receive()
        let gone = try await ana.queue.deleteForBoth(unread.id, in: try await ana.api.conversation(fresh.id))
        XCTAssertEqual(gone.changes.removed, [unread.id])
        try await ana.queue.send(gone.action)
        try await beto.receive()
        forBeto = try await beto.thread(chatOfBeto)
        XCTAssertEqual(forBeto.map(\.body), [.unsent, .text("Va")])

        // Deleted before it even arrived: it never does.
        let never = try await say(ana, .text("Ups"), in: fresh)
        let taken = try await ana.queue.deleteForBoth(never.id, in: try await ana.api.conversation(fresh.id))
        try await ana.queue.send(taken.action)
        let late = try await beto.receive()
        XCTAssertTrue(late.messages.isEmpty)
        let count = await beto.store.count(in: fresh.id)
        XCTAssertEqual(count, 2)
    }

    func testUndoingPutsTheMessageBack() async throws {
        let ana = try await phone("ana")
        let beto = try await phone("beto")
        try await befriend(ana, beto)
        let chat = try await ana.api.openDirect(with: beto.id)
        let one = try await say(ana, .text("uno"), in: chat)
        let two = try await say(ana, .text("dos"), in: chat)
        try await beto.receive()

        // Nothing leaves the phone until the five seconds pass: undone before, Beto never hears of it.
        let edit = try await ana.queue.edit(one.id, text: "otro", in: chat)
        var thread = try await ana.thread(chat)
        XCTAssertEqual(thread.map(\.body), [.text("otro"), .text("dos")])
        _ = await ana.queue.undo(edit.action)
        let delete = try await ana.queue.deleteForBoth(two.id, in: chat)
        thread = try await ana.thread(chat)
        XCTAssertEqual(thread.map(\.body), [.text("uno")])
        _ = await ana.queue.undo(delete.action)
        let hide = try await ana.queue.deleteForMe([one.id, two.id], in: chat)
        var count = await ana.store.count(in: chat.id)
        XCTAssertEqual(count, 0)
        _ = await ana.queue.undo(hide.action)
        thread = try await ana.thread(chat)
        XCTAssertEqual(thread.map(\.body), [.text("uno"), .text("dos")])
        XCTAssertNil(thread[0].editedAt)
        let heard = try await beto.receive()
        XCTAssertTrue(heard.isEmpty)

        // Refused by the server (Beto is no longer a contact): the edit is taken back.
        try await beto.api.removeFriend(ana.id)
        let refusedEdit = try await ana.queue.edit(one.id, text: "tarde", in: chat)
        await refused("cannot_send") { try await ana.queue.send(refusedEdit.action) }
        _ = await ana.queue.undo(refusedEdit.action)
        thread = try await ana.thread(chat)
        XCTAssertEqual(thread.map(\.body), [.text("uno"), .text("dos")])
        count = await ana.store.count(in: chat.id)
        XCTAssertEqual(count, 2)
    }

    func testEveryDeviceOfAPersonHasTheChat() async throws {
        let ana = try await phone("ana")
        let beto = try await phone("beto")
        try await befriend(ana, beto)
        let chat = try await ana.api.openDirect(with: beto.id)
        let before = try await say(ana, .text("antes de la tablet"), in: chat)
        try await beto.receive()

        // A device that signs in later starts empty: what was said before is only on the others.
        let tablet = try await tablet(of: beto)
        try await tablet.receive()
        var count = await tablet.store.count(in: chat.id)
        XCTAssertEqual(count, 0)

        let one = try await say(ana, .text("uno"), in: chat)
        let two = try await say(ana, .text("dos"), in: chat)
        let mine = try await say(beto, .text("desde el teléfono"), in: chat)
        try await beto.receive()
        try await tablet.receive()
        var onTablet = try await tablet.thread(chat)
        XCTAssertEqual(onTablet.map(\.body), [.text("uno"), .text("dos"), .text("desde el teléfono")], "also what the same person wrote on the other device")

        // Deleted for me on the phone: gone on the tablet too, and Ana is not told.
        let hide = try await beto.queue.deleteForMe([one.id, before.id], in: chat)
        try await beto.queue.send(hide.action)
        let waiting = try await tablet.api.queue()
        XCTAssertEqual(waiting.items.map(\.kind), [.hide])
        XCTAssertNil(waiting.items[0].messageId, "which messages, the server is not told")
        try await tablet.receive()
        onTablet = try await tablet.thread(chat)
        XCTAssertEqual(onTablet.map(\.body), [.text("dos"), .text("desde el teléfono")])
        let heard = try await ana.receive()
        XCTAssertFalse(heard.removed.contains(one.id))
        count = await ana.store.count(in: chat.id)
        XCTAssertEqual(count, 4)

        // The chat emptied on the tablet empties on the phone, up to what the tablet had.
        let later = try await say(ana, .text("llega después"), in: chat)
        let prepared = try await tablet.queue.emptying(chat)
        let emptying = try XCTUnwrap(prepared)
        try await beto.receive()
        let settled = await tablet.queue.settle(emptying, in: chat)
        XCTAssertNotNil(settled.changes.cleared[chat.id])
        try await tablet.queue.send(settled.action)
        try await tablet.receive()
        onTablet = try await tablet.thread(chat)
        XCTAssertEqual(onTablet.map(\.id), [later.id], "what the tablet had not seen stays")
        try await beto.receive()
        let onPhone = try await beto.thread(chat)
        XCTAssertEqual(onPhone.map(\.id), [later.id])
        _ = mine
        _ = two
    }

    func testFilesAreSealedBeforeTheyLeave() async throws {
        let ana = try await phone("ana")
        let beto = try await phone("beto")
        try await befriend(ana, beto)
        let chat = try await ana.api.openDirect(with: beto.account.id)
        let photo = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let media = try await ana.messenger.upload(photo, mime: "image/jpeg", width: 1200, height: 900)
        let stored = try await ana.api.download(mediaId: media.id)
        XCTAssertNotEqual(stored, photo)
        XCTAssertEqual(stored.count, photo.count + 29)
        let sent = try await say(ana, Payload(kind: .photo, text: "Mira", media: [media]), in: chat, ephemeral: true)

        // The phone saves the file before it confirms the message: after that the server deletes it.
        try await beto.receive()
        let chatOfBeto = try await beto.api.conversation(chat.id)
        let received = try await beto.thread(chatOfBeto)
        let message = try XCTUnwrap(received.first)
        guard case .photos(let items, let caption) = message.body else { return XCTFail("\(message.body)") }
        XCTAssertEqual(caption, "Mira")
        XCTAssertEqual(items.first?.width, 1200)
        let kept = await beto.files.bytes(media.id)
        XCTAssertEqual(kept, photo)
        await refused("not_found") { _ = try await beto.api.download(mediaId: media.id) }
        await refused("not_found") { _ = try await ana.api.download(mediaId: media.id) }

        // A disappearing photo: once seen it goes from both phones.
        let seen = try await beto.queue.expire(message.id, in: chatOfBeto)
        XCTAssertEqual(seen.action.files, [media.id])
        try await beto.queue.send(seen.action)
        try await ana.receive()
        let forAna = try await ana.thread(chat)
        XCTAssertEqual(forAna.map(\.body), [.expired])
        let forBeto = try await beto.thread(chatOfBeto)
        XCTAssertEqual(forBeto.map(\.body), [.expired])
        // Whoever sent it cannot make it go.
        do {
            _ = try await ana.queue.expire(sent.id, in: chat)
            XCTFail("It had to refuse")
        } catch {}
    }

    func testAKeyChangeKeepsOldMessagesReadable() async throws {
        let ana = try await phone("ana")
        var beto = try await phone("beto")
        try await befriend(ana, beto)
        var chat = try await ana.api.openDirect(with: beto.account.id)
        try await say(ana, .text("antes"), in: chat)

        // Beto gets a new phone without his keychain: a new key.
        let fresh = E2E.Identity()
        beto.account = try await beto.api.setPublicKey(fresh.publicKey)
        beto.identity = fresh
        beto.messenger = Messenger(api: beto.api, account: beto.account, identity: fresh)
        beto.queue = DeviceQueue(api: beto.api, store: beto.store, messenger: beto.messenger, myId: beto.id)

        chat = try await ana.api.conversation(chat.id)
        try await say(ana, .text("después"), in: chat)
        var changed = await ana.messenger.takeKeyChanges()
        XCTAssertEqual(changed, [beto.account.id], "Ana is told that Beto's key changed")
        changed = await ana.messenger.takeKeyChanges()
        XCTAssertEqual(changed, [], "once")

        let forAna = try await ana.thread(chat)
        XCTAssertEqual(forAna.map(\.body), [.text("antes"), .text("después")], "Ana still reads what she sent to the old key")
        try await beto.receive()
        let forBeto = try await beto.thread(chat)
        XCTAssertEqual(forBeto.map(\.body), [.locked, .text("después")], "Beto lost the old key and with it the old message")
    }

    func testGroupKeysFollowTheMembers() async throws {
        var ana = try await phone("ana")
        let beto = try await phone("beto")
        let carla = try await phone("carla")
        let dani = try await phone("dani")
        try await befriend(ana, beto)
        try await befriend(ana, carla)
        try await befriend(ana, dani)

        var group = try await ana.messenger.createGroup(title: "Asado del sábado", avatarEmoji: "🔥", members: [beto.user, carla.user])
        XCTAssertEqual(group.epoch, 1)
        XCTAssertEqual(Set(group.members.map(\.id)), [ana.account.id, beto.account.id, carla.account.id])
        _ = try await ana.messenger.send(.text("¿Quién lleva el carbón?"), to: group, clientId: UUID().uuidString)

        func read(_ phone: Phone) async throws -> [ChatMessage.Body] {
            let chat = try await phone.api.conversation(group.id)
            return await phone.messenger.open(try await phone.api.messages(in: group.id).messages, in: chat).map(\.body)
        }
        var bodies = try await read(beto)
        XCTAssertEqual(bodies, [.text("¿Quién lleva el carbón?")])
        bodies = try await read(carla)
        XCTAssertEqual(bodies, [.text("¿Quién lleva el carbón?")])

        // Dani joins: a new key, and nothing from before.
        group = try await ana.messenger.addMembers([dani.user], to: group)
        XCTAssertEqual(group.epoch, 2)
        _ = try await ana.messenger.send(.text("Bienvenido, Dani"), to: group, clientId: UUID().uuidString)
        bodies = try await read(dani)
        XCTAssertEqual(bodies, [.text("Bienvenido, Dani")])
        bodies = try await read(beto)
        XCTAssertEqual(bodies, [.text("Bienvenido, Dani"), .text("¿Quién lleva el carbón?")])

        // Beto leaves. The next one who writes makes the key Beto never gets.
        try await beto.messenger.leave(try await beto.api.conversation(group.id))
        let stale = group
        let sent = try await carla.messenger.send(.text("Yo llevo la ensalada"), to: try await carla.api.conversation(group.id), clientId: UUID().uuidString)
        XCTAssertEqual(sent.conversation?.epoch, 3)
        XCTAssertEqual(sent.conversation?.needsRotation, false)
        await refused("not_found") { _ = try await beto.api.messages(in: group.id) }
        let keysOfBeto = try? await beto.api.groupKeys(group.id)
        XCTAssertNil(keysOfBeto)

        // Ana still has the old state on screen: sending notices and uses the new key.
        let late = try await ana.messenger.send(.text("Perfecto"), to: stale, clientId: UUID().uuidString)
        XCTAssertEqual(late.conversation?.epoch, 3)
        bodies = try await read(dani)
        XCTAssertEqual(bodies, [.text("Perfecto"), .text("Yo llevo la ensalada"), .text("Bienvenido, Dani")])

        // The owner removes Carla with a new key in the same step.
        group = try await ana.api.conversation(group.id)
        try await ana.messenger.removeMember(carla.account.id, from: group)
        group = try await ana.api.conversation(group.id)
        XCTAssertEqual(group.epoch, 4)
        XCTAssertFalse(group.needsRotation)
        _ = try await dani.messenger.send(.text("Quedamos dos"), to: try await dani.api.conversation(group.id), clientId: UUID().uuidString)
        bodies = try await read(ana)
        XCTAssertEqual(bodies.first, .text("Quedamos dos"))
        XCTAssertEqual(bodies.count, 5)

        // A phone that starts again with only what it saved opens the same history.
        let memory = await ana.messenger.snapshot()
        let saved = try JSONCoding.decoder.decode(Messenger.Memory.self, from: JSONCoding.encoder.encode(memory))
        XCTAssertEqual(saved, memory)
        ana.messenger = Messenger(api: ana.api, account: ana.account, identity: ana.identity, memory: saved)
        let again = try await read(ana)
        XCTAssertEqual(again, bodies)
    }

    func testBlockReportAndDelete() async throws {
        let ana = try await phone("ana")
        let beto = try await phone("beto")
        try await befriend(ana, beto)
        let chat = try await ana.api.openDirect(with: beto.account.id)
        let sent = try await beto.messenger.send(.text("mensaje molesto"), to: try await beto.api.conversation(chat.id), clientId: UUID().uuidString)

        try await ana.api.report(.message(id: sent.sealed.id, conversationId: chat.id, text: "mensaje molesto"), reason: .harassment, details: "No para")
        try await ana.api.report(.user(id: beto.account.id), reason: .spam, details: nil)
        let jpeg = Data([0xff, 0xd8, 0xff, 0xda, 0x00, 0x02, 1, 2, 3, 0xff, 0xd9])
        let shared = try await ana.api.report(.message(id: sent.sealed.id, conversationId: chat.id, text: "mensaje molesto"), reason: .harassment, details: nil)
        try await ana.api.attach(jpeg, mime: "image/jpeg", toReport: shared)
        let minor = try await ana.api.report(.message(id: sent.sealed.id, conversationId: chat.id, text: nil), reason: .minor, details: nil)
        await refused("forbidden") { try await ana.api.attach(jpeg, mime: "image/jpeg", toReport: minor) }
        try await ana.api.block(beto.account.id)
        let blocked = try await ana.api.blocked()
        XCTAssertEqual(blocked.map(\.id), [beto.account.id])
        let contacts = try await ana.api.contacts()
        XCTAssertTrue(contacts.friends.isEmpty)
        await refused("cannot_send") { _ = try await beto.messenger.send(.text("¿hola?"), to: try await beto.api.conversation(chat.id), clientId: UUID().uuidString) }
        await refused("not_found") { _ = try await beto.api.requestFriend(username: ana.user.username) }
        try await ana.api.unblock(beto.account.id)

        try await ana.api.deleteAccount()
        XCTAssertFalse(ana.api.isSignedIn)
        await refused("unauthorized") { _ = try await ana.api.me() }
        await refused("not_found") { _ = try await beto.api.requestFriend(username: ana.user.username) }
    }

    /// A new iPhone with the key from iCloud and nothing else: whoever made the group key is gone.
    func testANewPhoneReadsAGroupAfterItsKeyMakerLeft() async throws {
        let ana = try await phone("ana")
        let beto = try await phone("beto")
        let carla = try await phone("carla")
        try await befriend(ana, beto)
        try await befriend(ana, carla)
        let group = try await ana.messenger.createGroup(title: "Mudanza", avatarEmoji: nil, members: [beto.user, carla.user])
        _ = try await beto.messenger.send(.text("Llevo cajas"), to: try await beto.api.conversation(group.id), clientId: UUID().uuidString)
        try await ana.api.deleteAccount()

        let fresh = Messenger(api: carla.api, account: carla.account, identity: carla.identity)
        let chat = try await carla.api.conversation(group.id)
        let read = await fresh.open(try await carla.api.messages(in: group.id).messages, in: chat)
        XCTAssertEqual(read.map(\.body), [.text("Llevo cajas")])
        // That key is only for reading: even if the group were not marked, writing makes a new one.
        let memory = await fresh.snapshot()
        XCTAssertEqual(memory.readOnly?[group.id], [1])
        var unmarked = chat
        unmarked.needsRotation = false
        let sent = try await fresh.send(.text("Yo la furgoneta"), to: unmarked, clientId: UUID().uuidString)
        XCTAssertEqual(sent.sealed.epoch, 2)
        XCTAssertEqual(sent.conversation?.epoch, 2)
        let forBeto = await beto.messenger.open(try await beto.api.messages(in: group.id).messages, in: try await beto.api.conversation(group.id))
        XCTAssertEqual(forBeto.map(\.body), [.text("Yo la furgoneta"), .text("Llevo cajas")])
    }

    /// The owner's screen still shows the old key of a member who changed phone.
    func testAddingSomebodyUsesTheKeysOfNow() async throws {
        let ana = try await phone("ana")
        let beto = try await phone("beto")
        let carla = try await phone("carla")
        try await befriend(ana, beto)
        try await befriend(ana, carla)
        let stale = try await ana.messenger.createGroup(title: "Cena", avatarEmoji: nil, members: [beto.user])
        let identity = E2E.Identity()
        let account = try await beto.api.setPublicKey(identity.publicKey)
        let renewed = Messenger(api: beto.api, account: account, identity: identity)

        let group = try await ana.messenger.addMembers([carla.user], to: stale)
        _ = try await ana.messenger.send(.text("A las nueve"), to: group, clientId: UUID().uuidString)
        let read = await renewed.open(try await beto.api.messages(in: group.id).messages, in: try await beto.api.conversation(group.id))
        XCTAssertEqual(read.map(\.body), [.text("A las nueve")])
    }

    func testAReactionAfterAKeyChangeShows() async throws {
        let ana = try await phone("ana")
        let beto = try await phone("beto")
        try await befriend(ana, beto)
        var chat = try await ana.api.openDirect(with: beto.account.id)
        let sent = try await say(ana, .text("antes"), in: chat)
        _ = try await beto.api.setPublicKey(E2E.Identity().publicKey)
        chat = try await ana.api.conversation(chat.id)
        await ana.messenger.learn([chat])
        let reaction = try await ana.queue.react("👍", to: sent.id, in: chat)
        try await ana.queue.send(reaction.action)
        let thread = try await ana.thread(chat)
        let opened = try XCTUnwrap(thread.first)
        XCTAssertEqual(opened.body, .text("antes"))
        XCTAssertEqual(opened.reactions, [.init(userId: ana.account.id, emoji: "👍")])
    }

    func testProfile() async throws {
        let ana = try await phone("ana")
        var account = try await ana.api.updateProfile(.init(displayName: "Ana María", bio: "Hola 👋", showLastSeen: false))
        XCTAssertEqual(account.user.displayName, "Ana María")
        XCTAssertEqual(account.user.bio, "Hola 👋")
        XCTAssertFalse(account.showLastSeen)
        let oldPin = account.pin
        account = try await ana.api.regeneratePin()
        XCTAssertNotEqual(account.pin, oldPin)
        XCTAssertTrue(Rules.isPin(account.pin ?? ""))
        // A tiny JPEG with EXIF: the server stores it clean and serves it back.
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x08, 0x45, 0x78, 0x69, 0x66, 0x00, 0x00, 0xFF, 0xDB, 0x00, 0x04, 0x00, 0x01, 0xFF, 0xDA, 0x00, 0x02, 0xFF, 0xD9])
        account = try await ana.api.setAvatar(jpeg: jpeg)
        let avatarId = try XCTUnwrap(account.user.avatarId)
        let stored = try await ana.api.download(mediaId: avatarId)
        XCTAssertEqual(stored.prefix(2), Data([0xFF, 0xD8]))
        XCTAssertEqual(stored.count, jpeg.count - 10, "the EXIF block is gone")
        account = try await ana.api.removeAvatar()
        XCTAssertNil(account.user.avatarId)
        await ana.api.signOut()
        XCTAssertFalse(ana.api.isSignedIn)
    }

    /// The server passes things on, and a server that lied could pass on anything. None of it may
    /// change or remove a message unless a person in the chat sealed it.
    func testTheServersWordAloneChangesNothing() async throws {
        let ana = try await phone("ana")
        let beto = try await phone("beto")
        try await befriend(ana, beto)
        let chat = try await ana.api.openDirect(with: beto.id)
        let hers = try await say(ana, .text("de Ana"), in: chat)
        let photo = try await ana.messenger.upload(Data([1, 2, 3]), mime: "image/jpeg")
        let gone = try await say(ana, Payload(kind: .photo, media: [photo]), in: chat, ephemeral: true)
        try await beto.receive()
        let his = try await say(beto, .text("de Beto"), in: chat)
        try await ana.receive()
        let fresh = try await beto.api.conversation(chat.id)
        let now = Date()
        func id() -> String { UUID().uuidString.lowercased() }

        func refusedByBeto(_ item: QueueItem, _ why: String, line: UInt = #line) async {
            let result = await beto.queue.apply(item, in: fresh, now: nil)
            XCTAssertFalse(result.took, why, line: line)
        }

        // Without a seal, or with one that is noise.
        await refusedByBeto(QueueItem(id: id(), kind: .delete, conversationId: chat.id, messageId: hers.id, senderId: ana.id, at: now), "delete without seal")
        await refusedByBeto(QueueItem(id: id(), kind: .delete, conversationId: chat.id, messageId: hers.id, senderId: ana.id, at: now, clientId: id(), ciphertext: Data(count: 60).base64EncodedString()), "delete with noise")
        await refusedByBeto(QueueItem(id: id(), kind: .hide, conversationId: chat.id, senderId: beto.id, at: now), "hide without seal")
        await refusedByBeto(QueueItem(id: id(), kind: .clear, conversationId: chat.id, senderId: beto.id, at: now), "clear without seal")

        // A real seal, used for something else: a delete of one message passed off as the delete of another,
        // or as coming from the other person.
        var client = id()
        var sealed = try await ana.messenger.sealAction(.delete(hers.id), in: chat, clientId: client)
        await refusedByBeto(QueueItem(id: client, kind: .delete, conversationId: chat.id, messageId: his.id, senderId: ana.id, at: now, clientId: client, ciphertext: sealed.ciphertext, keyVersions: sealed.keyVersions), "another target")
        await refusedByBeto(QueueItem(id: client, kind: .delete, conversationId: chat.id, messageId: hers.id, senderId: beto.id, at: now, clientId: client, ciphertext: sealed.ciphertext, keyVersions: sealed.keyVersions), "another sender")
        await refusedByBeto(QueueItem(id: client, kind: .delete, conversationId: chat.id, messageId: hers.id, senderId: ana.id, at: now, clientId: id(), ciphertext: sealed.ciphertext, keyVersions: sealed.keyVersions), "another client id")
        await refusedByBeto(QueueItem(id: client, kind: .edit, conversationId: chat.id, messageId: hers.id, senderId: ana.id, at: now, clientId: client, ciphertext: sealed.ciphertext, keyVersions: sealed.keyVersions), "a delete passed off as an edit")

        // Ana cannot edit or delete what Beto wrote, even sealing it properly as herself.
        client = id()
        sealed = try await ana.messenger.sealAction(.edit(his.id, text: "yo no dije eso"), in: chat, clientId: client)
        await refusedByBeto(QueueItem(id: client, kind: .edit, conversationId: chat.id, messageId: his.id, senderId: ana.id, at: now, clientId: client, ciphertext: sealed.ciphertext, keyVersions: sealed.keyVersions), "edit of somebody else's message")
        client = id()
        sealed = try await ana.messenger.sealAction(.delete(his.id), in: chat, clientId: client)
        await refusedByBeto(QueueItem(id: client, kind: .delete, conversationId: chat.id, messageId: his.id, senderId: ana.id, at: now, clientId: client, ciphertext: sealed.ciphertext, keyVersions: sealed.keyVersions), "delete of somebody else's message")

        // An edit long after the message, whatever the date the item claims for the message.
        client = id()
        sealed = try await ana.messenger.sealAction(.edit(hers.id, text: "tarde"), in: chat, clientId: client)
        await refusedByBeto(QueueItem(id: client, kind: .edit, conversationId: chat.id, messageId: hers.id, senderId: ana.id, at: now.addingTimeInterval(17 * 60), clientId: client, ciphertext: sealed.ciphertext, keyVersions: sealed.keyVersions), "edit after the window")

        // "Delete for me" and "empty the chat" made by the other person, who has the chat's key but not Beto's.
        client = id()
        let key = try XCTUnwrap(E2E.directKey(ana.identity, theirPublic: beto.identity.publicKey, conversationId: chat.id))
        let hide = try XCTUnwrap(E2E.sealMessage(.hide([hers.id, his.id]), key: key, conversationId: chat.id, senderId: beto.id, clientId: client))
        await refusedByBeto(QueueItem(id: client, kind: .hide, conversationId: chat.id, senderId: beto.id, at: now, clientId: client, ciphertext: hide), "hide sealed with the chat's key")
        let clear = try XCTUnwrap(E2E.sealMessage(.clear(through: now.addingTimeInterval(3600)), key: key, conversationId: chat.id, senderId: beto.id, clientId: client))
        await refusedByBeto(QueueItem(id: client, kind: .clear, conversationId: chat.id, senderId: beto.id, at: now, clientId: client, ciphertext: clear), "clear sealed with the chat's key")
        // And Beto's own, said to come from Ana.
        client = id()
        let own = try await beto.messenger.sealOwn(.hide([hers.id]), conversationId: chat.id, clientId: client)
        await refusedByBeto(QueueItem(id: client, kind: .hide, conversationId: chat.id, senderId: ana.id, at: now, clientId: client, ciphertext: own.ciphertext), "hide from somebody else")

        // The photo that goes away only goes when whoever received it opens it.
        await refusedByBeto(QueueItem(id: id(), kind: .expire, conversationId: chat.id, messageId: gone.id, senderId: ana.id, at: now), "expire by its sender")
        await refusedByBeto(QueueItem(id: id(), kind: .expire, conversationId: chat.id, messageId: hers.id, senderId: beto.id, at: now), "expire of a message that stays")

        // A message that claims another chat, another sender, or the place of one already here.
        let stored = await beto.store.message(hers.id)
        var copy = try XCTUnwrap(stored)
        copy.ciphertext = "AAAA"
        await refusedByBeto(QueueItem(id: hers.id, kind: .message, conversationId: chat.id, messageId: hers.id, senderId: ana.id, at: now, message: copy), "a second copy does not replace the first")
        copy.id = id()
        await refusedByBeto(QueueItem(id: copy.id, kind: .message, conversationId: chat.id, messageId: copy.id, senderId: beto.id, at: now, message: copy), "sender of the item and of the message differ")
        copy.conversationId = id()
        await refusedByBeto(QueueItem(id: copy.id, kind: .message, conversationId: chat.id, messageId: copy.id, senderId: ana.id, at: now, message: copy), "another chat")
        let stranger = try await phone("carla")
        await refusedByBeto(QueueItem(id: id(), kind: .reaction, conversationId: chat.id, messageId: hers.id, senderId: stranger.id, at: now, ciphertext: "AAAA"), "somebody who is not in the chat")

        // After all that, everything is as it was.
        let thread = try await beto.thread(fresh)
        XCTAssertEqual(thread.map(\.id), [hers.id, gone.id, his.id])
        XCTAssertEqual(thread.map(\.body.isText), [true, false, true])
        XCTAssertEqual(thread[0].text, "de Ana")
        XCTAssertNil(thread[0].editedAt)
        XCTAssertFalse(thread[1].isGone)

        // A message deleted here does not come back with a copy that was still on its way.
        let original = try XCTUnwrap(stored)
        let delete = try await ana.queue.deleteForBoth(hers.id, in: try await ana.api.conversation(chat.id))
        try await ana.queue.send(delete.action)
        try await beto.receive()
        let again = await beto.queue.apply(QueueItem(id: hers.id, kind: .message, conversationId: chat.id, messageId: hers.id, senderId: ana.id, at: now, message: original), in: fresh, now: nil)
        XCTAssertFalse(again.took)
        let after = try await beto.thread(fresh)
        XCTAssertEqual(after.first { $0.id == hers.id }?.body ?? .unsent, .unsent)
    }

    func testThePhoneKeepsItsCopyOfAGroupEqualToTheServer() async throws {
        let ana = try await phone("ana")
        let beto = try await phone("beto")
        let carla = try await phone("carla")
        try await befriend(ana, beto)
        try await befriend(ana, carla)
        let chat = try await ana.messenger.createGroup(title: "Copia", avatarEmoji: nil, members: [beto.user, carla.user])
        let chatOfBeto = try await beto.api.conversation(chat.id)
        let old = try await beto.messenger.send(.text("de antes"), to: chatOfBeto, clientId: UUID().uuidString).sealed

        let store = ana.store
        let sync = ChatSync(api: ana.api, store: store)
        // The first pull only marks where to go on from.
        let first = try await sync.pull()
        XCTAssertTrue(first.messages.isEmpty)

        var sent: [SealedMessage] = []
        for text in ["uno", "dos", "tres"] {
            sent.append(try await beto.messenger.send(.text(text), to: chatOfBeto, clientId: UUID().uuidString).sealed)
        }
        let second = try await sync.pull()
        XCTAssertTrue(sent.allSatisfy { message in second.messages.contains { $0.id == message.id } })
        let opened = await ana.messenger.open(await store.page(in: chat.id), in: chat)
        XCTAssertEqual(opened.suffix(3).map(\.body), [.text("uno"), .text("dos"), .text("tres")])

        // Unsent by the other side, and a reaction: both come as changes of messages already here.
        _ = try await beto.api.unsend(sent[0].id)
        _ = try await beto.messenger.react("🔥", to: opened.last!, in: chatOfBeto)
        let third = try await sync.pull()
        XCTAssertNotNil(third.messages.first { $0.id == sent[0].id }?.unsentAt)
        let stored = await store.message(sent[2].id)
        XCTAssertEqual(stored?.reactions.count, 1)
        let unsent = await store.message(sent[0].id)
        XCTAssertNotNil(unsent)
        XCTAssertNil(unsent?.ciphertext)

        // Deleted "for me" on another device of Ana.
        try await ana.api.hide(messageIds: [sent[1].id])
        let fourth = try await sync.pull()
        XCTAssertTrue(fourth.removed.contains(sent[1].id))
        let hidden = await store.message(sent[1].id)
        XCTAssertNil(hidden)

        // The older history comes on its own, until the chat is whole.
        var whole = await sync.isWhole(chat.id)
        XCTAssertFalse(whole)
        try await sync.backfill(chat.id)
        let early = await store.message(old.id)
        XCTAssertNotNil(early)
        whole = await sync.isWhole(chat.id)
        XCTAssertTrue(whole)
        var count = await store.count(in: chat.id)
        XCTAssertEqual(count, 3)

        // A message this phone has and the server no longer does is dropped when the chat is checked.
        var ghost = old
        ghost.id = UUID().uuidString.lowercased()
        ghost.seq = sent[1].seq
        await store.put([ghost])
        let dropped = try await sync.validate(chat.id)
        XCTAssertEqual(dropped, [ghost.id])
        count = await store.count(in: chat.id)
        XCTAssertEqual(count, 3)

        // A 1 to 1 chat is none of this: nothing the server says about it touches the phone's copy.
        let direct = try await ana.api.openDirect(with: beto.id)
        let kept = try await say(ana, .text("solo en los teléfonos"), in: direct)
        var forged = ghost
        forged.id = kept.id
        forged.conversationId = direct.id
        forged.ciphertext = nil
        await store.putCopies([forged])
        let removed = await store.removeCopies(ids: [kept.id])
        XCTAssertEqual(removed, [])
        let checked = try await sync.validate(direct.id)
        XCTAssertEqual(checked, [])
        _ = try await ana.api.clear(direct.id)
        let sixth = try await sync.pull()
        XCTAssertNil(sixth.cleared[direct.id])
        let safe = try await ana.thread(direct)
        XCTAssertEqual(safe.map(\.body), [.text("solo en los teléfonos")])

        // The group emptied on another device: the copy here empties too.
        _ = try await ana.api.clear(chat.id)
        let fifth = try await sync.pull()
        XCTAssertNotNil(fifth.cleared[chat.id])
        count = await store.count(in: chat.id)
        XCTAssertEqual(count, 0)
    }
}

private extension ChatMessage.Body {
    var isText: Bool {
        if case .text = self { return true }
        return false
    }
}
