import Combine
import Foundation
import GitCore

struct RepositorySyncState: Equatable {
    let ahead: Int?
    let behind: Int?
    let conflicts: Int
}

/// Each workspace shares this catalog and its status across sidebar views.
@MainActor
final class RepositorySidebarState: ObservableObject {
    private let settings: SettingsStore
    private let persistsRecents: Bool

    @Published var recentPaths: [String]
    private var ordinaryPaths: Set<String>
    @Published private(set) var changeCounts: [String: Int] = [:]
    @Published private(set) var syncStates: [String: RepositorySyncState] = [:]
    @Published var checkingRemotePath: String?
    @Published private(set) var remoteChecks: [String: RemoteCheck] = [:]

    struct RemoteCheck {
        let date: Date
        let succeeded: Bool
    }

    init(defaults: UserDefaults = .standard, persistsRecents: Bool) {
        self.settings = SettingsStore(defaults: defaults)
        self.persistsRecents = persistsRecents
        recentPaths = settings.value(for: SettingsKeys.recentRepositories)
        ordinaryPaths = Set(settings.value(for: SettingsKeys.ordinaryProjects))
    }

    func registerRecentPaths(_ paths: [String]) -> [String] {
        var registered = recentPaths
        var added: [String] = []
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard !registered.contains(where: { RepositoryLocation.matches(URL(fileURLWithPath: $0), url) }) else { continue }
            registered.append(path)
            added.append(path)
        }
        if recentPaths != registered { recentPaths = registered }
        saveRecents()
        return added
    }

    func removeRecentPath(_ path: String) {
        if recentPaths.contains(path) { recentPaths.removeAll { $0 == path } }
        remoteChecks.removeValue(forKey: path)
        markInitialized(path)
        saveRecents()
    }

    func clearRecents() {
        recentPaths = []
        remoteChecks = [:]
        ordinaryPaths = []
        settings.remove(SettingsKeys.recentRepositories)
        settings.remove(SettingsKeys.ordinaryProjects)
    }

    func isOrdinaryProject(_ path: String) -> Bool { ordinaryPaths.contains(path) }

    func markOrdinaryProject(_ path: String) {
        if ordinaryPaths.insert(path).inserted { saveOrdinaryPaths() }
    }

    func markInitialized(_ path: String) {
        if ordinaryPaths.remove(path) != nil { saveOrdinaryPaths() }
    }

    private func saveOrdinaryPaths() {
        if persistsRecents { settings.set(ordinaryPaths.sorted(), for: SettingsKeys.ordinaryProjects) }
    }

    private func saveRecents() {
        if persistsRecents { settings.set(recentPaths, for: SettingsKeys.recentRepositories) }
    }

    func updateChangeCount(_ count: Int, path: String) {
        guard changeCounts[path] != count else { return }
        changeCounts[path] = count
    }

    func updateSyncState(_ state: RepositorySyncState, path: String) {
        guard syncStates[path] != state else { return }
        syncStates[path] = state
    }

    func recordRemoteCheck(path: String, date: Date, succeeded: Bool) {
        remoteChecks[path] = RemoteCheck(date: date, succeeded: succeeded)
    }
}
