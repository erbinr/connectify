import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Files the app keeps to open fast and to work offline: lists, photos already seen, messages
/// waiting to go out. Everything is sealed with a key that lives in the keychain of this phone,
/// so a copy of the folder alone shows nothing.
public actor SealedDisk {
    private let directory: URL
    private let key: SymmetricKey
    private let fileManager = FileManager.default

    public init(directory: URL, key: Data) {
        self.directory = directory
        self.key = SymmetricKey(data: key)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// The disk key of this phone, made the first time.
    public static func key(in secrets: any SecretStoring) -> Data {
        if let data = try? secrets.read(SecretName.diskKey), data.count == 32 { return data }
        let fresh = E2E.newGroupKey()
        try? secrets.write(fresh, as: SecretName.diskKey)
        return fresh
    }

    public func write(_ data: Data, as name: String) {
        guard let sealed = E2E.seal(data, key: key, aad: name) else { return }
        try? sealed.write(to: url(name), options: .atomic)
    }

    public func read(_ name: String) -> Data? {
        guard let sealed = try? Data(contentsOf: url(name)) else { return nil }
        return E2E.open(sealed, key: key, aad: name)
    }

    public func save<T: Encodable>(_ value: T, as name: String) {
        guard let data = try? JSONCoding.encoder.encode(value) else { return }
        write(data, as: name)
    }

    public func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        guard let data = read(name) else { return nil }
        return try? JSONCoding.decoder.decode(type, from: data)
    }

    public func has(_ name: String) -> Bool {
        fileManager.fileExists(atPath: url(name).path)
    }

    public func remove(_ name: String) {
        try? fileManager.removeItem(at: url(name))
    }

    public func removeAll() {
        try? fileManager.removeItem(at: directory)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func url(_ name: String) -> URL {
        let safe = String(name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." ? $0 : "_" })
        return directory.appendingPathComponent(safe)
    }
}
