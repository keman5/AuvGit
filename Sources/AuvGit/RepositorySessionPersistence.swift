import Foundation
import GitCore

/// Owns the durable workspace checkpoint and its recovery copy.
struct RepositorySessionPersistence {
    private static let primary = "repositorySession.v1"
    private static let backup = primary + ".backup"
    private static let corrupt = primary + ".corrupt"

    private let defaults: UserDefaults
    private var lastBytes: Data?
    private var lastSession: RepositorySession?
    private(set) var encodingCount = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    mutating func restore() -> RepositorySession {
        let recovery = RepositorySession.recover(primary: defaults.data(forKey: Self.primary),
            backup: defaults.data(forKey: Self.backup))
        lastBytes = recovery.source
        lastSession = recovery.source == nil ? nil : recovery.session
        if let corrupt = recovery.corruptPrimary { defaults.set(corrupt, forKey: Self.corrupt) }
        return recovery.session
    }

    mutating func save(_ session: RepositorySession) {
        guard lastSession != session else { return }
        encodingCount += 1
        guard let bytes = try? session.encoded() else { return }
        let backupCorrupt = defaults.data(forKey: Self.backup)
            .map { (try? RepositorySession.decode($0)) == nil } ?? false
        if backupCorrupt {
            // Both copies were unreadable; seed a usable backup now instead
            // of leaving the corrupt one in place indefinitely.
            defaults.set(bytes, forKey: Self.backup)
        } else if let lastBytes, lastBytes != bytes {
            defaults.set(lastBytes, forKey: Self.backup)
        }
        defaults.set(bytes, forKey: Self.primary)
        lastBytes = bytes
        lastSession = session
    }

    mutating func clear() {
        for key in [Self.primary, Self.backup, Self.corrupt] { defaults.removeObject(forKey: key) }
        lastBytes = nil
        lastSession = nil
    }
}
