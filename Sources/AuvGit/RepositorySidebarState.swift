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
    private static let recentKey = "recentRepositories"
    private let defaults: UserDefaults
    private let persistsRecents: Bool

    @Published var recentPaths: [String]
    @Published private(set) var changeCounts: [String: Int] = [:]
    @Published private(set) var syncStates: [String: RepositorySyncState] = [:]

    init(defaults: UserDefaults = .standard, persistsRecents: Bool) {
        self.defaults = defaults
        self.persistsRecents = persistsRecents
        recentPaths = defaults.stringArray(forKey: Self.recentKey) ?? []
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
        saveRecents()
    }

    func clearRecents() {
        recentPaths = []
        defaults.removeObject(forKey: Self.recentKey)
    }

    private func saveRecents() {
        if persistsRecents { defaults.set(recentPaths, forKey: Self.recentKey) }
    }

    func updateChangeCount(_ count: Int, path: String) {
        guard changeCounts[path] != count else { return }
        changeCounts[path] = count
    }

    func updateSyncState(_ state: RepositorySyncState, path: String) {
        guard syncStates[path] != state else { return }
        syncStates[path] = state
    }
}
