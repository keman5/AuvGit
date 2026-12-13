import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Phase 3 of the architecture refactor (docs/architecture/refactor-plan.md):
/// RepositoryStore method cluster extracted from AuvGitApp.swift; behavior unchanged.
@MainActor
extension RepositoryStore {
    func refreshAfterRepositoryChange(at url: URL) async {
        guard let repositoryURL, RepositoryLocation.matches(repositoryURL, url), !isBusy else { return }
        // A refresh already reading the old refs must not swallow the write notification.
        cancelAutomaticRefresh()
        refreshGate.invalidate()
        await refresh()
    }
    func refresh(knownFiles: [GitFile]? = nil, knownState: RepositoryChangeState? = nil, opening: Bool = false, reuseMetadata: Bool = false, reuseStashes: Bool = false,
                 loadsWorkspaceComparison: Bool = true, origin: RepositoryRefreshGate.Origin = .explicit,
                 checkRecyclableHistory: Bool = true,
                 onFileStatus: ((RepositoryStore) -> Void)? = nil) async {
        await performRefresh(knownFiles: knownFiles, knownState: knownState, opening: opening,
                             reuseMetadata: reuseMetadata, reuseStashes: reuseStashes,
                             loadsWorkspaceComparison: loadsWorkspaceComparison, origin: origin,
                             checkRecyclableHistory: checkRecyclableHistory, onFileStatus: onFileStatus)
        // Replay an explicit refresh that arrived during this read.
        while let repository, !isBusy, !Task.isCancelled,
              refreshGate.consumePendingExplicitRefresh(for: repository.url) {
            await performRefresh()
        }
    }
    func performRefresh(knownFiles: [GitFile]? = nil, knownState: RepositoryChangeState? = nil, opening: Bool = false, reuseMetadata: Bool = false, reuseStashes: Bool = false,
                 loadsWorkspaceComparison: Bool = true, origin: RepositoryRefreshGate.Origin = .explicit,
                 checkRecyclableHistory: Bool = true,
                 onFileStatus: ((RepositoryStore) -> Void)? = nil) async {
        guard let repository, (!isBusy || opening), let refreshVersion = refreshGate.begin(for: repository.url, origin: origin) else { return }
        let version = repoVersion
        runtime.bind(to: repository.url)
        let runtimeToken = runtime.captureToken()
        defer { refreshGate.finish(refreshVersion) }
        func isCurrent() -> Bool {
            !Task.isCancelled && version == repoVersion && refreshGate.generation == refreshVersion && self.repository === repository
        }
        do {
            async let newFiles: [GitFile] = { if let knownFiles { return knownFiles }; return try await repository.status() }()
            let cachedBranches = branches, cachedBranch = branch, cachedRemotes = remoteNames
            async let newBranches = reuseMetadata ? cachedBranches : try await repository.branches()
            async let newRemotes = reuseMetadata ? cachedRemotes : try await repository.remoteNames()
            async let newBranch = reuseMetadata ? cachedBranch : try await repository.currentBranch()
            let cachedStashes = stashes
            async let newStashes = reuseStashes ? cachedStashes : try await repository.stashes()
            async let syncRead = runtime.upstreamDivergence(repository: repository)
            let fileStatus = try await newFiles
            guard isCurrent() else { return }
            applyFileStatus(fileStatus)
            onFileStatus?(self)
            async let stateRead: RepositoryChangeState = { if let knownState { return knownState }; return try await repository.changeState(files: fileStatus) }()
            let cachedDiffIsCurrent = opening && knownState == lastObservedState && displayedDiffIdentity == requestedDiffIdentity
            let shouldLoadWorkspaceDiff = loadsWorkspaceComparison && mode == "workspace" && !cachedDiffIsCurrent
            async let workspaceDiff: Void = shouldLoadWorkspaceDiff ? loadDiff() : ()
            guard isCurrent() else { return }
            sidebarState.updateChangeCount(fileStatus.count, path: repository.url.path)
            let result = try await (fileStatus, newBranches, newBranch, newStashes, newRemotes)
            guard isCurrent() else { return }
            if branches != result.1 { branches = result.1 }
            if !reuseMetadata, auxiliaryHistoryBranch != nil,
               HistoryAuxiliaryBranch.validated(auxiliaryHistoryBranch, branches: result.1) == nil {
                auxiliaryHistoryBranch = nil
                lastHistoryState = nil
            }
            if remoteNames != result.4 { remoteNames = result.4 }
            if branch != result.2 { branch = result.2 }
            if stashes != result.3 {
                lastHistoryState = nil
                if followsCurrentBranch { resetMainHistorySelection() }
                else if let selectedCommit, stashes.contains(where: { $0.hash == selectedCommit }), !result.3.contains(where: { $0.hash == selectedCommit }) {
                    self.selectedCommit = nil
                    clearHistoryFileSelection()
                    historyStashHash = nil; historyStashRef = nil; selectFirstHistoryCommit = true
                }
                stashes = result.3; checkedHistoryRefs = nil
            }
            setStatus("Refreshed · %@ changes · %@ staged", arguments: [String(files.count), String(stagedCount)])
            let observedState = try await stateRead
            guard isCurrent() else { return }
            repositoryOperation = observedState.operation
            rebaseEditStop = observedState.rebaseEditStop == true
            recreatableConflicts = observedState.recreatableConflicts ?? []
            if followsCurrentBranch, !reuseMetadata {
                let head = result.2 + "|" + ((try? await repository.workflowRevision("HEAD")) ?? "")
                guard isCurrent() else { return }
                if lastMainHistoryHead != head {
                    lastMainHistoryHead = head; resetMainHistorySelection()
                }
            }
            if usesCheckedHistoryScope { configureCheckedHistoryRefs() }
            var reloadHistory = lastHistoryState != observedState.history
            let query = currentHistoryScope
            if !reloadHistory, checkRecyclableHistory, query.includeRecyclable {
                let references = try await repository.historyReferenceState(includeRecyclable: true)
                guard isCurrent() else { return }
                reloadHistory = query == currentHistoryScope && loadedHistoryPageSource != HistoryPageSource(query: query, references: references)
            }
            if reloadHistory {
                if await loadHistory(reset: true), isCurrent() { lastHistoryState = observedState.history }
            }
            guard isCurrent() else { return }
            if opening, reuseMetadata, followsCurrentBranch, lastHistoryState == observedState.history { await loadCommitFiles() }
            if isHistoryDiff, opening || observedState != lastObservedState {
                if historyUsesLocalEndpoints { await loadCommitFiles() }
                else { await loadDiff() }
            }
            if isCurrent() { lastObservedState = observedState }
            let divergence = await syncRead
            guard isCurrent() else { return }
            let syncState = RepositorySyncState(ahead: divergence?.ahead, behind: divergence?.behind, conflicts: result.0.filter(\.isConflict).count)
            sidebarState.updateSyncState(syncState, path: repository.url.path)
            await workspaceDiff
            guard isCurrent(), runtime.isCurrent(runtimeToken) else { return }
            workspaceStatusFailure = nil
            runtime.publishSnapshot(repositoryURL: repository.url, branch: branch,
                                    headCommitID: graphHeadCommitID, fileCount: files.count,
                                    stagedCount: stagedCount,
                                    conflictCount: files.filter(\.isConflict).count,
                                    branchCount: branches.count, stashCount: stashes.count,
                                    commitCount: commits.count, changeSet: .full)
        } catch {
            await handleRepositoryReadFailure(error, repository: repository, opening: opening, isCurrent: isCurrent)
        }
    }
    func handleRepositoryReadFailure(_ error: Error, repository: GitRepository, opening: Bool = false,
                                             isCurrent: () -> Bool) async {
        guard !(error is CancellationError), isCurrent() else { return }
        if GitFailureSummary.key(for: error.localizedDescription) == "Git index is corrupt; workspace changes are unavailable.",
           await retainRepositoryWithUnreadableIndex(error, repository: repository, isCurrent: isCurrent) {
            return
        }
        guard isCurrent() else { return }
        if opening { self.repository = nil }
        report(error)
    }
    func retainRepositoryWithUnreadableIndex(_ error: Error, repository: GitRepository,
                                                     isCurrent: () -> Bool) async -> Bool {
        async let refs = repository.branches()
        async let head = repository.currentBranch()
        async let stashList = repository.stashes()
        async let remotes = repository.remoteNames()
        guard let metadata = try? await (refs, head, stashList, remotes), isCurrent() else { return false }
        branches = metadata.0; branch = metadata.1; stashes = metadata.2; remoteNames = metadata.3
        applyFileStatus([]); selectedPaths = []; clearDiff()
        workspaceStatusFailure = error.localizedDescription
        await loadHistory(reset: true)
        guard isCurrent() else { return false }
        report(error)
        return true
    }
    nonisolated static func repositoryRootIsMissing(_ url: URL) -> Bool {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if attributes[.type] as? FileAttributeType != .typeDirectory && attributes[.type] as? FileAttributeType != .typeSymbolicLink { return true }
            _ = try FileManager.default.attributesOfItem(atPath: url.appendingPathComponent(".git").path)
            return false
        } catch {
            let error = error as NSError
            return error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code)
                || error.domain == NSPOSIXErrorDomain && [Int(ENOENT), Int(ENOTDIR)].contains(error.code)
        }
    }
    func removeRecentRepository(_ path: String) {
        guard !isBusy, workspaceProjects?.isBusy(path: path) != true else { return }
        let stores = workspaceProjects?.sessions ?? [self]
        // Every session participates in persistence; stale tabs must not resurrect a removed project.
        sidebarState.removeRecentPath(path)
        for store in stores {
            store.openRepositories.removeAll { $0 == path }
            if store.unavailableRepository?.path == path { store.unavailableRepository = nil }
        }
        unavailableRepository = nil
        for store in stores { store.closeRepositoryTab(path) }
        flushSession()
        presentationCache?.remove(repository: URL(fileURLWithPath: path))
    }
    func applyFileStatus(_ newFiles: [GitFile]) {
        if files != newFiles { files = newFiles; filesGeneration = UUID() }
        let surviving = selectedPaths.intersection(Set(newFiles.map(\.path)))
        if surviving != selectedPaths { selectedPaths = surviving }
        if isRestoringViewState, selectedPaths.isEmpty {
            let showHidden = SettingsStore.shared.value(for: SettingsKeys.workspaceShowHiddenFiles)
            if let first = filteredFiles.filter({ showHidden || !WorkspaceStatusFilter.isHiddenPath($0.path) })
                .min(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) {
                selectedPaths = [first.path]
                automaticallySelectedPath = first.path
                stagedDiff = first.isStaged && !first.isUnstaged
            }
        }
        if isRestoringViewState { initialWorkspaceSelectionReady = true }
    }
    /// Re-selecting the current repository updates its files without reopening its history.
    func refreshFileStatus(paths: [String]? = nil) async {
        await performRefreshFileStatus(paths: paths)
        // Replay an explicit refresh that arrived while this read held the
        // gate; refresh() alone cannot, because its replay check runs
        // before this read finishes.
        while let repository, !isBusy, !Task.isCancelled,
              refreshGate.consumePendingExplicitRefresh(for: repository.url) {
            await performRefresh()
        }
    }
    func performRefreshFileStatus(paths: [String]? = nil) async {
        guard let repository, !isBusy, let refreshVersion = refreshGate.begin(for: repository.url) else { return }
        let version = repoVersion
        defer { refreshGate.finish(refreshVersion) }
        func isCurrent() -> Bool {
            !Task.isCancelled && version == repoVersion && refreshGate.generation == refreshVersion && self.repository === repository
        }
        do {
            let updated = try await repository.status(paths: paths)
            let newFiles: [GitFile]
            if let paths {
                let scope = Set(paths + updated.map(\.path) + updated.compactMap(\.originalPath))
                func includes(_ path: String) -> Bool {
                    var prefix = path[...]
                    while true {
                        if scope.contains(String(prefix)) { return true }
                        guard let slash = prefix.lastIndex(of: "/") else { return false }
                        prefix = prefix[..<slash]
                    }
                }
                // A local index write changes only these paths. Keep other rows
                // stable; filesystem events/polling still validate the full tree.
                newFiles = (files.filter { !includes($0.path) && !($0.originalPath.map(includes) ?? false) } + updated)
                    .sorted { $0.path < $1.path }
            } else { newFiles = updated }
            guard isCurrent() else { return }
            applyFileStatus(newFiles)
            let state = try await repository.changeState(files: newFiles)
            guard isCurrent() else { return }
            repositoryOperation = state.operation
            rebaseEditStop = state.rebaseEditStop == true
            recreatableConflicts = state.recreatableConflicts ?? []
            if workspaceStatusFailure != nil { workspaceStatusFailure = nil; errorMessage = nil }
            sidebarState.updateChangeCount(newFiles.count, path: repository.url.path)
            let previous = sidebarState.syncStates[repository.url.path]
            let sync = RepositorySyncState(ahead: previous?.ahead, behind: previous?.behind, conflicts: newFiles.filter(\.isConflict).count)
            sidebarState.updateSyncState(sync, path: repository.url.path)
            setStatus("Refreshed · %@ changes · %@ staged", arguments: [String(files.count), String(stagedCount)])
            if state != lastObservedState {
                if isHistoryDiff && historyUsesLocalEndpoints { await loadCommitFiles() }
                else { await loadDiff() }
            }
            if isCurrent(), state.history == lastHistoryState { lastObservedState = state }
            if isCurrent() {
                runtime.publishSnapshot(repositoryURL: repository.url, branch: branch,
                                        headCommitID: graphHeadCommitID, fileCount: files.count,
                                        stagedCount: stagedCount,
                                        conflictCount: files.filter(\.isConflict).count,
                                        branchCount: branches.count, stashCount: stashes.count,
                                        commitCount: commits.count,
                                        changeSet: RefreshChangeSet(domains: [.files, .staging], paths: paths))
            }
        } catch {
            await handleRepositoryReadFailure(error, repository: repository, isCurrent: isCurrent)
        }
    }
}
