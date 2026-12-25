import Foundation

/// Facade forwarders to `WorkspaceService`; the public API is unchanged.
extension GitRepository {
    public func resolveConflict(path: String, side: ConflictDraft.Side) async throws { try await workspaceService.resolveConflict(path: path, side: side) }
    public func resolveConflicts(paths: [String], side: ConflictDraft.Side) async throws { try await workspaceService.resolveConflicts(paths: paths, side: side) }
    public func recreateConflict(path: String) async throws { try await workspaceService.recreateConflict(path: path) }
    public func convertWorktree(path: String, text: String, format: ComparisonTextFormat, expected: FileRevisionContent) async throws -> FileRevisionContent {
        return try await workspaceService.convertWorktree(path: path, text: text, format: format, expected: expected)
    }
    public func restoreComparedVersion(path: String, source: FileRevisionContent, expected: FileComparisonSnapshot, resolve: Bool) async throws -> FileRevisionContent {
        return try await workspaceService.restoreComparedVersion(path: path, source: source, expected: expected, resolve: resolve)
    }
    public func deleteComparedFile(path: String, expected: FileComparisonSnapshot, resolve: Bool) async throws -> FileRevisionContent {
        return try await workspaceService.deleteComparedFile(path: path, expected: expected, resolve: resolve)
    }
    public func aiCommitRead(_ arguments: [String], maximumBytes: Int, allowedCodes: Set<Int32> = [0]) async throws -> String {
        return try await workspaceService.aiCommitRead(arguments, maximumBytes: maximumBytes, allowedCodes: allowedCodes)
    }
    public func aiCommitInput(scope: AICommitScope, summaryOnly: Bool, maximumBytes: Int) async throws -> String {
        return try await workspaceService.aiCommitInput(scope: scope, summaryOnly: summaryOnly, maximumBytes: maximumBytes)
    }
    public func resolveAICommitInput(scope: AICommitScope, summaryOnly: Bool, maximumBytes: Int) async throws -> AICommitResolvedInput {
        return try await workspaceService.resolveAICommitInput(scope: scope, summaryOnly: summaryOnly, maximumBytes: maximumBytes)
    }
    public func worktrees() async throws -> [GitWorktree] { return try await workspaceService.worktrees() }
    public func commonGitDirectory() async throws -> URL { return try await workspaceService.commonGitDirectory() }
    public func openWorktreeIfAvailable(_ worktree: GitWorktree) async -> GitRepository? { return await workspaceService.openWorktreeIfAvailable(worktree) }
    public func advancedOperation(_ operation: RepositoryWorkflow, first: String, second: String, credential: NetworkCredential? = nil) async throws -> String {
        return try await workspaceService.advancedOperation(operation, first: first, second: second, credential: credential)
    }
    public nonisolated func renameWorkspaceFile(path: String, destination: String) throws {
        try workspaceService.renameWorkspaceFile(path: path, destination: destination)
    }
    public nonisolated func permanentlyDeleteWorkspaceFile(path: String, allowDirectory: Bool = false) throws {
        try workspaceService.permanentlyDeleteWorkspaceFile(path: path, allowDirectory: allowDirectory)
    }
    public nonisolated func workspaceDeleteTargets(paths: [String]) throws -> (files: [String], directories: [String]) {
        return try workspaceService.workspaceDeleteTargets(paths: paths)
    }
    public nonisolated func workspaceTargetFingerprint(paths: [String]) throws -> String { return try workspaceService.workspaceTargetFingerprint(paths: paths) }
    public nonisolated func verifyWorkspaceTargets(paths: [String], fingerprint: String?) throws {
        try workspaceService.verifyWorkspaceTargets(paths: paths, fingerprint: fingerprint)
    }
    public func discardWorkspace(paths: [String], expectedFingerprint: String? = nil) async throws {
        try await workspaceService.discardWorkspace(paths: paths, expectedFingerprint: expectedFingerprint)
    }
    public nonisolated func trashWorkspaceFile(path: String) throws -> TrashedRepositoryFile { return try workspaceService.trashWorkspaceFile(path: path) }
    public nonisolated func restoreWorkspaceFile(_ item: TrashedRepositoryFile) throws { try workspaceService.restoreWorkspaceFile(item) }
    public func ignoredWorkspacePaths() async throws -> [String] { return try await workspaceService.ignoredWorkspacePaths() }
    public func workspaceTree() async throws -> [WorkspaceFileNode] { return try await workspaceService.workspaceTree() }
    public nonisolated func ignoreWorkspacePath(_ path: String, directory: Bool) throws { try workspaceService.ignoreWorkspacePath(path, directory: directory) }
    public nonisolated func ignoreWorkspacePaths(_ paths: [String], directory: Bool = false) throws {
        try workspaceService.ignoreWorkspacePaths(paths, directory: directory)
    }
    public nonisolated func saveGitignore(text: String, expected: Data?) throws { try workspaceService.saveGitignore(text: text, expected: expected) }
    public func diff(target: DiffTarget, ignoreWhitespace: Bool = false) async throws -> String {
        return try await workspaceService.diff(target: target, ignoreWhitespace: ignoreWhitespace)
    }
    public func partialStaging(path: String, unstage: Bool, snapshot: FileComparisonSnapshot? = nil) async throws -> PartialStagingSnapshot {
        return try await workspaceService.partialStaging(path: path, unstage: unstage, snapshot: snapshot)
    }
    public func applyPartialStaging(_ expected: PartialStagingSnapshot, selectedLines: Set<Int>) async throws {
        try await workspaceService.applyPartialStaging(expected, selectedLines: selectedLines)
    }
    public func saveIndex(path: String, text: String, expected: FileRevisionContent, format: ComparisonTextFormat? = nil, newFileMode: String? = nil) async throws -> FileRevisionContent {
        return try await workspaceService.saveIndex(path: path, text: text, expected: expected, format: format, newFileMode: newFileMode)
    }
    public func prepareRenameIdentity(path: String, originalPath: String, expected: FileComparisonSnapshot) async throws {
        try await workspaceService.prepareRenameIdentity(path: path, originalPath: originalPath, expected: expected)
    }
    public func worktreeChangeState(files: [GitFile], previous: RepositoryChangeState) async -> RepositoryChangeState {
        return await workspaceService.worktreeChangeState(files: files, previous: previous)
    }
    public func relevantWorktreeEvents(_ paths: [String]) async throws -> Bool { return try await workspaceService.relevantWorktreeEvents(paths) }
    public func operationState() async throws -> RepositoryOperationState? { return try await workspaceService.operationState() }
    public func rebaseStoppedForEdit() async throws -> Bool { return try await workspaceService.rebaseStoppedForEdit() }
    public func changeState(files: [GitFile]) async throws -> RepositoryChangeState { return try await workspaceService.changeState(files: files) }
    public func recreatableConflictPaths() async throws -> Set<String> { return try await workspaceService.recreatableConflictPaths() }
    public func status(paths: [String]? = nil) async throws -> [GitFile] { return try await workspaceService.status(paths: paths) }
    public func stage(paths: [String]) async throws { try await workspaceService.stage(paths: paths) }
    public func unstage(paths: [String]) async throws { try await workspaceService.unstage(paths: paths) }
    public func commit(message: String, amend: Bool = false) async throws { try await workspaceService.commit(message: message, amend: amend) }
    public func discardWorktree(paths: [String], includeConflicts: Bool = false) async throws {
        try await workspaceService.discardWorktree(paths: paths, includeConflicts: includeConflicts)
    }
}
