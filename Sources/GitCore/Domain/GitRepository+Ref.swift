import Foundation

/// Facade forwarders to `RefService`; the public API is unchanged.
extension GitRepository {
    public func startGitFlow(kind: GitFlowKind, name: String, main: String = "main", develop: String = "develop") async throws {
        try await refsService.startGitFlow(kind: kind, name: name, main: main, develop: develop)
    }
    public func finishGitFlow(kind: GitFlowKind, name: String, main: String = "main", develop: String = "develop") async throws {
        try await refsService.finishGitFlow(kind: kind, name: name, main: main, develop: develop)
    }
    public func reviewURL(remote: String = "origin", target: String) async throws -> URL { return try await refsService.reviewURL(remote: remote, target: target) }
    public func setUpstream(branch: String, remoteBranch: String?) async throws { try await refsService.setUpstream(branch: branch, remoteBranch: remoteBranch) }
    public func stopTracking(remoteBranch: String) async throws { try await refsService.stopTracking(remoteBranch: remoteBranch) }
    public func branches() async throws -> [GitBranch] { return try await refsService.branches() }
    public func currentBranch() async throws -> String { return try await refsService.currentBranch() }
    public func checkout(branch: String) async throws { try await refsService.checkout(branch: branch) }
    public func checkoutNewTrackingBranch(name: String, remoteReference: String) async throws {
        try await refsService.checkoutNewTrackingBranch(name: name, remoteReference: remoteReference)
    }
    public func createBranch(name: String) async throws { try await refsService.createBranch(name: name) }
    public func renameBranch(oldName: String, newName: String) async throws { try await refsService.renameBranch(oldName: oldName, newName: newName) }
    public func deleteBranch(name: String, force: Bool = false, expectedHash: String? = nil, releasingWorktree: String? = nil) async throws {
        try await refsService.deleteBranch(name: name, force: force, expectedHash: expectedHash, releasingWorktree: releasingWorktree)
    }
    public func createBranch(name: String, startPoint: String, switchAfterCreation: Bool = false) async throws {
        try await refsService.createBranch(name: name, startPoint: startPoint, switchAfterCreation: switchAfterCreation)
    }
    public func checkoutCommit(hash: String) async throws { try await refsService.checkoutCommit(hash: hash) }
    public func upstreamDivergence() async throws -> BranchDivergence? { return try await refsService.upstreamDivergence() }
    public func remoteBranchDestination(_ reference: String) async throws -> (remote: String, branch: String) {
        return try await refsService.remoteBranchDestination(reference)
    }
    public func deleteRemoteBranch(reference: String, credential: NetworkCredential? = nil) async throws {
        try await refsService.deleteRemoteBranch(reference: reference, credential: credential)
    }
    public func managedTags() async throws -> [ManagedTag] { return try await refsService.managedTags() }
    public func createManagedTag(name: String, revision: String, message: String, signed: Bool) async throws {
        try await refsService.createManagedTag(name: name, revision: revision, message: message, signed: signed)
    }
    public func validateManagedTag(_ name: String) async throws { try await refsService.validateManagedTag(name) }
    public func deleteManagedTag(name: String, expectedObjectHash: String) async throws {
        try await refsService.deleteManagedTag(name: name, expectedObjectHash: expectedObjectHash)
    }
    public func prepareTagSynchronization(name: String, remote: String, delete: Bool, credential: NetworkCredential? = nil) async throws -> TagSynchronizationPreview {
        return try await refsService.prepareTagSynchronization(name: name, remote: remote, delete: delete, credential: credential)
    }
    public func synchronizeTag(_ preview: TagSynchronizationPreview, credential: NetworkCredential? = nil) async throws -> String {
        return try await refsService.synchronizeTag(preview, credential: credential)
    }
    public func synchronizeTag(name: String, remote: String, delete: Bool, preview: Bool, credential: NetworkCredential? = nil) async throws -> String {
        return try await refsService.synchronizeTag(name: name, remote: remote, delete: delete, preview: preview, credential: credential)
    }
    public func fetchTags(remote: String, credential: NetworkCredential? = nil) async throws -> String {
        return try await refsService.fetchTags(remote: remote, credential: credential)
    }
    public func createTag(name: String, commit: String) async throws { try await refsService.createTag(name: name, commit: commit) }
}
