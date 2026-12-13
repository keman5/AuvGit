import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Stash state cluster split out of RepositoryStore. @Observable
/// (macOS 14); the store facade keeps the original name. Live field
/// only: stashes are re-read from Git, never session-persisted.
@MainActor
@Observable
final class StashState {
    var stashes: [GitStash] = [] {
        willSet { notifyChange() }
    }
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
    var stashes: [GitStash] {
        get { stashState.stashes }
        set { stashState.stashes = newValue }
    }
}
