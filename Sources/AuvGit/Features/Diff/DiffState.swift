import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Diff state cluster split out of RepositoryStore. @Observable
/// (macOS 14); the store facade keeps the original names for fields
/// with external consumers. The revision/title internals
/// (diffRevisionFilename/diffLeftRevision/diffRightRevision/
/// diffTitleKey/diffTitleArguments) had no consumers outside store
/// extensions, so their facades are removed: internal code reads
/// diffState directly. Persisted fields (stagedDiff/ignoreWhitespace)
/// report on the session channel; live fields never touch it.
@MainActor
@Observable
final class DiffState {
    var stagedDiff = false {
        willSet { notifyChange(session: true) }
    }
    var ignoreWhitespace = false {
        willSet { notifyChange(session: true) }
    }
    var diffRevisionFilename: String? {
        willSet { notifyChange() }
    }
    var diffLeftRevision: String? {
        willSet { notifyChange() }
    }
    var diffRightRevision: String? {
        willSet { notifyChange() }
    }
    var diffText = "" {
        willSet { notifyChange() }
    }
    var conflictPreview: FileComparisonSnapshot? {
        willSet { notifyChange() }
    }
    var diffTitleKey = "Select a file to view changes" {
        willSet { notifyChange() }
    }
    var diffTitleArguments: [String] = [] {
        willSet { notifyChange() }
    }
    var loadingDiff = false {
        willSet { notifyChange() }
    }
    /// Transitional bridge: set by RepositoryStore to forward cluster
    /// mutations to its objectWillChange synchronously, matching the old
    /// published-property invalidation timing for non-body consumers
    /// (WorkspaceProjects forwarding, App commands, creation runner).
    /// Remove once every consumer observes its cluster directly.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    /// Session-persisted fields only: forwarded synchronously, never
    /// coalesced, so live churn cannot request session encoding.
    @ObservationIgnored var onSessionChange: (@MainActor () -> Void)?
    func notifyChange(session: Bool = false) {
        onChange?()
        if session { onSessionChange?() }
    }
}

@MainActor
extension RepositoryStore {
    var stagedDiff: Bool {
        get { diffState.stagedDiff }
        set { diffState.stagedDiff = newValue }
    }
    var ignoreWhitespace: Bool {
        get { diffState.ignoreWhitespace }
        set { diffState.ignoreWhitespace = newValue }
    }
    var diffText: String {
        get { diffState.diffText }
        set { diffState.diffText = newValue }
    }
    var conflictPreview: FileComparisonSnapshot? {
        get { diffState.conflictPreview }
        set { diffState.conflictPreview = newValue }
    }
    var loadingDiff: Bool {
        get { diffState.loadingDiff }
        set { diffState.loadingDiff = newValue }
    }
    var diffLeftRevisionTitle: String? { formattedRevisionTitle(diffState.diffLeftRevision) }
    var diffRightRevisionTitle: String? { formattedRevisionTitle(diffState.diffRightRevision) }
    func formattedRevisionTitle(_ revision: String?) -> String? {
        guard let revision, let name = diffState.diffRevisionFilename else { return nil }
        let title: String
        switch revision {
        case "$index": title = L10n.text("index", table: "Files")
        case "$worktree": title = L10n.text("workspace", table: "Files")
        case "$empty": title = historyRefinementText("Empty tree")
        default: title = revision
        }
        return name + " - " + title
    }
    var diffTitle: String { L10n.text(diffState.diffTitleKey, arguments: diffState.diffTitleArguments.map { $0 as CVarArg }) }
    func setDiffTitle(_ key: String, arguments: [String] = []) {
        if diffState.diffTitleKey != key { diffState.diffTitleKey = key }
        if diffState.diffTitleArguments != arguments { diffState.diffTitleArguments = arguments }
    }
}
