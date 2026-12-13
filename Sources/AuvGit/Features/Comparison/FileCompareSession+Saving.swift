import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization

@MainActor extension FileCompareSession {
    @discardableResult
    func save() async -> Bool {
        savingPaneID == "index" && !isHistorical && snapshot?.isConflict != true ? await saveIndexDraft() : await save(paneID: savingPaneID)
    }
    @discardableResult
    func saveToWorktree() async -> Bool { await save(paneID: savingPaneID) }
    @discardableResult
    func saveIndexDraft() async -> Bool {
        guard !isBusy, !isHistorical, let expectedSnapshot = latestSnapshot, snapshot?.isConflict != true, isDirty("index") else { return false }
        let expected = expectedSnapshot.index
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            let current = try await repository.fileComparison(path: path)
            guard current.hasSameSourceRevisions(as: expectedSnapshot), current.worktree.matchesStoredRevision(savedWorktree) else { throw GitError("The index changed. Reload before saving to the index.") }
            let value = text(in: "index")
            let saved = try await repository.saveIndex(path: path, text: value, expected: expected,
                format: ComparisonTextDecoder.format(of: expected.data ?? Data(), encoding: preferredEncoding))
            guard await refreshAfterSavedDraft(current.replacing(index: saved), destination: \.index,
                status: comparisonParityText("savedIndex")) else { return false }
            versionBaselines["index"] = value; indexDraft = value
            return true
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)); return false }
    }
    func stageEditorSelection(paneID: String, selection: NSRange, granularity: ComparisonTransfer.Granularity, unstage: Bool) async {
        guard !isBusy, !isDirty, !isHistorical, let expected = latestSnapshot, !expected.isConflict else { return }
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            let current = try await repository.fileComparison(path: path)
            guard current.hasSameSourceRevisions(as: expected), current.worktree.matchesStoredRevision(savedWorktree) else { throw GitError("The index or working tree changed. Reload before partial staging.") }
            let source = (unstage ? current.head : current.worktree).text ?? "", index = current.index.text ?? ""
            let edit = unstage ? ComparisonTransfer.edit(source: source, target: index, selection: selection, granularity: granularity) : ComparisonTransfer.editFromSourceSelection(source: source, target: index, selection: selection, granularity: granularity)
            guard let edit else { throw GitError(comparisonParityText("noSelectedChange")) }
            let value = edit.applying(to: index)
            let status = compareText(unstage ? "Unstaged" : "Staged")
            if value.isEmpty, unstage, !current.head.exists {
                try await repository.unstage(paths: [path])
                await refreshAfterStaging(before: current, status: status, updatesIndexDraft: true)
            } else if value.isEmpty, !unstage, !current.worktree.exists {
                try await repository.stage(paths: [path])
                await refreshAfterStaging(before: current, status: status, updatesIndexDraft: true)
            } else {
                let index = try await repository.saveIndex(path: path, text: value, expected: current.index,
                    newFileMode: unstage ? current.head.gitMode : current.worktree.gitMode)
                if await refreshAfterSavedDraft(current.replacing(index: index), destination: \.index, status: status) {
                    updateIndexDraft(from: index)
                }
            }
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)) }
    }
    func requestForceCompare() {
        guard !isBusy, !preparingForceCompare, let snapshot else { return }
        preparingForceCompare = true; error = nil
        forceTask = Task { @MainActor [weak self] in
            let preparation = Task.detached(priority: .userInitiated) {
                let revisions = [snapshot.head, snapshot.index, snapshot.worktree, snapshot.base, snapshot.ours, snapshot.theirs].compactMap { $0 }
                var total = 0
                for revision in revisions where revision.exists {
                    guard !Task.isCancelled, let text = revision.text, !revision.isBinary else { return false }
                    total += text.utf8.count
                    guard total <= 16 * 1024 * 1024 else { return false }
                    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                    guard lines.count <= 100_000, lines.allSatisfy({ $0.utf8.count <= 262_144 }) else { return false }
                }
                return true
            }
            let valid = await withTaskCancellationHandler { await preparation.value } onCancel: { preparation.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.preparingForceCompare = false; self.forceCompare = valid
            if !valid { self.error = comparisonParityText("forceLimit") }
            self.forceTask = nil
        }
    }
    func cancelForceCompare() { forceTask?.cancel(); forceTask = nil; preparingForceCompare = false; forceCompare = false }
    func save(paneID: String) async -> Bool {
        guard !isBusy, let expected = savedWorktree else { return false }
        if !isDirty(paneID) { return true }
        guard let latestSnapshot else {
            error = compareText("The index or working tree changed. Reload before partial staging.")
            return false
        }
        guard canEdit else {
            error = expected.unavailableReason.map { compareText($0) } ?? compareText("File does not exist in this version")
            return false
        }
        isBusy = true; error = nil
        defer { isBusy = false }
        let value = text(in: paneID), hadWorktreeDraft = isDirty("worktree"), hadCurrentDraft = isDirty("current")
        do {
            let before = try await repository.fileComparison(path: path)
            guard before.worktree.matchesStoredRevision(expected), before.hasSameSourceRevisions(as: latestSnapshot) else {
                throw GitError("The index or working tree changed. Reload before partial staging.")
            }
            let source = paneID == "worktree" && usesMergeResultSource ? mergeResultTextSource : revisions[paneID]
            let format = ComparisonTextDecoder.format(of: expected.data ?? source?.data ?? Data(), encoding: preferredEncoding)
            let saved = try await repository.saveWorktree(path: path, text: value, expected: expected,
                format: format, newFileMode: source?.gitMode)
            // Saving changes the clean baseline; it is not a new editor document.
            savedWorktree = saved
            guard await refreshAfterSavedDraft(before.replacing(worktree: saved), destination: \.worktree,
                status: compareText("Saved editor drafts")) else { return false }
            if paneID == "worktree" { draftBaseline = value }
            else {
                versionBaselines[paneID] = value
                if !isHistorical, !hadWorktreeDraft { draft = value; draftBaseline = value }
            }
            if isHistorical, paneID != "current", !hadCurrentDraft { versionDrafts["current"] = value; versionBaselines["current"] = value }
            return true
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)); return false }
    }
    func refreshAfterSavedDraft(_ written: FileComparisonSnapshot,
                                        destination: KeyPath<FileComparisonSnapshot, FileRevisionContent>,
                                        status: String) async -> Bool {
        comparisonDidWrite(expected: written)
        let changed = compareText("The index or working tree changed. Reload before partial staging.")
        do {
            let refreshed = try await repository.fileComparison(path: path)
            guard refreshed[keyPath: destination].matchesStoredRevision(written[keyPath: destination]) else {
                error = changed
                return false
            }
            if refreshed.hasSameSourceRevisions(as: written), refreshed.worktree.matchesStoredRevision(written.worktree) {
                latestSnapshot = refreshed
                await reloadPatch()
            } else {
                error = changed
            }
        } catch {
            self.error = compareText(OperationFailure.message(error, repository: repository.url))
        }
        self.status = status
        return true
    }

    func comparisonDidWrite(expected: FileComparisonSnapshot?) {
        latestSnapshot = expected
        patchGeneration += 1
        partial = nil
        patch = ""
        NotificationCenter.default.post(name: .auvGitWorktreeChanged, object: repository.url)
    }

    func updateIndexDraft(from index: FileRevisionContent) {
        versionDrafts["index"] = index.text ?? ""
        versionBaselines["index"] = versionDrafts["index"]
    }

}
