import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Remote state cluster split out of RepositoryStore. @Observable
/// (macOS 14); the store facade keeps the original name. Live field
/// only: remote names are re-read from Git, never session-persisted.
/// (Background-sync scheduling state stays on the store: it is plain,
/// non-published bookkeeping, not observed state.)
@MainActor
@Observable
final class RemoteState {
    var remoteNames: [String] = [] {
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
    var remoteNames: [String] {
        get { remoteState.remoteNames }
        set { remoteState.remoteNames = newValue }
    }
}
