import Combine

struct RepositorySyncState: Equatable {
    let ahead: Int?
    let behind: Int?
    let conflicts: Int
}

/// Each workspace shares these values across all of its sidebar views.
@MainActor
final class RepositorySidebarMetrics: ObservableObject {
    @Published private(set) var changeCounts: [String: Int] = [:]
    @Published private(set) var syncStates: [String: RepositorySyncState] = [:]

    func updateChangeCount(_ count: Int, path: String) {
        guard changeCounts[path] != count else { return }
        changeCounts[path] = count
    }

    func updateSyncState(_ state: RepositorySyncState, path: String) {
        guard syncStates[path] != state else { return }
        syncStates[path] = state
    }
}
