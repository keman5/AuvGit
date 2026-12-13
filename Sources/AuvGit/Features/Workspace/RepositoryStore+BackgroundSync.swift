import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Phase 3: background recent-repository sync, split from
/// RepositoryStore+Refresh (400-line file limit). User operations wind
/// this down via RepositoryRuntime's onUserWriteEnqueued hook.
@MainActor
extension RepositoryStore {
    func stopBackgroundRepositorySync() {
        Self.stores.allObjects.forEach { $0.recentSyncTask?.cancel(); $0.projectPreparationTask?.cancel() }
    }
    func cancelBackgroundRepositorySync() async {
        let tasks = Self.stores.allObjects.flatMap { [$0.recentSyncTask, $0.projectPreparationTask].compactMap { $0 } }
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
    }
    func refreshRecentRepositoryStates(now: Date = Date(), addedPaths: [String] = []) {
        for path in addedPaths where !immediateRemoteSyncPaths.contains(path) { immediateRemoteSyncPaths.append(path) }
        let immediate = !immediateRemoteSyncPaths.isEmpty
        let scheduled = persistsSession && AuvGitPreferences.backgroundRefresh
        guard immediate || scheduled, recentSyncTask == nil,
              !Self.stores.allObjects.contains(where: { $0.isBusy && $0.repositoryURL == nil }),
              immediate || now.timeIntervalSince(recentSyncDate) >= 30 else { return }
        var seen = Set<String>()
        let paths = ([workspaceProjects?.active.repositoryURL?.path, repositoryURL?.path].compactMap { $0 } + openRepositories + recentPaths)
            .filter { seen.insert($0).inserted && !sidebarState.isOrdinaryProject($0) }
        nextRemoteSync = nextRemoteSync.filter { paths.contains($0.key) }
        guard !paths.isEmpty || immediate else { return }
        recentSyncDate = now
        recentSyncTask = Task(priority: .utility) {
            defer {
                if Task.isCancelled { recentSyncDate = .distantPast }
                recentSyncTask = nil
            }
            // Populate every sidebar row from known refs before waiting on any
            // network request. A slow remote must not hide another project's updates.
            await withTaskGroup(of: Void.self) { group in
                var pending = paths.makeIterator()
                for _ in 0..<3 {
                    if let path = pending.next() {
                        group.addTask { await self.refreshRecentRepositoryLocalState(path: path) }
                    }
                }
                while await group.next() != nil {
                    if !Task.isCancelled, let path = pending.next() {
                        group.addTask { await self.refreshRecentRepositoryLocalState(path: path) }
                    }
                }
            }
            var remaining = scheduled ? paths : []
            var postponed = Set<String>()
            while !Task.isCancelled {
                let queued = immediateRemoteSyncPaths.first { !postponed.contains($0) }
                guard let path = queued ?? remaining.first else { break }
                let isImmediate = queued != nil
                guard isImmediate || AuvGitPreferences.backgroundRefresh else { break }
                remaining.removeAll { $0 == path }
                guard containsRecentRepository(path) else {
                    immediateRemoteSyncPaths.removeAll { $0 == path }
                    continue
                }
                if Self.stores.allObjects.contains(where: { $0.isBusy && ($0.repositoryURL == nil || $0.repositoryURL?.path == path) }) {
                    postponed.insert(path)
                    continue
                }
                if isImmediate || now >= (nextRemoteSync[path] ?? .distantPast) {
                    await checkRecentRepositoryRemote(path: path)
                }
                if !Task.isCancelled { immediateRemoteSyncPaths.removeAll { $0 == path } }
            }
        }
    }
    func containsRecentRepository(_ path: String) -> Bool {
        !sidebarState.isOrdinaryProject(path) &&
            (recentPaths.contains(path) || openRepositories.contains(path) ||
             repositoryURL?.path == path || workspaceProjects?.active.repositoryURL?.path == path)
    }
    func checkRecentRepositoryRemote(path: String) async {
        let url = URL(fileURLWithPath: path)
        let rootCheck: @Sendable (URL) -> Bool = Self.repositoryRootIsMissing
        let missing = await Task.detached(priority: .utility) { rootCheck(url) }.value
        guard !missing, !Task.isCancelled, containsRecentRepository(path) else { return }
        let repo = GitRepository(url: url)
        guard let remotes = try? await repo.remoteNames(), !Task.isCancelled else { return }
        guard containsRecentRepository(path) else { return }
        guard !remotes.isEmpty else {
            nextRemoteSync[path] = Date().addingTimeInterval(120)
            return
        }

        sidebarState.checkingRemotePath = path
        defer { sidebarState.checkingRemotePath = nil }
        let authentication = RemoteAuthenticationCoordinator()
        var credentials: [String: NetworkCredential] = [:]
        for remote in remotes {
            guard !Task.isCancelled else { return }
            credentials[remote] = await authentication.credential(for: repo, operation: .fetch, remoteName: remote)
        }
        let succeeded: Bool
        do {
            try await repo.backgroundFetch(credentialsByRemote: credentials)
            succeeded = true
        } catch {
            succeeded = false
        }
        guard !Task.isCancelled, containsRecentRepository(path) else { return }
        let checkedAt = Date()
        nextRemoteSync[path] = checkedAt.addingTimeInterval(succeeded ? Double.random(in: 90...150) : 300)
        // A check can fetch from one remote even when another fails.
        for store in Self.stores.allObjects where store.repositoryURL == repo.url {
            await store.refreshIfChanged()
        }
        await refreshRecentRepositoryLocalState(path: path, afterRemoteCheck: true)
        if !Task.isCancelled, containsRecentRepository(path) {
            sidebarState.recordRemoteCheck(path: path, date: checkedAt, succeeded: succeeded)
        }
    }
    func refreshRecentRepositoryLocalState(path: String, afterRemoteCheck: Bool = false) async {
        func mayPublish() -> Bool {
            (applicationActive || afterRemoteCheck) && !Task.isCancelled && containsRecentRepository(path) &&
            !Self.stores.allObjects.contains(where: { $0.isBusy && ($0.repositoryURL == nil || $0.repositoryURL?.path == path) })
        }
        guard mayPublish() else { return }
        let repo = GitRepository(url: URL(fileURLWithPath: path))
        let files = applicationActive ? (try? await RepositoryReadCoordinator.shared.status(repository: repo)) : nil
        guard files != nil || afterRemoteCheck, mayPublish() else { return }
        let divergence = await RepositoryReadCoordinator.shared.upstreamDivergence(repository: repo)
        guard mayPublish() else { return }
        if applicationActive, let files { sidebarState.updateChangeCount(files.count, path: path) }
        let conflicts = applicationActive ? files?.filter(\.isConflict).count : nil
        sidebarState.updateSyncState(RepositorySyncState(ahead: divergence?.ahead,
            behind: divergence?.behind, conflicts: conflicts ?? sidebarState.syncStates[path]?.conflicts ?? 0), path: path)
    }
}
