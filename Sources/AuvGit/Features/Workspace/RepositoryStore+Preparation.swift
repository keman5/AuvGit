import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Phase 3: linked-worktree registration, saved-presentation loading
/// and recent-project preparation, split from RepositoryStore+Opening
/// (400-line file limit).
@MainActor
extension RepositoryStore {
    func registerLinkedWorktrees(in repository: GitRepository, opening version: UUID) async {
        func isCurrent() -> Bool {
            !Task.isCancelled && openingVersion == version && self.repository === repository
        }
        guard isCurrent(), let worktrees = try? await repository.worktrees() else { return }
        var linkedPaths: [String] = []
        for worktree in worktrees {
            guard isCurrent() else { return }
            if let linked = await repository.openWorktreeIfAvailable(worktree), linked !== repository {
                linkedPaths.append(linked.url.path)
            }
        }
        if isCurrent() { registerRepositoryPaths(linkedPaths) }
    }

    func loadSavedPresentation(_ url: URL) async -> (snapshot: HistoryMemorySnapshot, tree: [WorkspaceFileNode]?)? {
        guard followsCurrentBranch, let presentationCache, let saved = await presentationCache.load(repository: url),
              !Task.isCancelled else { return nil }
        var viewState = session.repositories[url.path] ?? defaultViewState()
        let request = WorkspaceFilePreparation(repository: url.path, files: saved.files, ignoredPaths: [], filter: viewState.fileFilter,
            filterCase: SettingsStore.shared.value(for: SettingsKeys.preferencesFilterCase), category: .all,
            showHidden: SettingsStore.shared.value(for: SettingsKeys.workspaceShowHiddenFiles),
            showIgnored: false, sort: [.init(column: .path, ascending: true)])
        let prepared: WorkspaceFilePreparation.Result?
        if showsWorkspaceTree, saved.tree != nil, request.showHidden, request.filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // An unfiltered tree already has its rows; the files pane prepares counts and table rows independently.
            prepared = WorkspaceFilePreparationCache.shared.cached(request)
        } else if let hit = WorkspaceFilePreparationCache.shared.cached(request) {
            prepared = hit
        } else {
            // Publish the snapshot first so history/branches/commit layout
            // overlaps file preparation instead of serializing after it.
            // The files pane shows no rows (never the previous repository's)
            // until preparation lands in the cache and its own task picks
            // it up; the duplicate prepare runs on another core.
            Task.detached(priority: .userInitiated) { _ = try? WorkspaceFilePreparationCache.shared.prepare(request) }
            prepared = nil
        }
        guard !Task.isCancelled else { return nil }
        if session.repositories[url.path] == nil {
            viewState.selectedCommit = saved.commits.first?.hash
            if let file = prepared?.rows.first?.file ?? saved.files.first(where: { $0.path == saved.diffFilename }) ?? saved.files.first {
                viewState.selectedPaths = [file.path]
                viewState.stagedDiff = file.isStaged && !file.isUnstaged
            }
        }
        let snapshot = HistoryMemorySnapshot(files: saved.files, filesGeneration: UUID(), branches: saved.branches, remoteNames: saved.remoteNames ?? [], branch: saved.branch,
            stashes: saved.stashes, observedState: saved.observedState, historyState: saved.historyState, mainHistoryHead: saved.mainHistoryHead,
            historyScope: saved.historyScope, commits: saved.commits, loadedCount: saved.loadedCount, hasMore: saved.hasMore,
            localUnpushedCommitHashes: saved.localUnpushedCommitHashes, viewState: viewState, commitFiles: saved.commitFiles,
            diffText: saved.diffText, staticPreview: nil, conflictPreview: nil,
            diffIdentity: saved.diffText.isEmpty ? nil : saved.diffIdentity, diffFilename: saved.diffFilename, diffLeft: saved.diffLeft,
            diffRight: saved.diffRight, diffTitle: saved.diffTitle, diffArguments: saved.diffArguments, retainedBytes: saved.diffText.utf8.count,
            workspaceStatusFailure: saved.workspaceStatusFailure, graphHeadCommitID: saved.graphHeadCommitID)
        return (snapshot, saved.tree)
    }
    func prepareRepositoryView(_ repo: GitRepository, viewState: RepositoryViewState, loadsWorkspaceComparison: Bool, includesTree: Bool,
                                       onFileStatus: ((RepositoryStore) -> Void)? = nil) async throws -> RepositoryStore {
        let prepared = RepositoryStore(persistsSession: false, followsCurrentBranch: followsCurrentBranch, usesCheckedHistoryScope: usesCheckedHistoryScope)
        var completed = false
        defer { if !completed { prepared.closeTransientSession() } }
        prepared.repository = repo; prepared.repositoryURL = repo.url
        prepared.isRestoringViewState = true; prepared.isBusy = true
        prepared.showMergedCommits = showMergedCommits
        prepared.applyViewState(viewState)
        prepared.selectFirstHistoryCommit = followsCurrentBranch
        await prepared.refresh(opening: true, loadsWorkspaceComparison: loadsWorkspaceComparison, onFileStatus: onFileStatus)
        if !followsCurrentBranch, let hash = prepared.selectedCommit,
           (try? await repo.workflowRevision(hash)) != nil {
            let path = prepared.selectedCommitPath
            await prepared.loadCommitFiles()
            if let path, prepared.commitFiles.contains(where: { $0.path == path }) {
                prepared.selectedCommitPath = path; await prepared.loadDiff()
            }
        }
        try Task.checkCancellation()
        guard prepared.repository != nil else { throw GitError(prepared.errorMessage ?? "Could not open repository") }
        let request = WorkspaceFilePreparation(repository: repo.url.path, files: prepared.files, ignoredPaths: [], filter: prepared.fileFilter,
            filterCase: SettingsStore.shared.value(for: SettingsKeys.preferencesFilterCase), category: .all,
            showHidden: SettingsStore.shared.value(for: SettingsKeys.workspaceShowHiddenFiles),
            showIgnored: false, sort: [.init(column: .path, ascending: true)])
        let rows = Task.detached(priority: .userInitiated) { try WorkspaceFilePreparationCache.shared.prepare(request) }
        _ = await withTaskCancellationHandler { try? await rows.value } onCancel: { rows.cancel() }
        try Task.checkCancellation()
        if includesTree, prepared.workspaceStatusFailure == nil {
            let nodes = try await repo.workspaceTree()
            try Task.checkCancellation()
            WorkspaceTreeCache.shared.store(nodes, for: repo.url.path)
        }
        completed = true
        return prepared
    }
    @discardableResult
    func prepareRecentProjects() -> Task<Void, Never>? {
        guard followsCurrentBranch, applicationActive else { return nil }
        if let task = projectPreparationTask { return task }
        var seen = Set<String>()
        let paths = Array((Array(openRepositories.reversed()) + recentPaths)
            .filter { $0 != repositoryURL?.path && seen.insert($0).inserted }.prefix(3))
        let preparationVersion = UUID(); projectPreparationVersion = preparationVersion
        projectPreparationTask = Task(priority: .utility) { [self] in
            defer { if projectPreparationVersion == preparationVersion { projectPreparationTask = nil } }
            // Let foreground presentation settle; optional work has a small idle budget.
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            let deadline = ContinuousClock.now + .seconds(3)
            let budgetTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(until: deadline) } catch { return }
                guard let self, projectPreparationVersion == preparationVersion else { return }
                projectPreparationTask?.cancel()
            }
            defer { budgetTask.cancel() }
            @MainActor func mayPrepare() -> Bool {
                let foreground = workspaceProjects?.active ?? self
                return !Task.isCancelled && projectPreparationVersion == preparationVersion && applicationActive
                    && !foreground.isBusy && foreground.pendingRepositoryPath == nil && ContinuousClock.now < deadline
            }
            @MainActor func mayPrepare(_ path: String) -> Bool {
                mayPrepare() && path != repositoryURL?.path && (recentPaths.contains(path) || openRepositories.contains(path))
            }
            // Load every saved presentation before a slow Git read or comparison can delay another project.
            for path in paths where path != repositoryURL?.path && historyMemoryCache[path] == nil {
                guard mayPrepare() else { return }
                guard mayPrepare(path) else { continue }
                if let saved = await loadSavedPresentation(URL(fileURLWithPath: path)),
                   mayPrepare(path), historyMemoryCache[path] == nil {
                    storeHistorySnapshot(saved.snapshot, for: path, treeIfMissing: saved.tree, persist: false)
                }
            }
            for path in paths {
                guard mayPrepare() else { return }
                guard mayPrepare(path), historyMemoryCache[path] == nil else { continue }
                let url = URL(fileURLWithPath: path)
                let rootCheck: @Sendable (URL) -> Bool = Self.repositoryRootIsMissing
                let missing = await Task.detached(priority: .utility) { rootCheck(url) }.value
                guard !missing, mayPrepare(path) else { continue }
                do {
                    try await GitCommandLog.$suppressRoutineReads.withValue(true) {
                        let repo = try await GitRepository.open(url)
                        guard mayPrepare(path), RepositoryLocation.matches(repo.url, url) else { return }
                        let prepared = try await prepareRepositoryView(repo, viewState: session.repositories[path] ?? defaultViewState(), loadsWorkspaceComparison: false, includesTree: false)
                        defer { prepared.closeTransientSession() }
                        guard mayPrepare(path), historyMemoryCache[path] == nil else { return }
                        storeHistorySnapshot(prepared.currentHistorySnapshot(), for: path)
                    }
                } catch { /* Inactive project reads never interrupt the current project. */ }
                await Task.yield()
            }
            // Fill optional previews only after all primary lists can already switch.
            for path in paths.prefix(1) {
                guard mayPrepare(path), let snapshot = historyMemoryCache[path],
                      snapshot.workspaceStatusFailure == nil else { continue }
                do {
                    try await GitCommandLog.$suppressRoutineReads.withValue(true) {
                        let repo = GitRepository(url: URL(fileURLWithPath: path))
                        let prepared = RepositoryStore(persistsSession: false, followsCurrentBranch: followsCurrentBranch, usesCheckedHistoryScope: usesCheckedHistoryScope)
                        defer { prepared.closeTransientSession() }
                        prepared.repository = repo; prepared.repositoryURL = repo.url
                        prepared.restoreHistorySnapshot(snapshot)
                        if prepared.displayedDiffIdentity == nil { await prepared.loadDiff() }
                        guard mayPrepare(path) else { return }
                        let tree: [WorkspaceFileNode]?
                        if WorkspaceTreeCache.shared.nodes(for: path) == nil {
                            tree = try await repo.workspaceTree()
                        } else {
                            tree = nil
                        }
                        guard mayPrepare(path) else { return }
                        storeHistorySnapshot(prepared.currentHistorySnapshot(), for: path, treeIfMissing: tree)
                    }
                } catch { /* Optional previews do not prevent list presentation. */ }
            }
        }
        return projectPreparationTask
    }
}
