import SwiftUI
import GitCore

/// Sidebar highlighting navigates commits independently of checked history scope.
/// Every selectable row navigates — HEAD, branches (checked or not), tags,
/// stashes and recyclable commits — without changing the checked scope.
@MainActor
final class LogBranchSelection: ObservableObject {
    @Published private(set) var navigationGeneration = UUID()
    private var task: Task<Void, Never>?

    func cancel() { task?.cancel(); task = nil }

    func reset() {
        cancel()
        navigationGeneration = UUID()
    }

    /// Whether a sidebar reference can be navigated to. Scope membership is
    /// deliberately not required: highlighting and checking are independent.
    static func isNavigable(_ reference: String, branches: [GitBranch]) -> Bool {
        reference == "HEAD" || reference == HistoryBranchScope.recyclable
            || reference.hasPrefix("refs/tags/") || reference.hasPrefix("$stash:")
            || branches.contains { HistoryBranchScope.branchRef($0) == reference }
    }

    @discardableResult
    func select(_ references: Set<String>, in store: RepositoryStore) -> Task<Void, Never>? {
        cancel()
        guard references.count == 1, let reference = references.first,
              !store.isBusy, !store.isRestoringViewState,
              Self.isNavigable(reference, branches: store.branches),
              let repository = store.repository else { return nil }
        let scope = store.currentHistoryScope
        let previousSelection = store.selectedCommit
        let navigation = store.historyNavigationGeneration
        let request = Task { [weak self, weak store] in
            // List can publish intermediate selections while reconciling a range.
            await Task.yield()
            guard !Task.isCancelled else { return }
            do {
                let commit: GitCommit?
                if reference == HistoryBranchScope.recyclable {
                    if let hash = try await repository.recyclableCommitHashes().first {
                        commit = try await repository.log(limit: 1, ref: hash).first
                    } else { commit = nil }
                } else if reference.hasPrefix("$stash:") {
                    commit = try await repository.log(limit: 1, ref: String(reference.dropFirst("$stash:".count))).first
                } else {
                    commit = try await repository.log(limit: 1, ref: reference).first
                }
                guard let commit,
                      !Task.isCancelled, let self, let store,
                      store.repository === repository, !store.isRestoringViewState,
                      store.currentHistoryScope == scope,
                      store.historyNavigationGeneration == navigation,
                      store.selectedCommit == previousSelection else { return }
                if !store.commits.contains(where: { $0.hash == commit.hash }) { store.commits.append(commit) }
                store.selectedCommit = commit.hash
                // Scroll only the commit list; keep sidebar range and filter intact.
                self.navigationGeneration = UUID()
            } catch {
                guard !Task.isCancelled, let store, store.repository === repository,
                      store.currentHistoryScope == scope,
                      store.historyNavigationGeneration == navigation else { return }
                store.report(error)
            }
        }
        task = request
        return request
    }

    deinit { task?.cancel() }
}
