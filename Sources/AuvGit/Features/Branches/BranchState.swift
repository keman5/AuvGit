import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Branch state cluster split out of RepositoryStore. @Observable
/// (macOS 14); the store facade keeps the original names. Live fields
/// only: branch state is re-read from Git, never session-persisted.
@MainActor
@Observable
final class BranchState {
    var branches: [GitBranch] = [] {
        willSet { notifyChange() }
        didSet { branchesChanged.send(branches) }
    }
    var branch = "" {
        willSet { notifyChange() }
    }
    /// Combine bridge for non-SwiftUI consumers that used the old
    /// published publisher for branches.
    @ObservationIgnored let branchesChanged = PassthroughSubject<[GitBranch], Never>()
    /// Transitional bridge: set by RepositoryStore to forward cluster
    /// mutations to its objectWillChange synchronously, matching the old
    /// published-property invalidation timing for non-body consumers
    /// (WorkspaceProjects forwarding, App commands, creation runner).
    /// Remove once every consumer observes its cluster directly.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    func notifyChange() { onChange?() }
}

@MainActor
extension RepositoryStore {
    var branches: [GitBranch] {
        get { branchState.branches }
        set { branchState.branches = newValue }
    }
    var branch: String {
        get { branchState.branch }
        set { branchState.branch = newValue }
    }
}
