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
        var user: User { account.user }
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
        let opened = try await api.signInForDevelopment(subject: "\(name)-\(Self.run)-\(UUID().uuidString)")
        XCTAssertTrue(opened.isNew)
        XCTAssertFalse(opened.user.onboarded)
        let identity = E2E.Identity()
        let username = "\(name)_\(UUID().uuidString.prefix(8).lowercased())"
        let account = try await api.onboard(username: username, birthDate: "1995-04-12", displayName: name.capitalized, publicKey: identity.publicKey)
        XCTAssertTrue(account.onboarded)
        XCTAssertTrue(Rules.isPin(account.pin ?? ""), "PIN: \(account.pin ?? "nil")")
        return Phone(api: api, account: account, messenger: Messenger(api: api, account: account, identity: identity), identity: identity)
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
        XCTAssertEqual(contacts.friends.map(\.id), [beto.account.id])

        let chatOfAna = try await ana.api.openDirect(with: beto.account.id)
        let clientId = UUID().uuidString
        let sent = try await ana.messenger.send(.text("Hola Beto, ¿nos vemos a las 8? 🌮"), to: chatOfAna, clientId: clientId)
        XCTAssertEqual(sent.message.body, .text("Hola Beto, ¿nos vemos a las 8? 🌮"))
        XCTAssertEqual(sent.message.clientId, clientId.lowercased())
        XCTAssertFalse(try XCTUnwrap(sent.sealed.ciphertext).contains("Hola"))
        // Sent twice, after a lost answer: still one message.
        let again = try await ana.messenger.send(.text("Hola Beto, ¿nos vemos a las 8? 🌮"), to: chatOfAna, clientId: clientId)
        XCTAssertEqual(again.sealed.id, sent.sealed.id)

        let chats = try await beto.api.conversations()
        let chatOfBeto = try XCTUnwrap(chats.first { $0.id == chatOfAna.id })
        XCTAssertEqual(chatOfBeto.unread, 1)
        XCTAssertEqual(chatOfBeto.name(for: beto.account.id), "Ana")
        let preview = await beto.messenger.open(try XCTUnwrap(chatOfBeto.lastMessage), in: chatOfBeto)
        XCTAssertEqual(preview.preview, "Hola Beto, ¿nos vemos a las 8? 🌮")

        // A reply with a reaction on the first one.
        let page = try await beto.api.messages(in: chatOfBeto.id)
        let first = await beto.messenger.open(try XCTUnwrap(page.messages.first), in: chatOfBeto)
        _ = try await beto.messenger.react("👍", to: first, in: chatOfBeto)
        _ = try await beto.messenger.send(.text("Va", replyTo: first.id), to: chatOfBeto, clientId: UUID().uuidString)
        try await beto.api.mark(chatOfBeto.id, read: true)

        let fresh = try await ana.api.conversation(chatOfAna.id)
        XCTAssertNotNil(fresh.peer(of: ana.account.id)?.lastReadAt)
        let opened = await ana.messenger.open(try await ana.api.messages(in: fresh.id).messages, in: fresh)
        XCTAssertEqual(opened.map(\.body), [.text("Va"), .text("Hola Beto, ¿nos vemos a las 8? 🌮")])
        XCTAssertEqual(opened[0].replyTo, first.id)
        XCTAssertEqual(opened[1].reactions, [.init(userId: beto.account.id, emoji: "👍")])

        // Somebody who is not in the chat cannot fetch it, and without the key the box says nothing.
        let carla = try await phone("carla")
        await refused("not_found") { _ = try await carla.api.messages(in: fresh.id) }

        // Unsent: gone for both.
        _ = try await ana.api.unsend(sent.sealed.id)
        let after = await beto.messenger.open(try await beto.api.messages(in: chatOfBeto.id).messages, in: chatOfBeto)
        XCTAssertEqual(after.map(\.body), [.text("Va"), .unsent])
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
        _ = try await ana.messenger.send(Payload(kind: .photo, text: "Mira", media: [media]), to: chat, clientId: UUID().uuidString, ephemeral: true)

        let chatOfBeto = try await beto.api.conversation(chat.id)
        let page = try await beto.api.messages(in: chat.id)
        let sealed = try XCTUnwrap(page.messages.first)
        let message = await beto.messenger.open(sealed, in: chatOfBeto)
        guard case .photos(let items, let caption) = message.body else { return XCTFail("\(message.body)") }
        XCTAssertEqual(caption, "Mira")
        XCTAssertEqual(items.first?.width, 1200)
        let received = try await beto.messenger.download(try XCTUnwrap(items.first))
        XCTAssertEqual(received, photo)
        // A disappearing message: once seen, the server drops it and its file.
        let expired = try await beto.api.expire(message.id)
        XCTAssertNil(expired.ciphertext)
        let gone = await ana.messenger.open(try await ana.api.messages(in: chat.id).messages, in: chat)
        XCTAssertEqual(gone.map(\.body), [.expired])
    }

    func testAKeyChangeKeepsOldMessagesReadable() async throws {
        let ana = try await phone("ana")
        var beto = try await phone("beto")
        try await befriend(ana, beto)
        var chat = try await ana.api.openDirect(with: beto.account.id)
        _ = try await ana.messenger.send(.text("antes"), to: chat, clientId: UUID().uuidString)

        // Beto gets a new phone without his keychain: a new key.
        let fresh = E2E.Identity()
        beto.account = try await beto.api.setPublicKey(fresh.publicKey)
        beto.identity = fresh
        beto.messenger = Messenger(api: beto.api, account: beto.account, identity: fresh)

        chat = try await ana.api.conversation(chat.id)
        _ = try await ana.messenger.send(.text("después"), to: chat, clientId: UUID().uuidString)
        var changed = await ana.messenger.takeKeyChanges()
        XCTAssertEqual(changed, [beto.account.id], "Ana is told that Beto's key changed")
        changed = await ana.messenger.takeKeyChanges()
        XCTAssertEqual(changed, [], "once")

        let forAna = await ana.messenger.open(try await ana.api.messages(in: chat.id).messages, in: chat)
        XCTAssertEqual(forAna.map(\.body), [.text("después"), .text("antes")], "Ana still reads what she sent to the old key")
        let chatOfBeto = try await beto.api.conversation(chat.id)
        let forBeto = await beto.messenger.open(try await beto.api.messages(in: chat.id).messages, in: chatOfBeto)
        XCTAssertEqual(forBeto.map(\.body), [.text("después"), .locked], "Beto lost the old key and with it the old message")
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
        let sent = try await ana.messenger.send(.text("antes"), to: chat, clientId: UUID().uuidString)
        _ = try await beto.api.setPublicKey(E2E.Identity().publicKey)
        chat = try await ana.api.conversation(chat.id)
        await ana.messenger.learn([chat])
        let sealed = try await ana.messenger.react("👍", to: sent.message, in: chat)
        let opened = await ana.messenger.open(sealed, in: chat)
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

    func testThePhoneKeepsItsCopyEqualToTheServer() async throws {
        let ana = try await phone("ana")
        let beto = try await phone("beto")
        try await befriend(ana, beto)
        let chat = try await ana.api.openDirect(with: beto.account.id)
        let chatOfBeto = try await beto.api.conversation(chat.id)
        let old = try await beto.messenger.send(.text("de antes"), to: chatOfBeto, clientId: UUID().uuidString).sealed

        let store = MessageStore(file: nil, key: E2E.newGroupKey())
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

        // Emptied on another device: the copy here empties too.
        _ = try await ana.api.clear(chat.id)
        let fifth = try await sync.pull()
        XCTAssertNotNil(fifth.cleared[chat.id])
        count = await store.count(in: chat.id)
        XCTAssertEqual(count, 0)
    }
}
