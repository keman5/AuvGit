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
    /// Local refs are advisory. This never contacts a remote or authorizes force push.
    func checkNetworkPreflight(_ operation: NetworkOperation, completion: @escaping (LocalNetworkPreflight?) -> Void) {
        guard let repository, workspaceStatusFailure == nil, !isBusy, pendingRepositoryPath == nil else { return }
        isBusy = true
        let preflightID = UUID()
        networkPreflightID = preflightID
        stopBackgroundRepositorySync()
        Task {
            let hint = try? await GitCommandLog.$suppressRoutineReads.withValue(true) {
                try await repository.localNetworkPreflight(operation)
            }
            // Always release the busy state this preflight took, even if the
            // repository changed meanwhile; only the completion is dropped.
            if networkPreflightID == preflightID {
                networkPreflightID = nil
                isBusy = false
            }
            guard self.repository === repository else { return }
            completion(hint)
        }
    }
    @discardableResult
    func operation(_ name: String, refreshFilesOnly: Bool = false, fileStatusPaths: [String]? = nil,
                   waitForBackgroundSync: Bool = true, onFailure: ((Error) -> Void)? = nil,
                   onSuccess: (() -> Void)? = nil,
                   precondition: ((GitRepository) async throws -> Void)? = nil,
                   verify: ((GitRepository) async throws -> Void)? = nil,
                   body: @escaping (GitRepository) async throws -> Void) -> Bool {
        guard let repository, workspaceStatusFailure == nil, !isBusy, pendingRepositoryPath == nil else { return false }
        cancelAutomaticRefresh()
        pauseProjectPreparation()
        RepositoryReadCoordinator.shared.invalidate(repository: repository.url)
        historyTask?.cancel(); historyTask = nil; detailTask?.cancel(); detailTask = nil
        historySelectionTask?.cancel(); historySelectionVersion = UUID()
        diffTask?.cancel(); diffTask = nil
        refreshGate.invalidate(); diffVersion = UUID(); historyVersion = UUID()
        isBusy = true; beginUserOperation(name)
        let operationID = currentUserOperationID
        let progress = progressHandler(for: repository, operationID: operationID)
        // Phase 1: the store keeps presentation state (busy, log, progress,
        // refresh); precondition/body/verify run through OperationPipeline.
        let intent = OperationIntent(
            name: name,
            refreshScope: .legacy(refreshFilesOnly: refreshFilesOnly, fileStatusPaths: fileStatusPaths),
            waitForBackgroundSync: waitForBackgroundSync,
            precondition: precondition, verify: verify, body: body)
        let task = Task {
            // Reset and index writes can proceed while background fetches cancel.
            // Full operations instead let the runtime's user-write hook await
            // cancelBackgroundRepositorySync() before the write slot is taken.
            let stopsBackgroundOnly = intent.refreshScope.isFilesOnly || !intent.waitForBackgroundSync
            if stopsBackgroundOnly { stopBackgroundRepositorySync() }
            let outcome = await GitCommandLog.$progress.withValue(progress) {
                await GitCommandLog.$operationID.withValue(operationID) {
                    await GitCommandLog.$userInitiated.withValue(true) {
                        // Phase 4: user writes serialize on the runtime queue.
                        // The store's isBusy guard already rejects overlapping
                        // user operations; the queue additionally orders this
                        // write against background/context writes.
                        (try? await runtime.enqueueWrite(priority: .user,
                                                         notifyBackground: !stopsBackgroundOnly) {
                            await OperationPipeline.execute(intent, on: repository)
                        }) ?? .failed(CancellationError(), stage: .execution)
                    }
                }
            }
            runtime.noteWrite(changeSet: .from(scope: intent.refreshScope, operationName: name))
            let failure = outcome.failure
            if outcome.succeeded {
                recordActivity(date: Date(), operation: name, error: nil)
                setStatus("%@ completed", arguments: [name])
            }
            finishUserOperation(name, repository: repository, failure: failure)
            isBusy = false
            clearUserOperationTask(operationID: operationID)
            if let failure { onFailure?(failure) }
            else { onSuccess?() }
            switch intent.refreshScope.applied(failed: failure != nil) {
            case .none: break
            case .filesOnly(let paths): await refreshFileStatus(paths: paths)
            case .full: await refresh()
            }
            if failure == nil, !intent.refreshScope.isFilesOnly || !persistsSession { notifyRepositoryChange(repository) }
        }
        registerUserOperationTask(task, operationID: operationID)
        return true
    }
    /// Runs against the captured sidebar target, even when another repository is active.
    func performRepositoryContextOperation(_ name: String, path: String,
                                           precondition: ((GitRepository) async throws -> Void)? = nil,
                                           verify: ((GitRepository) async throws -> Void)? = nil,
                                           body: @escaping (GitRepository) async throws -> Void) async -> Bool {
        guard !isBusy else { return false }
        let target = GitRepository(url: URL(fileURLWithPath: path))
        pauseProjectPreparation()
        RepositoryReadCoordinator.shared.invalidate(repository: target.url)
        let label = name + " · " + target.url.lastPathComponent
        isBusy = true; beginUserOperation(label)
        await cancelBackgroundRepositorySync()
        let operationID = currentUserOperationID
        let progress = progressHandler(for: target, operationID: operationID)
        // Refresh scope .none: the sidebar context refresh below is narrower
        // than a snapshot refresh and stays with the caller.
        let intent = OperationIntent(name: label, refreshScope: .none,
                                     precondition: precondition, verify: verify, body: body)
        let targetRuntime = RepositoryRuntimeRegistry.runtime(for: target.url)
        let task = Task { () -> Error? in
            let outcome = await GitCommandLog.$progress.withValue(progress) {
                await GitCommandLog.$operationID.withValue(operationID) {
                    await GitCommandLog.$userInitiated.withValue(true) {
                        (try? await targetRuntime.enqueueWrite(priority: .user, notifyBackground: false) {
                            await OperationPipeline.execute(intent, on: target)
                        }) ?? .failed(CancellationError(), stage: .execution)
                    }
                }
            }
            targetRuntime.noteWrite(changeSet: .from(scope: .full, operationName: name))
            return outcome.failure
        }
        // Reuse the user-operation handle so the footer cancel reaches it.
        registerUserOperationCancellation(operationID: operationID) { task.cancel() }
        let failure = await task.value
        clearUserOperationTask(operationID: operationID)
        if failure == nil {
            recordActivity(date: Date(), operation: label, error: nil)
            NotificationCenter.default.post(name: .auvGitWorktreeChanged, object: target.url)
        }
        finishUserOperation(label, repository: target, failure: failure, reportInCurrentWindow: true)
        isBusy = false
        await refreshRepositoryContext(path: path)
        return failure == nil
    }
    func refreshRepositoryContext(path: String) async {
        if repositoryURL?.standardizedFileURL.path == URL(fileURLWithPath: path).standardizedFileURL.path { await refresh(); return }
        let target = GitRepository(url: URL(fileURLWithPath: path))
        guard let files = try? await target.status() else { return }
        let divergence = try? await target.upstreamDivergence()
        sidebarState.updateChangeCount(files.count, path: path)
        sidebarState.updateSyncState(RepositorySyncState(ahead: divergence?.ahead, behind: divergence?.behind, conflicts: files.filter(\.isConflict).count), path: path)
    }
    var canStageSelection: Bool { repository != nil && !isBusy && !WorkspaceFileActionTargets.paths(for: .stage, files: files, selection: selectedPaths).isEmpty }
    var canUnstageSelection: Bool { repository != nil && !isBusy && !WorkspaceFileActionTargets.paths(for: .unstage, files: files, selection: selectedPaths).isEmpty }
    func stageSelection() {
        let targets = WorkspaceFileActionTargets.paths(for: .stage, files: files, selection: selectedPaths)
        let paths = files.filter { targets.contains($0.path) }.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) }
        guard !paths.isEmpty, !isBusy, let repository else { return }
        // Pin the confirmed file state; the pipeline re-checks it right
        // before staging so an external edit in between is not swept in.
        let fingerprint = try? repository.workspaceTargetFingerprint(paths: paths)
        operation("暂存", refreshFilesOnly: true, fileStatusPaths: paths,
                  precondition: { try $0.verifyWorkspaceTargets(paths: paths, fingerprint: fingerprint) }) { try await $0.stage(paths: paths) }
    }
    func unstageSelection() {
        let targets = WorkspaceFileActionTargets.paths(for: .unstage, files: files, selection: selectedPaths)
        let paths = files.filter { targets.contains($0.path) }.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) }
        guard !paths.isEmpty, !isBusy, let repository else { return }
        let fingerprint = try? repository.workspaceTargetFingerprint(paths: paths)
        operation("取消暂存", refreshFilesOnly: true, fileStatusPaths: paths,
                  precondition: { try $0.verifyWorkspaceTargets(paths: paths, fingerprint: fingerprint) }) { try await $0.unstage(paths: paths) }
    }
    func completeNetworkOperation(_ name: String, repository: GitRepository) {
        guard self.repository === repository else { return }
        errorMessage = nil
        finishUserOperation(name, repository: repository)
        recordActivity(date: Date(), operation: name, error: nil)
        setStatus("%@ completed", arguments: [name])
    }
    @discardableResult
    func saveWorkspaceConflictDraft(_ file: URL) async -> Bool {
        guard !isBusy else { return false }
        return await conflictEdits.save(file) { repository, saved in
            if self.repository === repository, pendingRepositoryPath == nil, !isHistoryDiff,
               displayedDiffIdentity == requestedDiffIdentity, conflictPreview?.path == saved.path {
                diffTask?.cancel()
                loadingDiff = false
                conflictPreview = saved
            }
            await refreshAfterRepositoryChange(at: repository.url)
            notifyRepositoryChange(repository)
        }
    }

    func notifyRepositoryChange(_ repository: GitRepository) {
        NotificationCenter.default.post(name: .auvGitWorktreeChanged, object: repository.url, userInfo: ["sourceStore": self])
    }
    func report(_ error: Error) {
        guard !(error is CancellationError) else { return }
        let message = GitCommandLog.redact(error.localizedDescription)
        self.errorMessage = message
        setStatus("Operation failed"); recordActivity(date: nil, operation: nil, error: message)
    }
}
