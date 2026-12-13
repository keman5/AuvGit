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
    func loadDiff() async {
        guard !Task.isCancelled else { return }
        if persistsSession || workspaceProjects?.active === self { pauseProjectPreparation() }
        diffTask?.cancel()
        let task = Task { await performLoadDiff() }
        diffTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    var requestedDiffIdentity: String {
        (repositoryURL?.path ?? "") + "|" + mode + "|" + (isHistoryDiff ? (selectedCommit ?? "") + "|" + selectedHistoryIDs.sorted().joined(separator: ",") + "|" + String(describing: historyComparisonRange) + "|" + (selectedCommitPath ?? "") : (selectedFile?.path ?? "") + "|\(effectiveStagedDiff)") + "|\(ignoreWhitespace)"
    }
    var canMutateDisplayedDiff: Bool { !isHistoryDiff && workspaceStatusFailure == nil && pendingRepositoryPath == nil && !loadingDiff && displayedDiffIdentity == requestedDiffIdentity }
    func clearDiff() {
        displayedDiffIdentity = nil
        diffText = ""; conflictPreview = nil; staticPreview = nil
        diffState.diffRevisionFilename = nil; diffState.diffLeftRevision = nil; diffState.diffRightRevision = nil
        loadingDiff = false
    }
    func performLoadDiff() async {
        guard !Task.isCancelled else { return }
        let version = UUID(); diffVersion = version
        let identity = requestedDiffIdentity, requestedIgnoreWhitespace = ignoreWhitespace
        guard let repository else { clearDiff(); return }
        let target: DiffTarget, title: String, arguments: [String]
        let requestedHistorySource = isHistoryDiff ? historyFileSource : nil
        let conflictPath = !isHistoryDiff && mode == "workspace" && selectedFile?.isConflict == true ? selectedFile?.path : nil
        if isHistoryDiff {
            guard let hash = selectedCommit, let path = selectedCommitPath else {
                clearDiff(); setDiffTitle("Select a commit and file to view changes"); return
            }
            guard let selectedTarget = historyComparisonTarget(for: path) else { clearDiff(); return }
            target = selectedTarget
            title = "%@  /  %@"; arguments = [historyEndpointTitle(HistoryEndpoint(id: hash)), path]
        } else {
            guard let file = selectedFile else { clearDiff(); setDiffTitle("Select a file to view changes"); return }
            let staged = usesStagedDiff(for: file)
            target = staged ? .staged(path: file.path) : .worktree(path: file.path, untracked: file.isUntracked)
            title = conflictPath != nil ? "%@  ·  Conflict" : staged ? "%@  ·  HEAD → Index" : "%@  ·  Index → Working Tree"
            arguments = [file.path]
        }
        loadingDiff = true
        do {
            let revisions = try await diffRevisionTitles(target: target, repository: repository)
            let text: String, preview: FileComparisonSnapshot?, conflict: FileComparisonSnapshot?
            if let conflictPath {
                let snapshot = try await repository.fileComparison(path: conflictPath)
                text = ""; preview = snapshot.requiresStaticPreview ? snapshot : nil
                conflict = snapshot.requiresStaticPreview ? nil : snapshot
            } else if case let .stash(stashHash) = requestedHistorySource, case let .commit(revision, path) = target {
                let snapshot = try await repository.comparisonPreview(target: target)
                if snapshot.requiresStaticPreview { text = ""; preview = snapshot }
                else {
                    let raw = try await StashHistory.diff(repository: repository, hash: stashHash, path: path, untracked: revision != stashHash)
                    text = try await snapshot.displayPatch(fallingBackFrom: raw, ignoreWhitespace: requestedIgnoreWhitespace)
                    preview = nil
                }
                conflict = nil
            } else {
                let result = try await repository.displayDiff(target: target, ignoreWhitespace: requestedIgnoreWhitespace)
                text = result.text; preview = result.preview; conflict = nil
            }
            guard !Task.isCancelled, diffVersion == version, self.repository === repository, requestedDiffIdentity == identity,
                  requestedHistorySource == (isHistoryDiff ? historyFileSource : nil),
                  pendingRepositoryPath.map({ RepositoryLocation.matches(URL(fileURLWithPath: $0), repository.url) }) ?? true else { return }
            displayedDiffIdentity = identity
            if diffText != text { diffText = text }
            staticPreview = preview; conflictPreview = conflict
            diffState.diffRevisionFilename = revisions?.name; diffState.diffLeftRevision = revisions?.left; diffState.diffRightRevision = revisions?.right
            setDiffTitle(title, arguments: arguments)
        } catch { if !Task.isCancelled, diffVersion == version { report(error) } }
        if diffVersion == version { loadingDiff = false }
    }
    func diffRevisionTitles(target: DiffTarget, repository: GitRepository) async throws -> (name: String, left: String, right: String)? {
        let path: String, left: String, right: String
        switch target {
        case let .staged(value):
            path = value; left = "HEAD"; right = "$index"
        case let .worktree(value, untracked):
            path = value; left = untracked ? "$empty" : "$index"; right = "$worktree"
        case let .between(from, to, value, _):
            path = value
            func title(_ endpoint: HistoryEndpoint) -> String {
                switch endpoint {
                case .index: return "$index"
                case .workingTree: return "$worktree"
                case let .commit(hash): return String(hash.prefix(8))
                }
            }
            left = title(from); right = title(to)
        case let .commit(hash, value):
            path = value
            let commit: GitCommit?
            if let existing = commits.first(where: { $0.hash == hash }) { commit = existing }
            else { commit = try await repository.log(limit: 1, ref: hash).first }
            guard let commit else { return nil }
            left = commit.parents.first.map { String($0.prefix(8)) } ?? "$empty"; right = commit.shortHash
        }
        return ((path as NSString).lastPathComponent, left, right)
    }
}
