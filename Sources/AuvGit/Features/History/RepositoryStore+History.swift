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
    var currentHistoryScope: HistoryQuery {
        let cacheKey = [historySearch, historyAuthor, String(describing: historyPath), String(describing: historyRef),
                        String(describing: historyPinnedCommit), String(describing: historyStashHash),
                        String(showMergedCommits), auxiliaryHistoryBranch ?? ""] + (checkedHistoryRefs?.sorted() ?? [])
        let usesNormalScope = historyPinnedCommit == nil && historyStashHash == nil && historyRef?.hasPrefix("refs/tags/") != true
        let refs: [String]?
        let stashHashes: [String]
        if followsCurrentBranch {
            refs = HistoryAuxiliaryBranch.validated(auxiliaryHistoryBranch, branches: branches).map { ["HEAD", $0] }
            stashHashes = stashes.map(\.hash)
        } else if usesNormalScope {
            refs = checkedHistoryRefs.map { HistoryBranchScope.revisionRefs($0, branches: branches, stashes: stashes) }
            stashHashes = HistoryBranchScope.selectedStashHashes(checkedHistoryRefs ?? [HistoryBranchScope.allStashes], stashes: stashes)
        } else {
            refs = nil
            stashHashes = []
        }
        let ref = followsCurrentBranch ? (HistoryAuxiliaryBranch.validated(auxiliaryHistoryBranch, branches: branches) == nil ? "HEAD" : nil) : (usesNormalScope && checkedHistoryRefs != nil ? nil : (historyPinnedCommit ?? historyRef))
        let incoming = usesNormalScope && historyPath == nil ? visibleHistoryRemoteBranchNames.map { "refs/remotes/" + $0 }.sorted() : nil
        return HistoryQuery(cacheKey: cacheKey, search: historySearch, author: historyAuthor,
                            path: followsCurrentBranch ? nil : historyPath, ref: ref, refs: refs,
                            firstParent: followsCurrentBranch && !showMergedCommits, stashHashes: stashHashes,
                            includeRecyclable: !followsCurrentBranch && usesNormalScope && checkedHistoryRefs?.contains(HistoryBranchScope.recyclable) == true,
                            incomingRefs: incoming,
                            retainsSelectedCommit: !followsCurrentBranch)
    }
    func resetMainHistorySelection() {
        historyRef = nil; historyPath = nil
        if selectedHistoryIDs.isEmpty {
            selectedCommit = nil
            clearHistoryFileSelection()
            selectFirstHistoryCommit = true
        } else { selectFirstHistoryCommit = false }
        historyNavigationGeneration = UUID()
    }
    func cacheCurrentHistory(for path: String) {
        guard lastObservedState != nil || workspaceStatusFailure != nil, !isBusy else { return }
        storeHistorySnapshot(currentHistorySnapshot(), for: path)
    }
    func storeHistorySnapshot(_ snapshot: HistoryMemorySnapshot, for path: String,
                                      treeIfMissing: [WorkspaceFileNode]? = nil, persist: Bool = true) {
        if let treeIfMissing, WorkspaceTreeCache.shared.nodes(for: path) == nil {
            WorkspaceTreeCache.shared.store(treeIfMissing, for: path)
        }
        historyMemoryCache.insert(snapshot, for: path, openPaths: openRepositories, activePath: repositoryURL?.path)
        if persist, followsCurrentBranch, let presentationCache {
            let saved = snapshot.presentation(tree: WorkspaceTreeCache.shared.nodes(for: path))
            presentationCache.save(saved, for: URL(fileURLWithPath: path))
        }
    }
    func currentHistorySnapshot() -> HistoryMemorySnapshot {
        let revisions = [staticPreview, conflictPreview].compactMap { $0 }.flatMap { [$0.head, $0.index, $0.worktree, $0.base, $0.ours, $0.theirs].compactMap { $0 } }
        return HistoryMemorySnapshot(
            files: files, filesGeneration: filesGeneration, branches: branches, remoteNames: remoteNames, branch: branch, stashes: stashes,
            observedState: lastObservedState, historyState: lastHistoryState, mainHistoryHead: lastMainHistoryHead,
            historyScope: loadedHistoryPageSource?.query.cacheKey, commits: commits, incomingCommits: incomingHistory, hasMoreIncoming: incomingHistoryHasMore,
            loadedCount: historyLoadedCount,
            hasMore: hasMore,
            localUnpushedCommitHashes: localUnpushedCommitHashes,
            viewState: captureViewState(), commitFiles: commitFiles,
            diffText: diffText, staticPreview: staticPreview, conflictPreview: conflictPreview,
            diffIdentity: displayedDiffIdentity, diffFilename: diffState.diffRevisionFilename,
            diffLeft: diffState.diffLeftRevision, diffRight: diffState.diffRightRevision,
            diffTitle: diffState.diffTitleKey, diffArguments: diffState.diffTitleArguments,
            retainedBytes: diffText.utf8.count + revisions.reduce(0, { $0 + ($1.data?.count ?? 0) + ($1.text?.utf8.count ?? 0) }),
            workspaceStatusFailure: workspaceStatusFailure, historyFileDetails: historyFileDetails,
            historyPageSource: loadedHistoryPageSource, graphHeadCommitID: graphHeadCommitID
        )
    }
    func restoreHistorySnapshot(_ snapshot: HistoryMemorySnapshot) {
        workspaceStatusFailure = snapshot.workspaceStatusFailure
        if let failure = workspaceStatusFailure { report(GitError(failure)) }
        applyViewState(snapshot.viewState)
        automaticallySelectedPath = nil; initialWorkspaceSelectionReady = true
        checkedHistoryRefs = nil; historyPinnedCommit = nil; historyStashHash = nil; historyStashRef = nil
        commitFiles = snapshot.commitFiles
        historyFileDetails = snapshot.historyFileDetails
        loadingDiff = false; loadingHistory = false; selectFirstHistoryCommit = false
        files = snapshot.files; filesGeneration = snapshot.filesGeneration
        branches = snapshot.branches; remoteNames = snapshot.remoteNames; branch = snapshot.branch; stashes = snapshot.stashes
        repositoryOperation = snapshot.observedState?.operation
        rebaseEditStop = snapshot.observedState?.rebaseEditStop == true
        recreatableConflicts = snapshot.observedState?.recreatableConflicts ?? []
        incomingHistory = snapshot.incomingCommits; incomingHistoryHasMore = snapshot.hasMoreIncoming
        lastObservedState = snapshot.observedState; lastHistoryState = snapshot.historyState; lastMainHistoryHead = snapshot.mainHistoryHead
        if usesCheckedHistoryScope { configureCheckedHistoryRefs() }
        graphHeadCommitID = snapshot.graphHeadCommitID
        commits = snapshot.commits
        historyLoadedCount = snapshot.loadedCount; hasMore = snapshot.hasMore
        localUnpushedCommitHashes = snapshot.localUnpushedCommitHashes
        let query = currentHistoryScope
        loadedHistoryPageSource = snapshot.historyPageSource?.query == query ? snapshot.historyPageSource : nil
        let needsGraphHead = snapshot.graphHeadCommitID == nil && snapshot.historyPageSource == nil && !snapshot.commits.isEmpty
        if needsGraphHead || (loadedHistoryPageSource == nil && (snapshot.historyPageSource != nil || snapshot.historyScope != query.cacheKey)) {
            lastHistoryState = nil
        }
        historyRestoreDepth = snapshot.loadedCount
        let virtualIDs: Set<String> = [HistoryEndpoint.workingTree.id, HistoryEndpoint.index.id]
        let restoredVirtualSelection = !(snapshot.viewState.selectedHistoryIDs ?? []).isDisjoint(with: virtualIDs)
            || snapshot.viewState.selectedCommit.map(virtualIDs.contains) == true
        if usesCheckedHistoryScope && restoredVirtualSelection {
            clearHistoryFileSelection()
        }
        if followsCurrentBranch { normalizeJournalSelection() }
        let obsoleteLogSelection = usesCheckedHistoryScope && restoredVirtualSelection
        let obsoleteJournalPreview = followsCurrentBranch && (snapshot.viewState.displaysHistorySelection == true ||
            snapshot.viewState.historyComparisonRange != nil || snapshot.diffTitle == "%@  /  %@")
        if !obsoleteLogSelection, !obsoleteJournalPreview, snapshot.diffIdentity == requestedDiffIdentity {
            diffText = snapshot.diffText
            staticPreview = snapshot.staticPreview; conflictPreview = snapshot.conflictPreview
            displayedDiffIdentity = snapshot.diffIdentity; diffState.diffRevisionFilename = snapshot.diffFilename
            diffState.diffLeftRevision = snapshot.diffLeft; diffState.diffRightRevision = snapshot.diffRight
            setDiffTitle(snapshot.diffTitle, arguments: snapshot.diffArguments)
        } else {
            clearDiff()
            setDiffTitle("Select a file to view changes")
        }
    }
    func setShowMergedCommits(_ value: Bool) {
        guard showMergedCommits != value else { return }
        showMergedCommits = value
        if persistsSession { SettingsStore.shared.set(value, for: SettingsKeys.historyWorkspaceShowMergedCommits) }
        resetMainHistorySelection()
        Task { await loadHistory(reset: true) }
    }
    func configureCheckedHistoryRefs() {
        guard !followsCurrentBranch, let repositoryURL, checkedHistoryRefs == nil else { return }
        let available = Set(branches.map(HistoryBranchScope.branchRef)).union(stashes.map(HistoryBranchScope.stashRef)).union(["HEAD", HistoryBranchScope.recyclable, HistoryBranchScope.allStashes])
        checkedHistoryRefs = HistoryBranchScope.load(repository: repositoryURL).map { HistoryBranchScope.migrate($0, stashes: stashes).intersection(available) }
            ?? HistoryBranchScope.defaultRefs(branches: branches, branch: branch)
        if let checkedHistoryRefs { HistoryBranchScope.save(checkedHistoryRefs, repository: repositoryURL) }
    }
    func setHistoryBranchChecked(_ ref: String, checked: Bool) {
        configureCheckedHistoryRefs()
        let refs = HistoryBranchScope.setting(ref, checked: checked, in: checkedHistoryRefs ?? [], stashes: stashes)
        checkedHistoryRefs = refs
        if let repositoryURL { HistoryBranchScope.save(refs, repository: repositoryURL) }
        historyStashHash = nil; historyStashRef = nil; historyPath = nil; historyPinnedCommit = nil
        if historyRef?.hasPrefix("refs/tags/") == true { historyRef = ref }
        selectedCommit = nil
        clearHistoryFileSelection()
        // A scope checkbox reloads commits without navigating the reference sidebar.
        selectFirstHistoryCommit = true
        Task { await loadHistory(reset: true) }
    }
    @discardableResult
    func loadHistory(reset: Bool) async -> Bool {
        guard !Task.isCancelled, reset || !loadingHistory else { return false }
        historyTask?.cancel()
        let task = Task { await performLoadHistory(reset: reset) }
        historyTask = task
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    func performLoadHistory(reset requestedReset: Bool) async -> Bool {
        guard !Task.isCancelled, let repository, requestedReset || !loadingHistory else { return false }
        let query = currentHistoryScope
        let version = UUID()
        historyVersion = version
        loadingHistory = true
        defer { if historyVersion == version { loadingHistory = false } }
        func isCurrent() -> Bool {
            !Task.isCancelled && historyVersion == version && self.repository === repository && currentHistoryScope == query
        }
        let requestedCount = requestedReset ? max(AuvGitPreferences.historyPageSize, historyRestoreDepth ?? 0) : AuvGitPreferences.historyPageSize
        do {
            for attempt in 0..<2 {
                let references = try await repository.historyReferenceState(includeRecyclable: query.includeRecyclable)
                guard isCurrent() else { return false }
                let source = HistoryPageSource(query: query, references: references)
                let reset = requestedReset || attempt > 0 || loadedHistoryPageSource != source
                let skip = reset ? 0 : historyLoadedCount
                let previousIncoming = reset ? [] : incomingHistory
                let readIncoming = reset || incomingHistoryHasMore
                async let localRows = query.localPage(in: repository, limit: requestedCount + 1, skip: skip, references: references)
                async let incomingPage = query.incomingPage(in: repository, limit: requestedCount + 1, skip: previousIncoming.count, hasMore: readIncoming)
                let (rows, incomingRows) = try await (localRows, incomingPage)
                guard isCurrent() else { return false }
                let page = Array(rows.prefix(requestedCount))
                let existingHashes = Set(commits.map(\.hash))
                let existing = reset ? page : commits + page.filter { !existingHashes.contains($0.hash) }
                let incoming = previousIncoming + Array(incomingRows.prefix(requestedCount))
                let hasMoreIncoming = incomingRows.count > requestedCount
                let incomingHashes = Set(incoming.map(\.hash))
                var updatedCommits = incoming + existing.filter { !incomingHashes.contains($0.hash) }
                if !query.search.isEmpty || !query.author.isEmpty || query.path != nil {
                    updatedCommits = try await repository.projectedHistory(updatedCommits)
                }
                let displayedPage = updatedCommits
                async let signatureRead = repository.historySignatureStatuses(displayedPage.map(\.hash))
                async let remoteOnlyRead = repository.remoteOnlyCommitHashes(references: references)
                async let unpushedRead = repository.graphUnpushedCommitHashes(in: displayedPage, references: references)
                let (signatures, remoteOnly, unpushed) = try await (signatureRead, remoteOnlyRead, unpushedRead)
                updatedCommits = displayedPage.map {
                    $0.historyPresentation(signatureStatus: signatures[$0.hash], isRemoteOnly: remoteOnly?.contains($0.hash))
                }
                guard isCurrent() else { return false }
                // Both streams must still describe the same repository history.
                guard try await repository.historyReferenceState(includeRecyclable: query.includeRecyclable) == references else { continue }
                guard isCurrent() else { return false }
                graphHeadCommitID = references.head
                incomingHistory = incoming; incomingHistoryHasMore = hasMoreIncoming
                if commits != updatedCommits { commits = updatedCommits }
                historyLoadedCount = skip + page.count
                hasMore = rows.count > requestedCount || hasMoreIncoming
                if reset { historyRestoreDepth = nil }
                localUnpushedCommitHashes = unpushed
                loadedHistoryPageSource = source
                if reset, selectFirstHistoryCommit {
                    selectFirstHistoryCommit = false; selectedCommit = updatedCommits.first?.hash
                    await loadCommitFiles()
                    guard isCurrent() else { return false }
                }
                if let selectedCommit, !historyVirtualRows.contains(where: { $0.id == selectedCommit }), !commits.contains(where: { $0.hash == selectedCommit }) {
                    let filtered = !query.search.isEmpty || !query.author.isEmpty || query.path != nil
                    if reset, filtered, !isRestoringViewState {
                        // The selection no longer matches the filter: select
                        // the first result instead of appending an out-of-query
                        // commit or leaving the detail pane empty.
                        self.selectedCommit = commits.first?.hash
                        await loadCommitFiles()
                        guard isCurrent() else { return false }
                    } else {
                        // Retain a deep selection across refreshes, but only
                        // while it still belongs to the checked scope.
                        var inScope = historyPinnedCommit == selectedCommit || historyStashHash == selectedCommit
                            || checkedHistoryRefs == nil
                        if !inScope, let checkedHistoryRefs {
                            let containing = (try? await repository.branchesContaining(commit: selectedCommit)) ?? []
                            let recyclable = checkedHistoryRefs.contains(HistoryBranchScope.recyclable)
                                ? (try? await repository.recyclableCommitHashes()) ?? [] : []
                            inScope = HistoryBranchScope.selectionIsInScope(
                                selected: selectedCommit, containingRefs: containing, checkedRefs: checkedHistoryRefs,
                                currentBranchRef: branches.first { $0.isCurrent && !$0.isRemote }.map(HistoryBranchScope.branchRef),
                                checkedStashHashes: HistoryBranchScope.selectedStashHashes(checkedHistoryRefs, stashes: stashes),
                                recyclableHashes: recyclable)
                        }
                        let selected = query.retainsSelectedCommit && !filtered && inScope ? try? await repository.log(limit: 1, ref: selectedCommit).first : nil
                        guard isCurrent() else { return false }
                        if self.selectedCommit == selectedCommit {
                            if let selected {
                                commits.append(selected.historyPresentation(isRemoteOnly: remoteOnly?.contains(selected.hash)))
                            }
                            else if !isRestoringViewState, !filtered { self.selectedCommit = nil; clearHistoryFileSelection() }
                        }
                    }
                }
                cacheCurrentHistory(for: repository.url.path)
                return true
            }
        } catch { if !(error is CancellationError), isCurrent() { report(error) } }
        return false
    }
    func showStashHistory(ref: String) {
        guard let repository else { return }
        Task {
            do {
                guard try await repository.stashes().contains(where: { $0.ref == ref }) else { throw GitError("Unknown stash reference") }
                let hash = try await repository.workflowRevision(ref)
                LogPresenter.show(repository: repository, ref: hash, selectedCommit: hash, stashCommit: hash, stashRef: ref, applyFilter: true)
            } catch { report(error) }
        }
    }
    func showHistory(path: String?, ref: String?) {
        historyPinnedCommit = nil
        historyStashHash = nil; historyStashRef = nil
        if persistsSession {
            guard let repository else { return }
            LogPresenter.show(repository: repository, path: path, ref: ref, applyFilter: true)
            return
        }
        selectFirstHistoryCommit = true
        historyPath = path; historyRef = HistoryReference.canonical(ref, branches: branches); historySearch = ""; historyAuthor = ""; selectedCommit = nil
        historyNavigationGeneration = UUID()
        clearHistoryFileSelection(); mode = "history"
        Task { await loadHistory(reset: true) }
    }
    func scheduleSearch() {
        // Keep the selection while typing; performLoadHistory keeps it when
        // it still matches and selects the first result when it does not.
        historyTask?.cancel()
        historyVersion = UUID(); loadingHistory = false
        searchTask?.cancel()
        searchTask = Task { try? await Task.sleep(nanoseconds: 250_000_000); guard !Task.isCancelled else { return }; await loadHistory(reset: true) }
    }
    func loadCommitFiles() async {
        guard !Task.isCancelled else { return }
        detailTask?.cancel()
        let task = Task { await performLoadCommitFiles() }
        detailTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    func clearHistoryFileSelection() {
        historyFileDetails = nil
        if !commitFiles.isEmpty { commitFiles = [] }
        if selectedCommitPath != nil { selectedCommitPath = nil }
    }

    func performLoadCommitFiles() async {
        guard !Task.isCancelled, isHistoryDiff else { return }
        let retainedPath = selectedCommitPath
        let version = UUID()
        detailVersion = version
        guard let repository, let source = historyFileSource else {
            clearHistoryFileSelection()
            await loadDiff()
            return
        }
        let refreshing = historyFileDetails?.source == source
        if !refreshing { clearHistoryFileSelection() }
        func isCurrent() -> Bool {
            !Task.isCancelled && detailVersion == version && self.repository === repository
                && isHistoryDiff && historyFileSource == source
        }
        do {
            let result = try await source.read(in: repository)
            guard isCurrent() else { return }
            let keepDeselection = refreshing && !commitFiles.isEmpty && selectedCommitPath == nil
            let preferredPath = selectedCommitPath ?? retainedPath
            if commitFiles != result.files { commitFiles = result.files }
            historyFileDetails = (source, result.untracked)
            let nextPath = preferredPath.flatMap { path in result.files.contains { $0.path == path } ? path : nil } ?? result.files.first?.path
            if selectedCommitPath != nextPath, !keepDeselection { selectedCommitPath = nextPath }
            await loadDiff()
        } catch { if !(error is CancellationError), isCurrent() { report(error) } }
    }
    var historyFileSource: HistoryFileSource? {
        guard let hash = selectedCommit else { return nil }
        if let historyComparisonRange { return .range(historyComparisonRange) }
        if hash == HistoryEndpoint.index.id { return .index }
        if hash == HistoryEndpoint.workingTree.id { return .range(.init(from: .index, to: .workingTree)) }
        guard selectedHistoryIDs.count <= 1 else { return nil }
        if historyStashHash == hash || stashes.contains(where: { $0.hash == hash }) { return .stash(hash) }
        return .commit(hash)
    }
}
