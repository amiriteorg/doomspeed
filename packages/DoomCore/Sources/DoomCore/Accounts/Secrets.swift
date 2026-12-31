import Foundation
import Security
import Synchronization

/// Keys, tokens and sign-ins. They are never in the database, in settings or in a log.
public protocol Secrets: Sendable {
    func read(_ name: String) -> Data?
    /// Nil removes it.
    func write(_ data: Data?, _ name: String) throws
}

extension Secrets {
    public func text(_ name: String) -> String? { read(name).map { String(decoding: $0, as: UTF8.self) } }
}

/// The phone's Keychain. Nothing in it is copied to a backup or to another device.
public struct Keychain: Secrets {
    private let service: String

    public init(service: String = "app.doomspeed") { self.service = service }

    private func query(_ name: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: name, kSecUseDataProtectionKeychain: true]
    }

    public func read(_ name: String) -> Data? {
        var query = query(name)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess ? result as? Data : nil
    }

    public func write(_ data: Data?, _ name: String) throws {
        guard let data else {
            let status = SecItemDelete(query(name) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.problem(status) }
            return
        }
        // Available after the first unlock, so that an answer can go on arriving when the phone is locked.
        let values: [CFString: Any] = [kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query(name) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(query(name).merging(values) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw Self.problem(status) }
    }

    private static func problem(_ status: OSStatus) -> Problem {
        Problem("The Keychain didn’t take it: \(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)").")
    }
}

/// For tests and previews.
public final class SecretsInMemory: Secrets {
    private let values = Mutex<[String: Data]>([:])
    public init() {}
    public func read(_ name: String) -> Data? { values.withLock { $0[name] } }
    public func write(_ data: Data?, _ name: String) { values.withLock { $0[name] = data } }
}
