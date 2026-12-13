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
    func restore() async {
        guard !restored else { return }; restored = true
        defer { refreshRecentRepositoryStates() }
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--repo"), args.indices.contains(i + 1) {
            await open(URL(fileURLWithPath: args[i + 1]), promptsIfUnavailable: false)
        } else if AuvGitPreferences.restoreRepositories {
            let candidates = session.restorationCandidates().isEmpty ? recentPaths : session.restorationCandidates()
            var failures: [String] = []
            for path in candidates where !sidebarState.isOrdinaryProject(path) {
                await open(URL(fileURLWithPath: path), promptsIfUnavailable: false)
                if repository != nil { break }
                failures.append(path)
            }
            if !failures.isEmpty { errorMessage = sessionText("Unavailable repositories") + "\n" + failures.joined(separator: "\n") }
        }
    }
    func defaultViewState() -> RepositoryViewState {
        var value = RepositoryViewState(); value.mode = persistsSession || followsCurrentBranch ? "workspace" : "history"; return value
    }
    func clearRecentRepositories() { sidebarState.clearRecents() }
    func registerRepositoryPaths(_ paths: [String]) {
        for path in paths {
            let url = URL(fileURLWithPath: path)
            if !openRepositories.contains(where: { RepositoryLocation.matches(URL(fileURLWithPath: $0), url) }) { openRepositories.append(path) }
        }
        let added = sidebarState.registerRecentPaths(paths)
        if !added.isEmpty {
            let owner = workspaceProjects?.sessions.first(where: { $0.persistsSession }) ?? self
            owner.refreshRecentRepositoryStates(addedPaths: added)
        }
    }
    func clearSessionDrafts() {
        session.repositories = [:]; commitMessage = ""; amend = false
        sessionPersistence.clear()
        flushSession()
    }
    func chooseRepository() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = L10n.text("Open Repository"); panel.message = L10n.text("Choose a project folder")
        if panel.runModal() == .OK, let url = panel.url { Task { await open(url) } }
    }
    @discardableResult
    func requestOpen(_ url: URL, promptsIfUnavailable: Bool = true) -> Task<Void, Never>? {
        if let workspaceProjects {
            return workspaceProjects.open(url, from: self, promptsIfUnavailable: promptsIfUnavailable)
        }
        return requestOpenInSession(url, promptsIfUnavailable: promptsIfUnavailable)
    }
    @discardableResult
    func requestOpenInSession(_ url: URL, promptsIfUnavailable: Bool = true) -> Task<Void, Never>? {
        pauseProjectPreparation()
        guard canOpenRepository else { return nil }
        cancelBranchSwitchPreparation()
        openingTask?.cancel()
        let version = UUID(); openingVersion = version
        let path = url.standardizedFileURL.path
        let task: Task<Void, Never>
        if !isBusy, let current = repositoryURL, current.standardizedFileURL.path != path, historyMemoryCache[path] == nil {
            task = Task {
                let same = await Task.detached(priority: .userInitiated) { RepositoryLocation.matches(url, current) }.value
                guard !Task.isCancelled, openingVersion == version, canOpenRepository else {
                    if openingVersion == version { openingTask = nil }
                    return
                }
                // Decode before changing observed state so a disk hit paints the target only once.
                if !same, let saved = await loadSavedPresentation(url) {
                    guard !Task.isCancelled, openingVersion == version, canOpenRepository else { return }
                    if historyMemoryCache[path] == nil {
                        storeHistorySnapshot(saved.snapshot, for: path, treeIfMissing: saved.tree, persist: false)
                    }
                }
                guard !Task.isCancelled, openingVersion == version, canOpenRepository else { return }
                beginOpeningPresentation(url, version: version, isCurrentLocation: same)
                await performOpen(url, version: version, promptsIfUnavailable: promptsIfUnavailable)
            }
        } else {
            beginOpeningPresentation(url, version: version, isCurrentLocation: repositoryURL?.standardizedFileURL.path == path)
            task = Task { await performOpen(url, version: version, promptsIfUnavailable: promptsIfUnavailable) }
        }
        openingTask = task
        return task
    }
    func beginOpeningPresentation(_ url: URL, version: UUID, isCurrentLocation: Bool) {
        unavailableRepository = nil
        pendingRepositoryPath = url.path
        let path = url.standardizedFileURL.path
        if isBusy || !isCurrentLocation {
            cancelAutomaticRefresh()
            if openingFallback == nil { openingFallback = (repository, repositoryURL, currentHistorySnapshot()) }
            if let current = repositoryURL?.path, !isBusy {
                session.repositories[current] = captureViewState()
                cacheCurrentHistory(for: current)
            }
            flushSession()
            refreshGate.invalidate()
            repoVersion = UUID(); historyVersion = UUID(); detailVersion = UUID(); diffVersion = UUID()
            historyTask?.cancel(); historyTask = nil; detailTask?.cancel(); detailTask = nil
            diffTask?.cancel(); diffTask = nil
            fileRefresh.stop(); searchTask?.cancel()
            openingRepositoryPath = url.path; isRestoringViewState = true; isBusy = true
            errorMessage = nil; latestOperationKey = nil; setStatus("Opening repository…")
            if let snapshot = historyMemoryCache[path] {
                repository = GitRepository(url: URL(fileURLWithPath: path)); repositoryURL = repository?.url
                restoreHistorySnapshot(snapshot)
                publishedOpeningVersion = version
            }
        }
    }
    func open(_ url: URL, promptsIfUnavailable: Bool = true) async {
        guard let task = requestOpen(url, promptsIfUnavailable: promptsIfUnavailable) else { return }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    @discardableResult
    func initializeProject(_ request: UnavailableRepository) -> Task<Void, Never>? {
        guard request == unavailableRepository, let directory = request.directoryToInitialize, !isBusy else { return nil }
        unavailableRepository = nil
        isBusy = true
        return Task { await finishProjectInitialization(directory) }
    }

    func finishProjectInitialization(_ directory: URL) async {
        let accessed = directory.startAccessingSecurityScopedResource()
        defer { if accessed { directory.stopAccessingSecurityScopedResource() } }
        do {
            do {
                let existing = try await GitRepository.open(directory)
                guard RepositoryLocation.matches(existing.url, directory) else {
                    throw GitError("The selected folder now belongs to another Git repository.")
                }
            } catch let error as GitError where error.isOutsideRepository && Self.repositoryRootIsMissing(directory) {
                _ = try await GitRepository.initialize(at: directory, createDirectory: false)
            }
            isBusy = false
            if let task = requestOpenInSession(directory, promptsIfUnavailable: false) { await task.value }
        } catch {
            isBusy = false
            report(error)
        }
    }

    func performOpen(_ url: URL, version: UUID, promptsIfUnavailable: Bool) async {
        guard openingVersion == version else { return }
        var selectedURL = url
        if let data = SettingsStore.shared.optionalData(for: SettingsKeys.repositoryBookmark(path: url.path)) {
            var stale = false
            if let restored = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale) { selectedURL = restored }
        }
        let accessed = selectedURL.startAccessingSecurityScopedResource()
        var completed = false
        defer { if !completed, accessed { selectedURL.stopAccessingSecurityScopedResource() } }
        let ordinary = sidebarState.isOrdinaryProject(url.path)
        let registered = recentPaths.contains(url.path) || openRepositories.contains(url.path) || repositoryURL?.path == url.path
        var missing = false
        if registered {
            let root = selectedURL
            missing = await Task.detached(priority: .userInitiated) {
                ordinary ? !Self.isProjectDirectory(root) : Self.repositoryRootIsMissing(root)
            }.value
        }
        guard openingVersion == version, !Task.isCancelled else {
            if openingVersion == version { restoreInterruptedOpening(); pendingRepositoryPath = nil; openingTask = nil }
            return
        }
        if registered, missing {
            restoreInterruptedOpening()
            pendingRepositoryPath = nil; openingTask = nil
            report(GitError("fatal: not a git repository (or any of the parent directories): .git"))
            if promptsIfUnavailable { unavailableRepository = UnavailableRepository(path: url.path) }
            return
        }
        if !isBusy, !isRestoringViewState, let repository,
           RepositoryLocation.matches(url, repository.url) {
            defer { if openingVersion == version { pendingRepositoryPath = nil; openingTask = nil } }
            await refreshFileStatus()
            await registerLinkedWorktrees(in: repository, opening: version)
            return
        }
        if openingFallback == nil { openingFallback = (repository, repositoryURL, currentHistorySnapshot()) }
        let fallback = openingFallback!
        if let path = repositoryURL?.path, !isBusy {
            session.repositories[path] = captureViewState()
            cacheCurrentHistory(for: path)
        }
        if openingRepositoryPath != url.path {
            cancelAutomaticRefresh()
            flushSession()
            refreshGate.invalidate()
            repoVersion = UUID(); historyVersion = UUID(); detailVersion = UUID(); diffVersion = UUID()
            historyTask?.cancel(); historyTask = nil; detailTask?.cancel(); detailTask = nil
            diffTask?.cancel(); diffTask = nil
            fileRefresh.stop(); searchTask?.cancel()
            openingRepositoryPath = url.path
            isRestoringViewState = true
            isBusy = true; errorMessage = nil; latestOperationKey = nil; setStatus("Opening repository…")
        }
        var needsWorkspaceComparison = false
        defer {
            if openingVersion == version {
                if !completed {
                    repository = fallback.repository; repositoryURL = fallback.url
                    restoreHistorySnapshot(fallback.snapshot)
                    if let root = fallback.url { observeRepository(root) }
                    if errorMessage == nil { setStatus("Refreshed · %@ changes · %@ staged", arguments: [String(files.count), String(stagedCount)]) }
                }
                openingRepositoryPath = nil; pendingRepositoryPath = nil; isBusy = false
                isRestoringViewState = false; openingTask = nil; openingFallback = nil; flushSession()
                publishedOpeningVersion = nil
            }
        }
        do {
            guard !Task.isCancelled else { return }
            if historyMemoryCache[selectedURL.path] == nil, let saved = await loadSavedPresentation(selectedURL) {
                guard !Task.isCancelled, openingVersion == version else { return }
                if historyMemoryCache[selectedURL.path] == nil {
                    storeHistorySnapshot(saved.snapshot, for: selectedURL.path, treeIfMissing: saved.tree, persist: false)
                }
            }
            var cachedPath: String? = historyMemoryCache[selectedURL.standardizedFileURL.path] != nil ? selectedURL.standardizedFileURL.path : nil
            if cachedPath == nil {
                let paths = historyMemoryCache.paths, root = selectedURL
                cachedPath = await Task.detached(priority: .userInitiated) {
                    paths.first { RepositoryLocation.matches(URL(fileURLWithPath: $0), root) }
                }.value
                guard !Task.isCancelled, openingVersion == version else { return }
            }
            let repo: GitRepository
            if let cachedPath, let snapshot = historyMemoryCache[cachedPath] {
                // Publish the known root before validation; cached content stays read-only until fresh reads finish.
                if publishedOpeningVersion == version, let published = repository, published.url.path == cachedPath {
                    repo = published
                } else {
                    repo = GitRepository(url: URL(fileURLWithPath: cachedPath))
                    repository = repo; repositoryURL = repo.url
                    restoreHistorySnapshot(snapshot)
                    automaticallySelectedPath = nil; initialWorkspaceSelectionReady = true
                }
                let validated = try await GitRepository.open(selectedURL)
                guard !Task.isCancelled, openingVersion == version else { return }
                guard RepositoryLocation.matches(validated.url, repo.url) else {
                    throw GitError("fatal: not a git repository (or any of the parent directories): .git")
                }
                needsWorkspaceComparison = await refreshOpeningRepository(repo, version: version)
                guard !Task.isCancelled, openingVersion == version else { return }
                guard repository != nil else { throw GitError(errorMessage ?? "Could not open repository") }
                if needsWorkspaceComparison { loadingDiff = true }
            } else {
                repo = try await GitRepository.open(selectedURL)
                guard !Task.isCancelled, openingVersion == version else { return }
                if registered, !RepositoryLocation.matches(repo.url, selectedURL) {
                    throw GitError("fatal: not a git repository (or any of the parent directories): .git")
                }
                let prepared = try await prepareRepositoryView(repo, viewState: session.repositories[repo.url.path] ?? session.repositories[url.path] ?? defaultViewState(),
                    loadsWorkspaceComparison: !followsCurrentBranch, includesTree: showsWorkspaceTree,
                    onFileStatus: { [weak self] prepared in
                        // An empty main panel can show status immediately. Keep an existing
                        // project's complete presentation intact during an uncached switch.
                        guard let self, self.followsCurrentBranch, fallback.repository == nil,
                              !Task.isCancelled, self.openingVersion == version else { return }
                        self.repository = repo; self.repositoryURL = repo.url
                        self.restoreHistorySnapshot(prepared.currentHistorySnapshot())
                        self.initialWorkspaceSelectionReady = prepared.initialWorkspaceSelectionReady
                    })
                defer { prepared.closeTransientSession() }
                guard !Task.isCancelled, openingVersion == version else { return }
                repository = repo; repositoryURL = repo.url
                restoreHistorySnapshot(prepared.currentHistorySnapshot())
                needsWorkspaceComparison = followsCurrentBranch && mode == "workspace" && selectedFile != nil
                loadingDiff = needsWorkspaceComparison
                automaticallySelectedPath = prepared.automaticallySelectedPath
                initialWorkspaceSelectionReady = prepared.initialWorkspaceSelectionReady
            }
            guard !Task.isCancelled, openingVersion == version else { return }
            accessedURL?.stopAccessingSecurityScopedResource(); accessedURL = accessed ? selectedURL : nil
            completed = true; openingFallback = nil
            recentCommitMessages = commitHistory.messages(for: repo.url)
            registerRepositoryPaths([repo.url.path])
            sidebarState.markInitialized(url.path)
            if persistsSession, let data = try? selectedURL.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) { SettingsStore.shared.set(data, for: SettingsKeys.repositoryBookmark(path: repo.url.path)) }
            setStatus("Refreshed · %@ changes · %@ staged", arguments: [String(files.count), String(stagedCount)])
            openingRepositoryPath = nil; pendingRepositoryPath = nil; isBusy = false; isRestoringViewState = false
            cacheCurrentHistory(for: repo.url.path)
            observeRepository(repo.url)
            let owner = workspaceProjects?.sessions.first ?? self
            owner.refreshRecentRepositoryStates()
            if persistsSession { prepareRecentProjects() }
            if needsWorkspaceComparison {
                await loadDiff()
                guard !Task.isCancelled, openingVersion == version else { return }
                cacheCurrentHistory(for: repo.url.path)
            }
            await registerLinkedWorktrees(in: repo, opening: version)
        } catch {
            if openingVersion == version, !Task.isCancelled, !(error is CancellationError) {
                if promptsIfUnavailable, (!registered || ordinary), (error as? GitError)?.isOutsideRepository == true,
                   Self.isProjectDirectory(selectedURL), Self.repositoryRootIsMissing(selectedURL) {
                    let path = url.standardizedFileURL.path
                    sidebarState.markOrdinaryProject(path)
                    registerRepositoryPaths([path])
                    unavailableRepository = UnavailableRepository(path: path, directoryToInitialize: selectedURL)
                    return
                }
                report(error)
                if registered, promptsIfUnavailable {
                    let rootCheck: @Sendable (URL) -> Bool = Self.repositoryRootIsMissing
                    let checkURL = selectedURL
                    let missing = await Task.detached(priority: .userInitiated) { rootCheck(checkURL) }.value
                    if missing, openingVersion == version, !Task.isCancelled { unavailableRepository = UnavailableRepository(path: url.path) }
                }
            }
        }
    }
    nonisolated private static func isProjectDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
