import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Phase 3: file observation, application-activity and automatic
/// refresh, split from RepositoryStore+Refresh (400-line file limit).
@MainActor
extension RepositoryStore {
    func pauseProjectPreparation() {
        for store in Self.stores.allObjects where store.projectPreparationTask != nil {
            store.projectPreparationVersion = UUID()
            store.projectPreparationTask?.cancel(); store.projectPreparationTask = nil
        }
    }
    func restoreInterruptedOpening() {
        guard let fallback = openingFallback else { return }
        repository = fallback.repository; repositoryURL = fallback.url
        restoreHistorySnapshot(fallback.snapshot)
        if let root = fallback.url { observeRepository(root) }
        openingFallback = nil; openingRepositoryPath = nil; isBusy = false; isRestoringViewState = false
    }
    func observeRepository(_ root: URL) {
        fileRefresh.observe(root, isEnabled: { [weak self] in
            AuvGitPreferences.backgroundRefresh && self?.applicationActive == true && self?.repositoryURL == root
        }, canRefresh: { [weak self] in self?.isBusy == false },
           watchesReflog: { [weak self] in self?.currentHistoryScope.includeRecyclable == true }) { [weak self] scope in
            guard let self else { return }
            if scope.full {
                await self.refreshIfChanged()
            } else if !scope.worktree.isEmpty, let repository = self.repository {
                let relevant = (try? await GitCommandLog.$suppressRoutineReads.withValue(true) {
                    try await repository.relevantWorktreeEvents(scope.worktree)
                }) ?? true
                if relevant, !Task.isCancelled { await self.refreshIfChanged(worktreeOnly: true) }
            }
        }
    }
    func refreshOpeningRepository(_ repository: GitRepository, version: UUID) async -> Bool {
        func isCurrent() -> Bool {
            !Task.isCancelled && openingVersion == version && self.repository === repository
        }
        do {
            let freshFiles = try await repository.status()
            guard isCurrent() else { return false }
            applyFileStatus(freshFiles)
            let state = try await repository.changeState(files: freshFiles)
            guard isCurrent() else { return false }
            let needsComparison = followsCurrentBranch && mode == "workspace" &&
                (state != lastObservedState || displayedDiffIdentity != requestedDiffIdentity)
            if state.history == lastHistoryState { historyRestoreDepth = nil }
            await refresh(knownFiles: freshFiles, knownState: state, opening: true,
                          reuseMetadata: state.history == lastObservedState?.history, loadsWorkspaceComparison: !followsCurrentBranch)
            return isCurrent() && needsComparison
        } catch {
            await handleRepositoryReadFailure(error, repository: repository, opening: true, isCurrent: isCurrent)
            return false
        }
    }
    static func setApplicationActiveForAllStores(_ active: Bool) {
        stores.allObjects.forEach { $0.setApplicationActive(active) }
    }
    static func checkRecentRepositoryRemotes() {
        for store in stores.allObjects where store.persistsSession { store.refreshRecentRepositoryStates() }
    }
    static func pollAllRepositories() async {
        await withTaskGroup(of: Void.self) { group in
            var pending = stores.allObjects.makeIterator()
            for _ in 0..<3 {
                guard let store = pending.next() else { break }
                group.addTask { guard !Task.isCancelled else { return }; await store.pollForChanges() }
            }
            while await group.next() != nil {
                if !Task.isCancelled, let store = pending.next() {
                    group.addTask { guard !Task.isCancelled else { return }; await store.pollForChanges() }
                }
            }
        }
    }
    func setApplicationActive(_ active: Bool) {
        guard applicationActive != active else { return }
        applicationActive = active
        let version = UUID(); activationVersion = version
        activationTask?.cancel(); activationTask = nil
        if !active {
            cancelAutomaticRefresh()
            projectPreparationTask?.cancel()
            fileRefresh.pause()
            return
        }
        // Hidden project sessions catch up when selected or polled. Activating
        // the app must not start a full scan of every previously visited project.
        if let workspaceProjects, workspaceProjects.active !== self { return }
        activationTask = Task {
            defer { if activationVersion == version { activationTask = nil } }
            guard !Task.isCancelled, applicationActive, AuvGitPreferences.backgroundRefresh else { return }
            lastPoll = Date(); fileRefresh.markRefreshed()
            await refreshIfChanged()
            guard !Task.isCancelled, applicationActive else { return }
            if persistsSession { prepareRecentProjects() }
        }
    }
    func pollForChanges() async {
        if persistsSession { refreshRecentRepositoryStates() }
        guard applicationActive else { return }
        guard AuvGitPreferences.backgroundRefresh, Date().timeIntervalSince(lastPoll) >= max(30, AuvGitPreferences.pollInterval) else { return }
        lastPoll = Date(); await refreshIfChanged()
    }
    func cancelAutomaticRefresh() {
        guard let task = automaticRefreshTask else { return }
        automaticRefreshVersion = UUID()
        automaticRefreshTask = nil
        task.cancel()
        refreshGate.invalidateAutomaticRead()
    }
    func refreshIfChanged(worktreeOnly: Bool = false) async {
        guard applicationActive, !isBusy, !Task.isCancelled else { return }
        if let task = automaticRefreshTask {
            let requestedRepository = repository?.url
            let needsFullCheck = !worktreeOnly && automaticRefreshWorktreeOnly
            await task.value
            // A HEAD/index event arriving during a content-only read must not
            // disappear merely because that lighter read was already in flight.
            if needsFullCheck, !Task.isCancelled, repository?.url == requestedRepository { await refreshIfChanged() }
            return
        }
        guard let repository, !refreshGate.hasRead(for: repository.url) else { return }
        let generation = UUID(); automaticRefreshVersion = generation
        automaticRefreshWorktreeOnly = worktreeOnly
        // Keep the read cancellable after its filesystem debounce task has finished.
        let task = Task {
            defer { if automaticRefreshVersion == generation { automaticRefreshTask = nil } }
            await performAutomaticRefresh(worktreeOnly: worktreeOnly)
        }
        automaticRefreshTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    func performAutomaticRefresh(worktreeOnly: Bool) async {
        guard applicationActive, let repository, !isBusy, !Task.isCancelled, !refreshGate.hasRead(for: repository.url) else { return }
        let version = repoVersion, readVersion = refreshGate.generation
        let runtimeToken = runtime.captureToken()
        do {
            let (newFiles, state) = try await GitCommandLog.$suppressRoutineReads.withValue(true) {
                let newFiles = try await runtime.status(repository: repository)
                guard applicationActive, !Task.isCancelled, version == repoVersion, readVersion == refreshGate.generation, !isBusy else { throw CancellationError() }
                applyFileStatus(newFiles)
                let state: RepositoryChangeState
                if worktreeOnly, let previous = lastObservedState {
                    state = await repository.worktreeChangeState(files: newFiles, previous: previous)
                } else { state = try await runtime.changeState(repository: repository, files: newFiles) }
                return (newFiles, state)
            }
            let checkRecyclableHistory = !worktreeOnly && currentHistoryScope.includeRecyclable
            // Runtime token: a write or a published refresh since this read
            // started makes its results stale, even if the gate still matches.
            guard applicationActive, !Task.isCancelled, version == repoVersion, readVersion == refreshGate.generation,
                  runtime.isCurrent(runtimeToken),
                  !isBusy, repositoryURL == repository.url,
                  state != lastObservedState || state.history != lastHistoryState || checkRecyclableHistory else { return }
            await refresh(knownFiles: newFiles, knownState: state, reuseMetadata: state.history == lastObservedState?.history,
                          reuseStashes: worktreeOnly && lastObservedState != nil, origin: .automatic,
                          checkRecyclableHistory: checkRecyclableHistory)
        } catch { /* A canceled background read never becomes an operation error. */ }
    }
}
