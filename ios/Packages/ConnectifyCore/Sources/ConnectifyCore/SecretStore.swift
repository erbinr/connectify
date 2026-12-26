import Foundation
#if canImport(Security)
import Security
#endif

/// Where the phone keeps what must not leak: the session token and the private key.
public protocol SecretStoring: Sendable {
    func read(_ name: String) throws -> Data?
    func write(_ data: Data, as name: String) throws
    func remove(_ name: String) throws
}

public enum SecretName {
    /// The session token and when it runs out.
    public static let session = "session"
    /// The key that seals what the app keeps on disk. Never leaves this phone.
    public static let diskKey = "disk-key"
    /// The id this device gave itself the first time. The server keeps a queue for each one.
    public static let device = "device-id"

    /// The private key of one account. Kept per account so that signing in as somebody else does not lose it.
    public static func identity(_ userId: String) -> String { "identity.\(userId.lowercased())" }
}

public final class MemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    public init() {}

    public func read(_ name: String) throws -> Data? {
        lock.withLock { items[name] }
    }

    public func write(_ data: Data, as name: String) throws {
        lock.withLock { items[name] = data }
    }

    public func remove(_ name: String) throws {
        lock.withLock { items[name] = nil }
    }
}

#if canImport(Security)
public enum KeychainError: Error, Equatable {
    case unexpectedStatus(OSStatus)
}

/// The iOS keychain.
///
/// `synced` items travel with iCloud Keychain when the person has it on: that is how the private
/// key reaches a new iPhone and old chats stay readable. The rest stays on this phone only.
public final class KeychainStore: SecretStoring, Sendable {
    public let service: String
    public let accessGroup: String?
    public let synced: Bool

    public init(service: String, accessGroup: String? = nil, synced: Bool = false) {
        self.service = service
        self.accessGroup = accessGroup
        self.synced = synced
    }

    private func base(_ name: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
            kSecAttrSynchronizable as String: synced,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    public func read(_ name: String) throws -> Data? {
        var query = base(name)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        return item as? Data
    }

    public func write(_ data: Data, as name: String) throws {
        let update = SecItemUpdate(base(name) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError.unexpectedStatus(update) }
        var query = base(name)
        query[kSecValueData as String] = data
        // Readable after the first unlock so that a notice arriving with the phone locked can be opened.
        query[kSecAttrAccessible as String] = synced ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    public func remove(_ name: String) throws {
        let status = SecItemDelete(base(name) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.unexpectedStatus(status) }
    }
}
#endif

/// The session token, on top of a secret store.
public struct SessionStore: Sendable {
    public struct Session: Codable, Sendable, Equatable {
        public var token: String
        public var expiresAt: Date

        public var isExpired: Bool { expiresAt <= Date() }
    }

    let secrets: any SecretStoring

    public init(secrets: any SecretStoring) {
        self.secrets = secrets
    }

    public func load() -> Session? {
        guard let data = try? secrets.read(SecretName.session) else { return nil }
        return try? JSONDecoder().decode(Session.self, from: data)
    }

    public func save(token: String, expiresIn seconds: Int) throws {
        let session = Session(token: token, expiresAt: Date().addingTimeInterval(TimeInterval(seconds)))
        try secrets.write(try JSONEncoder().encode(session), as: SecretName.session)
    }

    public func clear() {
        try? secrets.remove(SecretName.session)
    }
}

/// The private key of each account, on top of a secret store.
public struct IdentityStore: Sendable {
    let secrets: any SecretStoring

    public init(secrets: any SecretStoring) {
        self.secrets = secrets
    }

    public func load(for userId: String) -> E2E.Identity? {
        guard let data = try? secrets.read(SecretName.identity(userId)) else { return nil }
        return E2E.Identity(privateKey: data)
    }

    public func save(_ identity: E2E.Identity, for userId: String) throws {
        try secrets.write(identity.privateKey, as: SecretName.identity(userId))
    }

    public func remove(for userId: String) {
        try? secrets.remove(SecretName.identity(userId))
    }
}

/// The name this device goes by on the server: random, made here once and kept in the keychain of
/// this phone only, so it outlives signing out and in again and says nothing about the phone.
public enum DeviceIdentity {
    public static func id(in secrets: any SecretStoring) -> String {
        if let data = try? secrets.read(SecretName.device), let known = String(data: data, encoding: .utf8), UUID(uuidString: known) != nil { return known }
        let fresh = UUID().uuidString.lowercased()
        try? secrets.write(Data(fresh.utf8), as: SecretName.device)
        return fresh
    }
}
