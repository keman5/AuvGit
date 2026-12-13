import Foundation
import Security
import GitCore

protocol RemoteKeychainClient: Sendable {
    func read(service: String, account: String) throws -> String?
    func write(_ value: String, service: String, account: String) throws
    func delete(service: String, account: String) throws
}

final class SystemRemoteKeychain: RemoteKeychainClient, Sendable {
    func read(service: String, account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data,
              let string = String(data: data, encoding: .utf8) else { throw Self.error("read", status) }
        return string
    }

    func write(_ value: String, service: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        let update = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw Self.error("save", update) }
        var item = query
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let add = SecItemAdd(item as CFDictionary, nil)
        guard add == errSecSuccess else { throw Self.error("save", add) }
    }

    func delete(service: String, account: String) throws {
        let status = SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.error("delete", status) }
    }

    private static func error(_ operation: String, _ status: OSStatus) -> GitError {
        GitError("Could not \(operation) the remote credential in macOS Keychain (\(status)).")
    }
}

// Immutable: settings and keychain clients are both Sendable.
final class RemoteCredentialStore: Sendable {
    static let shared = RemoteCredentialStore()
    private let settings: SettingsStore
    private let keychain: RemoteKeychainClient
    private let httpsService = "com.auvgit.remote-auth.https"
    private let sshService = "com.auvgit.remote-auth.ssh-passphrase"

    init(defaults: UserDefaults = .standard, keychain: RemoteKeychainClient = SystemRemoteKeychain()) {
        self.settings = SettingsStore(defaults: defaults); self.keychain = keychain
    }

    func preferredUsername(for endpoint: RemoteEndpoint) -> String? {
        settings.optionalValue(for: SettingsKeys.remoteCredentialPreferred(transport: endpoint.transport.rawValue, host: endpoint.host, port: endpoint.port))
    }

    func save(_ credential: NetworkCredential, for endpoint: RemoteEndpoint) throws {
        switch credential {
        case let .https(username, password):
            let identity = endpoint.identity(username: username)
            try keychain.write(password, service: httpsService, account: identity.storageKey)
            settings.set(username, for: SettingsKeys.remoteCredentialPreferred(transport: endpoint.transport.rawValue, host: endpoint.host, port: endpoint.port))
        case let .ssh(username, privateKey, passphrase):
            let identity = endpoint.identity(username: username)
            let accessed = privateKey.startAccessingSecurityScopedResource()
            defer { if accessed { privateKey.stopAccessingSecurityScopedResource() } }
            let bookmark = try privateKey.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            settings.set(privateKey.path, for: SettingsKeys.remoteCredentialSSHPath(identity: identity.storageKey))
            settings.set(bookmark, for: SettingsKeys.remoteCredentialSSHBookmark(identity: identity.storageKey))
            settings.set(username, for: SettingsKeys.remoteCredentialPreferred(transport: endpoint.transport.rawValue, host: endpoint.host, port: endpoint.port))
            if let passphrase, !passphrase.isEmpty { try keychain.write(passphrase, service: sshService, account: identity.storageKey) }
            else { try keychain.delete(service: sshService, account: identity.storageKey) }
            try keychain.delete(service: "com.raygit.remote-auth.ssh-passphrase", account: identity.storageKey)
        }
    }

    func load(for endpoint: RemoteEndpoint, username: String) throws -> NetworkCredential? {
        let identity = endpoint.identity(username: username)
        switch endpoint.transport {
        case .https:
            guard let password = try readCredential(service: httpsService, legacy: "com.raygit.remote-auth.https", account: identity.storageKey) else { return nil }
            return .https(username: username, password: password)
        case .ssh:
            let key: URL?
            if let bookmark = settings.optionalData(for: SettingsKeys.remoteCredentialSSHBookmark(identity: identity.storageKey)) {
                var stale = false
                key = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale)
            } else if let path = settings.optionalValue(for: SettingsKeys.remoteCredentialSSHPath(identity: identity.storageKey)) {
                key = URL(fileURLWithPath: path)
            } else { key = nil }
            guard let key, FileManager.default.fileExists(atPath: key.path) else { return nil }
            let passphrase = try readCredential(service: sshService, legacy: "com.raygit.remote-auth.ssh-passphrase", account: identity.storageKey)
            return .ssh(username: username, privateKey: key, passphrase: passphrase)
        }
    }

    /// Remove a stored credential (for example after the server rejected
    /// it) so the next operation does not repeat the same failure/prompt.
    func delete(for endpoint: RemoteEndpoint, username: String) throws {
        let identity = endpoint.identity(username: username)
        try keychain.delete(service: httpsService, account: identity.storageKey)
        try keychain.delete(service: "com.raygit.remote-auth.https", account: identity.storageKey)
        try keychain.delete(service: sshService, account: identity.storageKey)
        try keychain.delete(service: "com.raygit.remote-auth.ssh-passphrase", account: identity.storageKey)
        settings.remove(SettingsKeys.remoteCredentialSSHPath(identity: identity.storageKey))
        settings.remove(SettingsKeys.remoteCredentialSSHBookmark(identity: identity.storageKey))
        let preferred = SettingsKeys.remoteCredentialPreferred(transport: endpoint.transport.rawValue, host: endpoint.host, port: endpoint.port)
        if settings.optionalValue(for: preferred) == username {
            settings.remove(preferred)
        }
    }

    private func readCredential(service: String, legacy: String, account: String) throws -> String? {
        if let value = try keychain.read(service: service, account: account) { return value }
        return try keychain.read(service: legacy, account: account)
    }

    func pathKey(_ identity: RemoteCredentialIdentity) -> String { SettingsKeys.remoteCredentialSSHPath(identity: identity.storageKey).name }
    func bookmarkKey(_ identity: RemoteCredentialIdentity) -> String { SettingsKeys.remoteCredentialSSHBookmark(identity: identity.storageKey).name }
}
