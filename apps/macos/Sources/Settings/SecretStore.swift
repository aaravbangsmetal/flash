import Foundation
import Shared

/// Where provider API keys live. The app uses the login Keychain; tests use a
/// memory store so they never touch a real key.
public protocol SecretStoring: Sendable {
    func read(for provider: String) throws -> String?
    func save(_ key: String, for provider: String) throws
    func delete(for provider: String) throws
}

public struct KeychainSecretStore: SecretStoring {
    public init() {}

    public func read(for provider: String) throws -> String? {
        try Keychain.read(for: provider)
    }

    public func save(_ key: String, for provider: String) throws {
        try Keychain.save(key, for: provider)
    }

    public func delete(for provider: String) throws {
        try Keychain.delete(for: provider)
    }
}

public extension SecretStoring {
    /// True when a non-empty key is stored. Never logs or returns the key.
    func hasKey(for provider: String) -> Bool {
        guard let key = try? read(for: provider) else { return false }
        return !key.isEmpty
    }
}
