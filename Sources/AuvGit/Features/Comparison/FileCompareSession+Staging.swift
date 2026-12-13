import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization

@MainActor extension FileCompareSession {
    func refreshAfterStaging(before: FileComparisonSnapshot, status: String, updatesIndexDraft: Bool = false) async {
        comparisonDidWrite(expected: nil)
        self.status = status
        do {
            let current = try await repository.fileComparison(path: path)
            guard !current.isConflict, current.worktree.matchesStoredRevision(before.worktree) else {
                throw GitError("The index or working tree changed. Reload before partial staging.")
            }
            latestSnapshot = current
            if updatesIndexDraft { updateIndexDraft(from: current.index) }
            await reloadPatch()
        } catch {
            self.error = compareText(OperationFailure.message(error, repository: repository.url))
        }
    }

    func unstageFile() async {
        guard !isBusy, !isDirty, let partial else { return }
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            let current = try await repository.fileComparison(path: path)
            guard current.hasSameSourceRevisions(as: partial.file), current.worktree.matchesStoredRevision(savedWorktree) else {
                throw GitError("The index changed. Reload before saving to the index.")
            }
            try await repository.unstage(paths: [path])
            await refreshAfterStaging(before: current, status: compareText("Unstaged"))
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)) }
    }
    /// Returns success so the pane can keep the line selection on failure
    /// (e.g. a stale snapshot) instead of forcing a re-selection.
    @discardableResult
    func applySelection(_ lines: Set<Int>) async -> Bool {
        guard !isBusy, !isDirty, let partial else { return false }
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            try await repository.applyPartialStaging(partial, selectedLines: lines)
            await refreshAfterStaging(before: partial.file, status: compareText(partial.unstage ? "Unstaged" : "Staged"))
            return error == nil
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)); return false }
    }
    func autoMerge() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        guard snapshot?.base?.text != nil, snapshot?.ours?.text != nil, snapshot?.theirs?.text != nil else { return }
        do { draft = try await MergePreview.create(base: text(in: "base"), ours: text(in: "ours"), theirs: text(in: "theirs")).text; activePaneID = "worktree" } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)) }
    }
    @discardableResult
    func stage(resolve: Bool) async -> Bool {
        guard !isBusy else { return false }
        // Stage the working-tree result, never an unrelated active source copy.
        let resultPaneID = isHistorical ? "current" : "worktree"
        if isDirty(resultPaneID) { guard await save(paneID: resultPaneID) else { return false } }
        guard let expected = savedWorktree, let latestSnapshot else { return false }
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            let current = try await repository.fileComparison(path: path)
            guard current.worktree.matchesStoredRevision(expected), current.hasSameSourceRevisions(as: latestSnapshot) else {
                throw GitError("The index or working tree changed. Reload before partial staging.")
            }
            let resolving = resolve || latestSnapshot.isConflict
            if resolving { try await repository.markResolved(path: path, expected: expected, encoding: preferredEncoding) }
            else { try await repository.stage(paths: [path]) }
            await refreshAfterStaging(before: current,
                status: compareText(resolving ? "Marked resolved and staged" : "Staged working tree file"))
            return true
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)); return false }
    }
}
