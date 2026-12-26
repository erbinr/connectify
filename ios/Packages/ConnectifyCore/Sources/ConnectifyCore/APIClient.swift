import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

#if canImport(FoundationNetworking)
// Foundation on Linux has no async `data(for:)`. Only the tests run there.
extension URLSession: HTTPTransport {
    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            dataTask(with: request) { data, response, error in
                if let data, let response {
                    continuation.resume(returning: (data, response))
                } else {
                    continuation.resume(throwing: error ?? URLError(.badServerResponse))
                }
            }.resume()
        }
    }
}
#else
extension URLSession: HTTPTransport {}
#endif

/// The Connectify API (/v1), one method per route.
public final class APIClient: Sendable {
    public let baseURL: URL
    public let sessions: SessionStore
    private let http: any HTTPTransport
    private let onSignedOut: Callback
    private let onSuspended: Callback

    /// A callback that can be set after the client exists, from the object that owns it.
    private final class Callback: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (@Sendable () -> Void)?

        func set(_ action: (@Sendable () -> Void)?) {
            lock.withLock { self.action = action }
        }

        func call() {
            lock.withLock { action }?()
        }
    }

    public init(baseURL: URL, sessions: SessionStore, http: any HTTPTransport = URLSession.shared) {
        self.baseURL = baseURL
        self.sessions = sessions
        self.http = http
        onSignedOut = Callback()
        onSuspended = Callback()
    }

    /// Called when the server no longer accepts the session.
    public func whenSignedOut(_ action: (@Sendable () -> Void)?) {
        onSignedOut.set(action)
    }

    /// Called when the server says that the account is suspended. The session stays: it is what
    /// lets the person delete the account.
    public func whenSuspended(_ action: (@Sendable () -> Void)?) {
        onSuspended.set(action)
    }

    public var isSignedIn: Bool {
        guard let session = sessions.load() else { return false }
        return !session.isExpired
    }

    // MARK: Signing in

    public struct SignIn: Decodable, Sendable {
        public var token: String
        public var expiresIn: Int
        public var user: Account
        public var isNew: Bool
    }

    public func config() async throws -> ServerConfig {
        try await get("config", authorized: false)
    }

    /// `nonce` is the raw value whose SHA-256 went into the Apple request.
    public func signInWithApple(identityToken: String, authorizationCode: String?, nonce: String?, device: String?) async throws -> SignIn {
        struct Body: Encodable {
            var identityToken: String
            var authorizationCode: String?
            var nonce: String?
            var device: String?
        }
        return try await opened(post("auth/apple", Body(identityToken: identityToken, authorizationCode: authorizationCode, nonce: nonce, device: device), authorized: false))
    }

    public func signInWithGoogle(idToken: String, device: String?) async throws -> SignIn {
        struct Body: Encodable {
            var idToken: String
            var device: String?
        }
        return try await opened(post("auth/google", Body(idToken: idToken, device: device), authorized: false))
    }

    // MARK: Passkeys

    /// What the phone needs to make or use a passkey. Good once and for five minutes.
    public struct PasskeyChallenge: Decodable, Sendable {
        /// base64url
        public var challenge: String
        public var rpId: String
        public var userId: String?
        public var username: String?
        public var displayName: String?
        /// Passkeys the account already has (base64url): the phone must not make a second one.
        public var exclude: [String]?
    }

    public struct Passkey: Decodable, Sendable, Identifiable, Equatable {
        public var id: String
        public var deviceName: String?
        public var createdAt: Date
        public var lastUsedAt: Date?
    }

    /// `register` true to open a new account with a passkey, false to enter one that has it.
    public func passkeyChallenge(register: Bool) async throws -> PasskeyChallenge {
        struct Body: Encodable { var kind: String }
        return try await post("auth/passkey/challenge", Body(kind: register ? "register" : "login"), authorized: false)
    }

    struct PasskeyCreated: Encodable {
        var challenge: String
        var clientDataJSON: String
        var attestationObject: String
        var device: String?
    }

    /// Everything here travels as base64url, as the phone's passkey sheet hands it over.
    public func registerWithPasskey(challenge: String, clientDataJSON: String, attestationObject: String, device: String?) async throws -> SignIn {
        try await opened(post("auth/passkey/register", PasskeyCreated(challenge: challenge, clientDataJSON: clientDataJSON, attestationObject: attestationObject, device: device), authorized: false))
    }

    public func signInWithPasskey(challenge: String, credentialId: String, clientDataJSON: String, authenticatorData: String, signature: String, device: String?) async throws -> SignIn {
        struct Body: Encodable {
            var challenge: String
            var credentialId: String
            var clientDataJSON: String
            var authenticatorData: String
            var signature: String
            var device: String?
        }
        return try await opened(post("auth/passkey/login", Body(challenge: challenge, credentialId: credentialId, clientDataJSON: clientDataJSON, authenticatorData: authenticatorData, signature: signature, device: device), authorized: false))
    }

    /// To add a passkey to the account that is signed in.
    public func myPasskeyChallenge() async throws -> PasskeyChallenge {
        try await post("me/passkeys/challenge", Empty())
    }

    public func addPasskey(challenge: String, clientDataJSON: String, attestationObject: String, device: String?) async throws -> Account {
        let answer: AccountAnswer = try await post("me/passkeys", PasskeyCreated(challenge: challenge, clientDataJSON: clientDataJSON, attestationObject: attestationObject, device: device))
        return answer.user
    }

    public func passkeys() async throws -> [Passkey] {
        struct Answer: Decodable { var passkeys: [Passkey] }
        let answer: Answer = try await get("me/passkeys")
        return answer.passkeys
    }

    public func removePasskey(_ id: String) async throws -> Account {
        let answer: AccountAnswer = try await send("DELETE", "me/passkeys/\(id)")
        return answer.user
    }

    /// Only against a development server (`npm run dev`), which has no Apple or Google.
    public func signInForDevelopment(subject: String, device: String? = nil) async throws -> SignIn {
        struct Body: Encodable {
            var subject: String
            var device: String?
        }
        return try await opened(post("auth/dev", Body(subject: subject, device: device), authorized: false))
    }

    private func opened(_ result: SignIn) throws -> SignIn {
        try sessions.save(token: result.token, expiresIn: result.expiresIn)
        return result
    }

    public func signOut() async {
        let _: Ok? = try? await post("sign-out", Empty())
        sessions.clear()
    }

    // MARK: The account

    struct AccountAnswer: Decodable { var user: Account }
    struct Ok: Decodable { var ok: Bool? }
    struct Empty: Encodable {}

    public func me() async throws -> Account {
        let answer: AccountAnswer = try await get("me")
        // Each visit pushes the session's end 90 days ahead on the server: the phone follows.
        if let session = sessions.load() { try? sessions.save(token: session.token, expiresIn: 90 * 86_400) }
        return answer.user
    }

    public struct UsernameCheck: Decodable, Sendable, Equatable {
        public var free: Bool
        /// "format", "not_allowed" or "taken"
        public var reason: String?
    }

    public func usernameFree(_ username: String) async throws -> UsernameCheck {
        try await get("username-free", query: ["u": username])
    }

    public func onboard(username: String, birthDate: String, displayName: String, publicKey: String) async throws -> Account {
        struct Body: Encodable {
            var username: String
            var birthDate: String
            var displayName: String
            var publicKey: String
            var acceptTerms = true
        }
        let answer: AccountAnswer = try await post("me/onboard", Body(username: username, birthDate: birthDate, displayName: displayName, publicKey: publicKey))
        return answer.user
    }

    public struct ProfilePatch: Encodable, Sendable {
        public var username: String?
        public var displayName: String?
        public var bio: String?
        public var accentColor: String?
        public var showLastSeen: Bool?

        public init(username: String? = nil, displayName: String? = nil, bio: String? = nil, accentColor: String? = nil, showLastSeen: Bool? = nil) {
            self.username = username
            self.displayName = displayName
            self.bio = bio
            self.accentColor = accentColor
            self.showLastSeen = showLastSeen
        }
    }

    public func updateProfile(_ patch: ProfilePatch) async throws -> Account {
        let answer: AccountAnswer = try await send("PATCH", "me", body: patch)
        return answer.user
    }

    public func removeAvatar() async throws -> Account {
        let answer: AccountAnswer = try await send("PATCH", "me", raw: Data(#"{"avatarId":null}"#.utf8), contentType: "application/json")
        return answer.user
    }

    /// A JPEG. The server stores it without the camera's metadata.
    public func setAvatar(jpeg: Data) async throws -> Account {
        let answer: AccountAnswer = try await send("PUT", "me/avatar", raw: jpeg, contentType: "image/jpeg", timeout: 60)
        return answer.user
    }

    public func setPublicKey(_ publicKey: String) async throws -> Account {
        struct Body: Encodable { var publicKey: String }
        let answer: AccountAnswer = try await send("PUT", "me/public-key", body: Body(publicKey: publicKey))
        return answer.user
    }

    public func regeneratePin() async throws -> Account {
        let answer: AccountAnswer = try await post("me/pin", Empty())
        return answer.user
    }

    public func deleteAccount() async throws {
        let _: Ok = try await send("DELETE", "me")
        sessions.clear()
    }

    public func registerPush(token: String, voip: Bool = false, sandbox: Bool) async throws {
        struct Body: Encodable {
            var token: String
            var kind: String
            var sandbox: Bool
        }
        let _: Ok = try await post("push", Body(token: token, kind: voip ? "voip" : "alert", sandbox: sandbox))
    }

    public func unregisterPush(token: String) async throws {
        let _: Ok = try await send("DELETE", "push/\(token)")
    }

    // MARK: Contacts, blocks and reports

    public func contacts() async throws -> Contacts {
        try await get("friends")
    }

    public struct RequestResult: Decodable, Sendable {
        /// "sent", "friends" (already were, or they had asked first) or "declined"
        public var status: String
        public var user: User?
    }

    public func requestFriend(username: String) async throws -> RequestResult {
        struct Body: Encodable { var username: String }
        return try await post("friends/requests", Body(username: username))
    }

    public func requestFriend(pin: String) async throws -> RequestResult {
        struct Body: Encodable { var pin: String }
        return try await post("friends/requests", Body(pin: pin))
    }

    public func respond(to userId: String, accept: Bool) async throws -> RequestResult {
        struct Body: Encodable { var accept: Bool }
        return try await post("friends/\(userId)/respond", Body(accept: accept))
    }

    public func removeFriend(_ userId: String) async throws {
        let _: Ok = try await send("DELETE", "friends/\(userId)")
    }

    public func setFavorite(_ userId: String, on: Bool) async throws {
        struct Body: Encodable { var on: Bool }
        let _: Ok = try await send("PUT", "friends/\(userId)/favorite", body: Body(on: on))
    }

    public func blocked() async throws -> [BlockedUser] {
        struct Answer: Decodable { var blocked: [BlockedUser] }
        let answer: Answer = try await get("blocks")
        return answer.blocked
    }

    public func block(_ userId: String) async throws {
        let _: Ok = try await send("PUT", "blocks/\(userId)")
    }

    public func unblock(_ userId: String) async throws {
        let _: Ok = try await send("DELETE", "blocks/\(userId)")
    }

    /// The server cannot read a reported message: `target` carries what this phone decrypted, if the
    /// person agreed to share it. Answers the report's id, to attach its files.
    @discardableResult
    public func report(_ target: ReportTarget, reason: ReportReason, details: String?) async throws -> String {
        struct Answer: Decodable { var id: String }
        struct Snapshot: Encodable { var text: String? }
        struct Body: Encodable {
            var targetKind: String
            var targetUserId: String?
            var conversationId: String?
            var messageId: String?
            var reason: String
            var details: String?
            var snapshot: Snapshot?
        }
        var body = Body(targetKind: "user", reason: reason.rawValue, details: details)
        switch target {
        case .user(let id):
            body.targetUserId = id
        case .message(let id, let conversationId, let text):
            body.targetKind = "message"
            body.messageId = id
            body.conversationId = conversationId
            body.snapshot = text.map { Snapshot(text: String($0.prefix(4000))) }
        case .group(let conversationId):
            body.targetKind = "group"
            body.conversationId = conversationId
        }
        let answer: Answer = try await post("reports", body)
        return answer.id
    }

    /// An opened photo or voice note of the reported message, for moderation to see.
    public func attach(_ bytes: Data, mime: String, toReport id: String) async throws {
        let _: Ok = try await send("POST", "reports/\(id)/media", raw: bytes, contentType: mime, timeout: 120)
    }

    // MARK: Chats and groups

    struct ConversationAnswer: Decodable { var conversation: Conversation }

    public func conversations() async throws -> [Conversation] {
        struct Answer: Decodable { var conversations: [Conversation] }
        let answer: Answer = try await get("conversations")
        return answer.conversations
    }

    public func conversation(_ id: String) async throws -> Conversation {
        let answer: ConversationAnswer = try await get("conversations/\(id)")
        return answer.conversation
    }

    /// The 1 to 1 chat with a contact, made if it did not exist.
    public func openDirect(with userId: String) async throws -> Conversation {
        struct Body: Encodable { var userId: String }
        let answer: ConversationAnswer = try await post("conversations/direct", Body(userId: userId))
        return answer.conversation
    }

    public enum Mute: Sendable, Equatable {
        case off
        case until(Date)
        case forever
    }

    public func mute(_ conversationId: String, _ mute: Mute) async throws -> Conversation {
        let value: String
        switch mute {
        case .off: value = "null"
        case .until(let date): value = "\"\(Timestamp.format(date))\""
        case .forever: value = "\"2999-01-01T00:00:00.000Z\""
        }
        let answer: ConversationAnswer = try await send("PATCH", "conversations/\(conversationId)", raw: Data("{\"mutedUntil\":\(value)}".utf8), contentType: "application/json")
        return answer.conversation
    }

    public func archive(_ conversationId: String, _ archived: Bool) async throws -> Conversation {
        struct Body: Encodable { var archived: Bool }
        let answer: ConversationAnswer = try await send("PATCH", "conversations/\(conversationId)", body: Body(archived: archived))
        return answer.conversation
    }

    /// Empties the chat for this account only.
    public func clear(_ conversationId: String) async throws -> Conversation {
        struct Body: Encodable { var clear = true }
        let answer: ConversationAnswer = try await send("PATCH", "conversations/\(conversationId)", body: Body())
        return answer.conversation
    }

    public func createGroup(id: String, title: String, avatarEmoji: String?, memberIds: [String], keys: [WrappedKey]) async throws -> Conversation {
        struct Body: Encodable {
            var id: String
            var title: String
            var avatarEmoji: String?
            var memberIds: [String]
            var keys: [WrappedKey]
        }
        let answer: ConversationAnswer = try await post("groups", Body(id: id, title: title, avatarEmoji: avatarEmoji, memberIds: memberIds, keys: keys))
        return answer.conversation
    }

    public func updateGroup(_ id: String, title: String, avatarEmoji: String?) async throws -> Conversation {
        struct Body: Encodable {
            var title: String
            var avatarEmoji: String?
        }
        let answer: ConversationAnswer = try await send("PATCH", "groups/\(id)", body: Body(title: title, avatarEmoji: avatarEmoji))
        return answer.conversation
    }

    struct Rekey: Encodable {
        var userIds: [String]?
        var epoch: Int
        var keys: [WrappedKey]
    }

    public func addMembers(_ userIds: [String], to id: String, epoch: Int, keys: [WrappedKey]) async throws -> Conversation {
        let answer: ConversationAnswer = try await post("groups/\(id)/members", Rekey(userIds: userIds, epoch: epoch, keys: keys))
        return answer.conversation
    }

    /// The owner takes somebody out and hands the rest a new key.
    public func removeMember(_ userId: String, from id: String, epoch: Int, keys: [WrappedKey]) async throws {
        let _: Ok = try await send("DELETE", "groups/\(id)/members/\(userId)", body: Rekey(epoch: epoch, keys: keys))
    }

    public func leaveGroup(_ id: String, myId: String) async throws {
        let _: Ok = try await send("DELETE", "groups/\(id)/members/\(myId)")
    }

    public func rotateGroup(_ id: String, epoch: Int, keys: [WrappedKey]) async throws -> Conversation {
        let answer: ConversationAnswer = try await post("groups/\(id)/rotate", Rekey(epoch: epoch, keys: keys))
        return answer.conversation
    }

    public func groupKeys(_ id: String) async throws -> [GroupKeyEntry] {
        struct Answer: Decodable { var keys: [GroupKeyEntry] }
        let answer: Answer = try await get("groups/\(id)/keys")
        return answer.keys
    }

    // MARK: Messages

    public struct Page: Decodable, Sendable {
        /// Newest first.
        public var messages: [SealedMessage]
        public var more: Bool
    }

    struct MessageAnswer: Decodable { var message: SealedMessage }

    public func messages(in conversationId: String, before seq: Int? = nil, limit: Int = 50) async throws -> Page {
        var query = ["limit": String(limit)]
        if let seq { query["before"] = String(seq) }
        return try await get("conversations/\(conversationId)/messages", query: query)
    }

    /// What changed since the last time this phone asked, across all its chats.
    public struct Sync: Decodable, Sendable {
        public struct Cleared: Decodable, Sendable {
            public var conversationId: String
            public var clearedAt: Date
        }

        /// Oldest change first.
        public var messages: [SealedMessage]
        /// Messages deleted "for me", maybe on another device.
        public var hidden: [String]
        public var cleared: [Cleared]
        /// Where to ask from next time. Sent back exactly as it came.
        public var since: String
        public var after: Int
        public var more: Bool
    }

    public func sync(since: String? = nil, after: Int = 0, limit: Int = 200) async throws -> Sync {
        var query = ["limit": String(limit)]
        if let since {
            query["since"] = since
            query["after"] = String(after)
        }
        return try await get("sync", query: query)
    }

    public struct Standing: Decodable, Sendable {
        public var seqs: [Int]
        public var clearedAt: Date?
    }

    /// Which messages of a chat still exist for this account, from a seq up.
    public func standing(in conversationId: String, from seq: Int? = nil) async throws -> Standing {
        try await get("conversations/\(conversationId)/seqs", query: seq.map { ["from": String($0)] } ?? [:])
    }

    public func sendMessage(to conversationId: String, clientId: String, ciphertext: String, epoch: Int, keyVersions: [Int], mediaIds: [String], ephemeral: Bool) async throws -> SealedMessage {
        struct Body: Encodable {
            var clientId: String
            var ciphertext: String
            var epoch: Int
            var keyVersions: [Int]
            var mediaIds: [String]
            var ephemeral: Bool
        }
        let body = Body(clientId: clientId, ciphertext: ciphertext, epoch: epoch, keyVersions: keyVersions, mediaIds: mediaIds, ephemeral: ephemeral)
        let answer: MessageAnswer = try await post("conversations/\(conversationId)/messages", body)
        return answer.message
    }

    /// `read: false` only says "it reached my phone". `through` is the date of the newest message
    /// this phone has of the chat: in a 1 to 1 chat the server cannot know it otherwise.
    public func mark(_ conversationId: String, read: Bool, through: Date? = nil) async throws {
        struct Body: Encodable {
            var read: Bool
            var through: String?
        }
        // A millisecond past it: the date loses its microseconds on the way and must not fall short.
        let _: Ok = try await post("conversations/\(conversationId)/read", Body(read: read, through: through.map { Timestamp.format($0.addingTimeInterval(0.001)) }))
    }

    // MARK: This device's queue

    /// Tells the server which device this session runs on. Until then it can neither send nor
    /// receive in a 1 to 1 chat. The id is made once on the device and outlives its sessions.
    public func registerDevice(id: String, name: String?) async throws {
        struct Body: Encodable {
            var id: String
            var name: String?
        }
        let _: Ok = try await send("PUT", "device", body: Body(id: id, name: name))
    }

    public struct QueuePage: Decodable, Sendable {
        public var items: [QueueItem]
        public var after: Int
        public var more: Bool
    }

    /// What waits for this device, oldest first.
    public func queue(after: Int = 0, limit: Int = 200) async throws -> QueuePage {
        try await get("queue", query: ["after": String(after), "limit": String(limit)])
    }

    /// "This device has them on disk": the server forgets them, and the files nobody else waits for.
    public func acknowledge(_ itemIds: [String]) async throws {
        struct Body: Encodable { var ids: [String] }
        guard !itemIds.isEmpty else { return }
        let _: Ok = try await post("queue/ack", Body(ids: itemIds))
    }

    /// Something done to a message of a 1 to 1 chat, or to the chat. Sending it again with the same
    /// client id changes nothing.
    public func act(_ kind: QueueItem.Kind, in conversationId: String, clientId: String, messageId: String? = nil, ciphertext: String? = nil, keyVersions: [Int] = []) async throws {
        struct Body: Encodable {
            var kind: String
            var clientId: String
            var messageId: String?
            var ciphertext: String?
            var keyVersions: [Int]
        }
        let body = Body(kind: kind.rawValue, clientId: clientId, messageId: messageId, ciphertext: ciphertext, keyVersions: keyVersions)
        let _: Ok = try await post("conversations/\(conversationId)/actions", body)
    }

    public func typing(in conversationId: String) async {
        let _: Ok? = try? await post("conversations/\(conversationId)/typing", Empty())
    }

    /// Takes them out of this account's view only.
    public func hide(messageIds: [String]) async throws {
        struct Body: Encodable { var ids: [String] }
        let _: Ok = try await post("messages/hide", Body(ids: messageIds))
    }

    /// Deletes a message of mine for everyone.
    public func unsend(_ messageId: String) async throws -> SealedMessage {
        let answer: MessageAnswer = try await send("DELETE", "messages/\(messageId)")
        return answer.message
    }

    public func react(to messageId: String, ciphertext: String?, epoch: Int) async throws -> SealedMessage {
        let sealed = ciphertext.map { "\"\($0)\"" } ?? "null"
        let answer: MessageAnswer = try await send("PUT", "messages/\(messageId)/reaction", raw: Data("{\"ciphertext\":\(sealed),\"epoch\":\(epoch)}".utf8), contentType: "application/json")
        return answer.message
    }

    /// "I have seen this disappearing message": it goes away for everyone.
    public func expire(_ messageId: String) async throws -> SealedMessage {
        let answer: MessageAnswer = try await post("messages/\(messageId)/expire", Empty())
        return answer.message
    }

    // MARK: Files

    /// A file already sealed on the phone. Answers its id.
    public func upload(blob: Data) async throws -> String {
        struct Answer: Decodable { var id: String }
        let answer: Answer = try await send("POST", "media", raw: blob, contentType: "application/octet-stream", timeout: 120)
        return answer.id.lowercased()
    }

    /// The bytes as stored: a sealed blob, or a profile photo as JPEG.
    public func download(mediaId: String) async throws -> Data {
        let (data, _) = try await perform(request("GET", "media/\(mediaId)", timeout: 120))
        return data
    }

    // MARK: Live

    public func presence(in conversationId: String) async throws -> Presence {
        try await get("conversations/\(conversationId)/presence")
    }

    public func iceServers() async throws -> [IceServer] {
        struct Answer: Decodable { var iceServers: [IceServer] }
        let answer: Answer = try await get("ice")
        return answer.iceServers
    }

    /// Where the live connection opens, and the header that authorizes it.
    public func liveRequest() -> URLRequest? {
        guard let session = sessions.load(), !session.isExpired,
              var components = URLComponents(url: url("live", query: [:]), resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        return request
    }

    // MARK: Transport

    private func get<Response: Decodable>(_ path: String, query: [String: String] = [:], authorized: Bool = true) async throws -> Response {
        try await decode(perform(request("GET", path, query: query, authorized: authorized)))
    }

    private func post<Body: Encodable, Response: Decodable>(_ path: String, _ body: Body, authorized: Bool = true) async throws -> Response {
        try await send("POST", path, body: body, authorized: authorized)
    }

    private func send<Body: Encodable, Response: Decodable>(_ method: String, _ path: String, body: Body, authorized: Bool = true) async throws -> Response {
        try await send(method, path, raw: try JSONCoding.encoder.encode(body), contentType: "application/json", authorized: authorized)
    }

    private func send<Response: Decodable>(_ method: String, _ path: String, raw: Data? = nil, contentType: String? = nil, authorized: Bool = true, timeout: TimeInterval = 30) async throws -> Response {
        var request = try request(method, path, authorized: authorized, timeout: timeout)
        request.httpBody = raw
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        return try decode(await perform(request))
    }

    private func decode<Response: Decodable>(_ result: (Data, Int)) throws -> Response {
        do {
            return try JSONCoding.decoder.decode(Response.self, from: result.0)
        } catch {
            throw APIError.invalidResponse
        }
    }

    private func request(_ method: String, _ path: String, query: [String: String] = [:], authorized: Bool = true, timeout: TimeInterval = 30) throws -> URLRequest {
        var request = URLRequest(url: url(path, query: query), timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if authorized {
            guard let session = sessions.load(), !session.isExpired else {
                signedOut()
                throw APIError.signedOut
            }
            request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func perform(_ request: URLRequest) async throws -> (Data, Int) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await reach(request)
        } catch let error as URLError where error.code == .timedOut {
            throw APIError.timeout
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw APIError.network
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        if http.statusCode == 401, request.value(forHTTPHeaderField: "Authorization") != nil {
            signedOut()
            throw APIError.decode(status: 401, data: data)
        }
        guard (200..<300).contains(http.statusCode) else {
            let error = APIError.decode(status: http.statusCode, data: data)
            if error.isSuspended { suspended(data, signingIn: request.value(forHTTPHeaderField: "Authorization") == nil) }
            throw error
        }
        return (data, http.statusCode)
    }

    static let retryPausesMs = [300, 1200]

    /// iOS cuts the open connections of an app that goes to the background, and the first request after
    /// coming back finds out by failing. Trying again gets a new connection, and nobody has to know.
    private func reach(_ request: URLRequest) async throws -> (Data, URLResponse) {
        // A message carries a client id and the server drops the second copy, so it can go twice too.
        let repeatable = request.httpMethod != "POST" || request.url?.path.hasSuffix("/messages") == true
        var attempt = 0
        while true {
            let start = Date()
            do {
                return try await http.data(for: request)
            } catch let error as URLError where attempt < Self.retryPausesMs.count {
                switch error.code {
                case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                    break // It never left the phone: safe for any request.
                case .networkConnectionLost, .secureConnectionFailed:
                    guard repeatable else { throw error }
                case .timedOut:
                    // Far more time than allowed went by: the app was asleep, the server was not slow.
                    guard repeatable, Date().timeIntervalSince(start) > request.timeoutInterval + 5 else { throw error }
                default:
                    throw error
                }
                try await Task.sleep(for: .milliseconds(Self.retryPausesMs[attempt]))
                attempt += 1
            }
        }
    }

    /// Signing in to a suspended account is refused, but the refusal brings a short session to delete it with.
    private func suspended(_ data: Data, signingIn: Bool) {
        struct Pass: Decodable {
            var token: String
            var expiresIn: Int
        }
        if signingIn {
            guard let pass = try? JSONCoding.decoder.decode(Pass.self, from: data), (try? sessions.save(token: pass.token, expiresIn: pass.expiresIn)) != nil else { return }
        }
        onSuspended.call()
    }

    private func signedOut() {
        sessions.clear()
        onSignedOut.call()
    }

    private func url(_ path: String, query: [String: String]) -> URL {
        var components = URLComponents(url: baseURL.appendingPathComponent("v1/\(path)"), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            // A "+" is legal in a query, where servers read it as a space. Dates carry one.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return components.url!
    }
}
