import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Phase 3: session capture/restore and tab closing, split from
/// AuvGitApp.swift (400-line file limit).
@MainActor
extension RepositoryStore {
    /// A Log window owns this transient store, not the main workspace session.
    func closeTransientSession() {
        guard !persistsSession else { return }
        cancelBranchSwitchPreparation()
        cancelAutomaticRefresh()
        projectPreparationTask?.cancel(); projectPreparationTask = nil
        recentSyncTask?.cancel(); recentSyncTask = nil
        activationTask?.cancel(); activationTask = nil
        openingTask?.cancel(); openingTask = nil; openingVersion = UUID()
        fileRefresh.stop()
        searchTask?.cancel(); searchTask = nil
        historyTask?.cancel(); historyTask = nil; detailTask?.cancel(); detailTask = nil
        diffTask?.cancel(); diffTask = nil
        repoVersion = UUID(); historyVersion = UUID(); detailVersion = UUID(); diffVersion = UUID()
        accessedURL?.stopAccessingSecurityScopedResource(); accessedURL = nil
        repository = nil; repositoryURL = nil; localUnpushedCommitHashes = nil; recentCommitMessages = []
    }
    func captureViewState() -> RepositoryViewState {
        var value = RepositoryViewState()
        value.commitMessage = commitMessage; value.amend = amend; value.historySearch = historySearch; value.historyAuthor = historyAuthor
        value.historyPath = historyPath; value.historyRef = historyRef; value.selectedPaths = selectedPaths
        value.displaysHistorySelection = displaysHistorySelection
        value.selectedHistoryIDs = selectedHistoryIDs; value.historyComparisonRange = historyComparisonRange; value.auxiliaryHistoryBranch = auxiliaryHistoryBranch
        value.selectedCommit = selectedCommit; value.selectedCommitPath = selectedCommitPath; value.mode = mode; value.fileFilter = fileFilter
        value.stagedDiff = stagedDiff; value.ignoreWhitespace = ignoreWhitespace
        return value
    }
    /// Persisted fields across all clusters (history/selection/workspace/
    /// diff) report synchronously and uncoalesced on stateClusterChanges
    /// via each cluster's onSessionChange; live fields never reach it.
    /// Subscribing replays nothing.
    var sessionChanges: AnyPublisher<Void, Never> {
        stateClusterChanges.eraseToAnyPublisher()
    }
    func requestSessionSave() { sessionSaveRequests.send() }
    func flushSession(force: Bool = false) {
        if !persistsSession, let owner = workspaceProjects?.sessions.first, owner !== self {
            owner.flushSession(force: force)
            return
        }
        // Closing the last repository must persist the empty session even
        // when restoration is off, or re-enabling it revives the old one.
        guard persistsSession, !isRestoringViewState,
              force || repositoryURL != nil || AuvGitPreferences.restoreRepositories else { return }
        if let path = repositoryURL?.path { session.repositories[path] = captureViewState() }
        if let workspaceProjects {
            for store in workspaceProjects.sessions where !store.isRestoringViewState {
                if let path = store.repositoryURL?.path { session.repositories[path] = store.captureViewState() }
            }
            session.openRepositories = Array(Set(workspaceProjects.sessions.flatMap(\.openRepositories))).sorted()
            session.activeRepository = workspaceProjects.active.repositoryURL?.path
        } else {
            session.openRepositories = openRepositories
            session.activeRepository = repositoryURL?.path ?? (openRepositories.isEmpty ? nil : session.activeRepository)
        }
        sessionPersistence.save(session)
    }
    func applyViewState(_ value: RepositoryViewState) {
        commitMessage = value.commitMessage; amend = value.amend; historySearch = value.historySearch; historyAuthor = value.historyAuthor
        historyPath = followsCurrentBranch ? nil : value.historyPath; historyRef = followsCurrentBranch ? nil : value.historyRef; selectedPaths = value.selectedPaths
        displaysHistorySelection = followsCurrentBranch ? false : value.displaysHistorySelection ?? false
        selectedHistoryIDs = value.selectedHistoryIDs ?? Set(value.selectedCommit.map { [$0] } ?? []); historyComparisonRange = value.historyComparisonRange; auxiliaryHistoryBranch = value.auxiliaryHistoryBranch
        selectedCommit = value.selectedCommit; selectedCommitPath = value.selectedCommitPath; mode = persistsSession ? "workspace" : value.mode; fileFilter = value.fileFilter
        stagedDiff = value.stagedDiff; ignoreWhitespace = value.ignoreWhitespace
        if followsCurrentBranch { normalizeJournalSelection() }
        else if usesCheckedHistoryScope { normalizeLogSelection() }
    }
    func closeRepositoryTab(_ path: String) {
        guard !isBusy else { return }
        if repositoryURL?.path == path { session.repositories[path] = captureViewState() }
        historyMemoryCache.removeValue(forKey: path)
        openRepositories.removeAll { $0 == path }
        guard repositoryURL?.path == path else { flushSession(force: true); return }
        cancelAutomaticRefresh()
        refreshGate.invalidate()
        repoVersion = UUID(); historyVersion = UUID(); detailVersion = UUID(); diffVersion = UUID()
        historyTask?.cancel(); detailTask?.cancel(); diffTask?.cancel()
        fileRefresh.stop(); repository = nil; repositoryURL = nil
        files = []; commits = []; localUnpushedCommitHashes = nil; branches = []; remoteNames = []; stashes = []; selectedPaths = []
        selectedCommit = nil
        clearHistoryFileSelection()
        commitMessage = ""; amend = false; recentCommitMessages = []; accessedURL?.stopAccessingSecurityScopedResource(); accessedURL = nil
        let candidates = Array(openRepositories.reversed()); session.activeRepository = candidates.first; flushSession(force: true)
        guard workspaceProjects == nil || workspaceProjects?.active === self else { return }
        Task {
            for candidate in candidates {
                let url = URL(fileURLWithPath: candidate)
                let rootCheck: @Sendable (URL) -> Bool = Self.repositoryRootIsMissing
                let missing = await Task.detached(priority: .userInitiated) { rootCheck(url) }.value
                guard repository == nil, !isBusy, pendingRepositoryPath == nil,
                      workspaceProjects == nil || workspaceProjects?.active === self else { return }
                if missing { continue }
                await open(url, promptsIfUnavailable: false)
                if (workspaceProjects?.active ?? self).repository != nil { return }
            }
        }
    }
}
