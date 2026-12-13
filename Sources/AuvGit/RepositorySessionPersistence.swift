import Foundation
import GitCore

/// Owns the durable workspace checkpoint and its recovery copy.
struct RepositorySessionPersistence {
    private let settings: SettingsStore
    private var lastBytes: Data?
    private var lastSession: RepositorySession?
    private(set) var encodingCount = 0

    init(defaults: UserDefaults = .standard) {
        self.settings = SettingsStore(defaults: defaults)
    }

    mutating func restore() -> RepositorySession {
        let recovery = RepositorySession.recover(primary: settings.optionalData(for: SettingsKeys.repositorySession),
            backup: settings.optionalData(for: SettingsKeys.repositorySessionBackup))
        lastBytes = recovery.source
        lastSession = recovery.source == nil ? nil : recovery.session
        if let corrupt = recovery.corruptPrimary { settings.set(corrupt, for: SettingsKeys.repositorySessionCorrupt) }
        return recovery.session
    }

    mutating func save(_ session: RepositorySession) {
        guard lastSession != session else { return }
        encodingCount += 1
        guard let bytes = try? session.encoded() else { return }
        let backupCorrupt = settings.optionalData(for: SettingsKeys.repositorySessionBackup)
            .map { (try? RepositorySession.decode($0)) == nil } ?? false
        if backupCorrupt {
            // Both copies were unreadable; seed a usable backup now instead
            // of leaving the corrupt one in place indefinitely.
            settings.set(bytes, for: SettingsKeys.repositorySessionBackup)
        } else if let lastBytes, lastBytes != bytes {
            settings.set(lastBytes, for: SettingsKeys.repositorySessionBackup)
        }
        settings.set(bytes, for: SettingsKeys.repositorySession)
        lastBytes = bytes
        lastSession = session
    }

    mutating func clear() {
        for key in [SettingsKeys.repositorySession, SettingsKeys.repositorySessionBackup, SettingsKeys.repositorySessionCorrupt] { settings.remove(key) }
        lastBytes = nil
        lastSession = nil
    }
}
