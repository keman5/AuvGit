import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Phase 3: history state cluster split out of RepositoryStore.
/// @Observable (macOS 14); views reading history through the store facade
/// track only these fields, and a view may observe HistoryState alone
/// (see HistoryCommitCountLabel in LogWindow).
@MainActor
@Observable
final class HistoryState {
    var commits: [GitCommit] = [] {
        willSet { notifyChange() }
        didSet { commitsChanged.send(commits) }
    }
    var localUnpushedCommitHashes: Set<String>? {
        willSet { notifyChange() }
    }
    var commitFiles: [GitCommitFile] = [] {
        willSet { notifyChange() }
        didSet { commitFilesChanged.send(commitFiles) }
    }
    var historyNavigationGeneration = UUID() {
        willSet { notifyChange() }
    }
    var historyStashRef: String? {
        willSet { notifyChange() }
    }
    var historyStashHash: String? {
        willSet { notifyChange() }
    }
    var staticPreview: FileComparisonSnapshot? {
        willSet { notifyChange() }
    }
    var graphHeadCommitID: String? {
        willSet { notifyChange() }
    }
    var historySearch = "" {
        willSet { notifyChange(session: true) }
    }
    var historyAuthor = "" {
        willSet { notifyChange(session: true) }
    }
    var showMergedCommits = false {
        willSet { notifyChange() }
    }
    var historyPath: String? {
        willSet { notifyChange(session: true) }
    }
    var historyRef: String? {
        willSet { notifyChange(session: true) }
    }
    var checkedHistoryRefs: Set<String>? {
        willSet { notifyChange() }
    }
    var historyPinnedCommit: String? {
        willSet { notifyChange() }
    }
    var loadingHistory = false {
        willSet { notifyChange() }
    }
    var hasMore = false {
        willSet { notifyChange() }
    }
    var historyFileDetails: (source: HistoryFileSource, untracked: Set<String>)? {
        willSet { notifyChange() }
    }
    var incomingHistory: [GitCommit] = [] {
        willSet { notifyChange() }
    }
    var incomingHistoryHasMore = true {
        willSet { notifyChange() }
    }
    var loadedHistoryPageSource: HistoryPageSource? {
        willSet { notifyChange() }
    }
    var historyRestoreDepth: Int? {
        willSet { notifyChange() }
    }
    var historyLoadedCount = 0 {
        willSet { notifyChange() }
    }
    var lastHistoryState: String? {
        willSet { notifyChange() }
    }
    var selectFirstHistoryCommit = false {
        willSet { notifyChange() }
    }
    /// Combine bridges for non-SwiftUI consumers that used the old
    /// @Published publishers ($commits/$commitFiles); SwiftUI uses
    /// Observation tracking instead.
    @ObservationIgnored let commitsChanged = PassthroughSubject<[GitCommit], Never>()
    @ObservationIgnored let commitFilesChanged = PassthroughSubject<[GitCommitFile], Never>()
    /// Transitional bridge (phase 3): set by RepositoryStore to forward
    /// cluster mutations to its objectWillChange synchronously, matching
    /// the old @Published invalidation timing for non-body consumers.
    /// Remove once every consumer observes its cluster directly.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    /// Session-persisted fields only (historySearch/Author/Path/Ref):
    /// forwarded synchronously, never coalesced, so live history churn
    /// (commits, loading) cannot request session encoding.
    @ObservationIgnored var onSessionChange: (@MainActor () -> Void)?
    func notifyChange(session: Bool = false) {
        onChange?()
        if session { onSessionChange?() }
    }
}

@MainActor
extension RepositoryStore {
    var commits: [GitCommit] {
        get { historyState.commits }
        set { historyState.commits = newValue }
    }
    var localUnpushedCommitHashes: Set<String>? {
        get { historyState.localUnpushedCommitHashes }
        set { historyState.localUnpushedCommitHashes = newValue }
    }
    var commitFiles: [GitCommitFile] {
        get { historyState.commitFiles }
        set { historyState.commitFiles = newValue }
    }
    var historyNavigationGeneration: UUID {
        get { historyState.historyNavigationGeneration }
        set { historyState.historyNavigationGeneration = newValue }
    }
    var historyStashRef: String? {
        get { historyState.historyStashRef }
        set { historyState.historyStashRef = newValue }
    }
    var historyStashHash: String? {
        get { historyState.historyStashHash }
        set { historyState.historyStashHash = newValue }
    }
    var staticPreview: FileComparisonSnapshot? {
        get { historyState.staticPreview }
        set { historyState.staticPreview = newValue }
    }
    var graphHeadCommitID: String? {
        get { historyState.graphHeadCommitID }
        set { historyState.graphHeadCommitID = newValue }
    }
    var historySearch: String {
        get { historyState.historySearch }
        set { historyState.historySearch = newValue }
    }
    var historyAuthor: String {
        get { historyState.historyAuthor }
        set { historyState.historyAuthor = newValue }
    }
    var showMergedCommits: Bool {
        get { historyState.showMergedCommits }
        set { historyState.showMergedCommits = newValue }
    }
    var historyPath: String? {
        get { historyState.historyPath }
        set { historyState.historyPath = newValue }
    }
    var historyRef: String? {
        get { historyState.historyRef }
        set { historyState.historyRef = newValue }
    }
    var checkedHistoryRefs: Set<String>? {
        get { historyState.checkedHistoryRefs }
        set { historyState.checkedHistoryRefs = newValue }
    }
    var historyPinnedCommit: String? {
        get { historyState.historyPinnedCommit }
        set { historyState.historyPinnedCommit = newValue }
    }
    var loadingHistory: Bool {
        get { historyState.loadingHistory }
        set { historyState.loadingHistory = newValue }
    }
    var hasMore: Bool {
        get { historyState.hasMore }
        set { historyState.hasMore = newValue }
    }
    var historyFileDetails: (source: HistoryFileSource, untracked: Set<String>)? {
        get { historyState.historyFileDetails }
        set { historyState.historyFileDetails = newValue }
    }
    var incomingHistory: [GitCommit] {
        get { historyState.incomingHistory }
        set { historyState.incomingHistory = newValue }
    }
    var incomingHistoryHasMore: Bool {
        get { historyState.incomingHistoryHasMore }
        set { historyState.incomingHistoryHasMore = newValue }
    }
    var loadedHistoryPageSource: HistoryPageSource? {
        get { historyState.loadedHistoryPageSource }
        set { historyState.loadedHistoryPageSource = newValue }
    }
    var historyRestoreDepth: Int? {
        get { historyState.historyRestoreDepth }
        set { historyState.historyRestoreDepth = newValue }
    }
    var historyLoadedCount: Int {
        get { historyState.historyLoadedCount }
        set { historyState.historyLoadedCount = newValue }
    }
    var lastHistoryState: String? {
        get { historyState.lastHistoryState }
        set { historyState.lastHistoryState = newValue }
    }
    var selectFirstHistoryCommit: Bool {
        get { historyState.selectFirstHistoryCommit }
        set { historyState.selectFirstHistoryCommit = newValue }
    }
}
