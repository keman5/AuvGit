import Foundation

/// Facade forwarders to `HistoryService`; the public API is unchanged.
extension GitRepository {
    public func generatedRebasePlan(onto: String) async throws -> RebasePlan { return try await historyService.generatedRebasePlan(onto: onto) }
    public func validateRebasePlan(base: String, plan: String, allowExec: Bool) async throws -> [RebaseInstruction] {
        return try await historyService.validateRebasePlan(base: base, plan: plan, allowExec: allowExec)
    }
    public func executeRebase(plan: RebasePlan, editedTodo: String, messages: [Int: String], allowExec: Bool) async throws -> String {
        return try await historyService.executeRebase(plan: plan, editedTodo: editedTodo, messages: messages, allowExec: allowExec)
    }
    public func rebaseGitPath(_ path: String) async throws -> URL { return try await historyService.rebaseGitPath(path) }
    public func remoteNames() async throws -> [String] { return try await historyService.remoteNames() }
    public func tagObjectTypes() async throws -> [String: String] { return try await historyService.tagObjectTypes() }
    public func commitMessage(revision: String) async throws -> String { return try await historyService.commitMessage(revision: revision) }
    public func headCommitMessage() async throws -> String { return try await historyService.headCommitMessage() }
    public func userIdentity() async throws -> RepositoryUserIdentity { return try await historyService.userIdentity() }
    public func gitDirectoryURL() async throws -> URL { return try await historyService.gitDirectoryURL() }
    public func gitPath(_ name: String) async throws -> URL { return try await historyService.gitPath(name) }
    public func upstreamRef() async throws -> String? { return try await historyService.upstreamRef() }
    public func unpushedCommits(limit: Int = 8) async throws -> [CommitSummary] { return try await historyService.unpushedCommits(limit: limit) }
    public func rebaseRangeCommits(base: String, head: String) async throws -> [CommitSummary] {
        return try await historyService.rebaseRangeCommits(base: base, head: head)
    }
    public func stashFileDiff(hash: String, path: String, untracked: Bool) async throws -> String {
        return try await historyService.stashFileDiff(hash: hash, path: path, untracked: untracked)
    }
    public func commitFiles(hash: String) async throws -> [GitCommitFile] { return try await historyService.commitFiles(hash: hash) }
    public func commitLineStats(hash: String) async throws -> GitCommitLineStats { return try await historyService.commitLineStats(hash: hash) }
    public func referenceFiles(left: String, right: String) async throws -> [GitCommitFile] { return try await historyService.referenceFiles(left: left, right: right) }
    public func referenceFileDiff(left: String, right: String, file: GitCommitFile) async throws -> String {
        return try await historyService.referenceFileDiff(left: left, right: right, file: file)
    }
    public func blameLines(path: String, revision: String = "HEAD") async throws -> [BlameLine] {
        return try await historyService.blameLines(path: path, revision: revision)
    }
    public func reflogEntries(limit: Int = 1000) async throws -> [ReflogEntry] { return try await historyService.reflogEntries(limit: limit) }
    public func log(limit: Int = 200, skip: Int = 0, search: String = "", path: String? = nil, ref: String? = nil, author: String = "", firstParent: Bool = false, refs: [String]? = nil, stashHashes: [String] = [], includeRecyclable: Bool = false, incomingOnly: Bool = false, capturedReferences: HistoryReferenceState? = nil) async throws -> [GitCommit] {
        return try await historyService.log(limit: limit, skip: skip, search: search, path: path, ref: ref, author: author, firstParent: firstParent, refs: refs, stashHashes: stashHashes, includeRecyclable: includeRecyclable, incomingOnly: incomingOnly, capturedReferences: capturedReferences)
    }
    public func resetContext(for revision: String? = nil) async throws -> GitResetContext { return try await historyService.resetContext(for: revision) }
    public func reset(to revision: String, mode: GitResetMode, expected: GitResetContext? = nil) async throws -> String {
        return try await historyService.reset(to: revision, mode: mode, expected: expected)
    }
    public func cherryPick(hash: String, mainline: Int? = nil) async throws { try await historyService.cherryPick(hash: hash, mainline: mainline) }
    public func revert(hash: String, mainline: Int? = nil) async throws { try await historyService.revert(hash: hash, mainline: mainline) }
    public func historyComparisonRange(ids: Set<String>, orderedCommitIDs: [String]) async throws -> HistoryComparisonRange? {
        return try await historyService.historyComparisonRange(ids: ids, orderedCommitIDs: orderedCommitIDs)
    }
    public func comparisonFiles(from: HistoryEndpoint, to: HistoryEndpoint) async throws -> [GitCommitFile] {
        return try await historyService.comparisonFiles(from: from, to: to)
    }
    public func executeHistoryGraphCommand(_ command: HistoryGraphCommand) async throws { try await historyService.executeHistoryGraphCommand(command) }
    public func historyOverlap(selected: String, candidates: [String]) async throws -> [String: Int] {
        return try await historyService.historyOverlap(selected: selected, candidates: candidates)
    }
    public func historyReferenceState(includeRecyclable: Bool = false) async throws -> HistoryReferenceState {
        return try await historyService.historyReferenceState(includeRecyclable: includeRecyclable)
    }
    public func localUnpushedCommitHashes(limit: Int) async throws -> Set<String>? { return try await historyService.localUnpushedCommitHashes(limit: limit) }
    public func graphUnpushedCommitHashes(in commits: [GitCommit], references: HistoryReferenceState? = nil) async throws -> Set<String> {
        return try await historyService.graphUnpushedCommitHashes(in: commits, references: references)
    }
    public func remoteOnlyCommitHashes(references: HistoryReferenceState) async throws -> Set<String>? {
        return try await historyService.remoteOnlyCommitHashes(references: references)
    }
    public func historySignatureStatuses(_ hashes: [String]) async throws -> [String: String] { return try await historyService.historySignatureStatuses(hashes) }
    public func projectedHistory(_ commits: [GitCommit]) async throws -> [GitCommit] { return try await historyService.projectedHistory(commits) }
    public func compareReferences(_ left: String, _ right: String) async throws -> String { return try await historyService.compareReferences(left, right) }
    public func reflogText() async throws -> String { return try await historyService.reflogText() }
    public func blameText(path: String, revision: String) async throws -> String { return try await historyService.blameText(path: path, revision: revision) }
    public func interactiveRebase(onto: String, plan: String) async throws -> String { return try await historyService.interactiveRebase(onto: onto, plan: plan) }
    public func rebaseToolsDirectory() async throws -> URL { return try await historyService.rebaseToolsDirectory() }
    public func cleanupRebaseToolsIfFinished() async { await historyService.cleanupRebaseToolsIfFinished() }
    public func recyclableCommitHashes() async throws -> [String] { return try await historyService.recyclableCommitHashes() }
    public func branchesContaining(commit: String) async throws -> [String] { return try await historyService.branchesContaining(commit: commit) }
}
