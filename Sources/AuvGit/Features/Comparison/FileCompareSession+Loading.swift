import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization

@MainActor extension FileCompareSession {
    func reload() async {
        guard !isBusy else { return }
        cancelForceCompare()
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            let current: FileComparisonSnapshot?
            let snapshot: FileComparisonSnapshot
            if isHistorical, let target {
                snapshot = try await repository.comparisonPreview(target: target)
                // Historical blobs remain viewable when the current path is inaccessible
                // or traverses a symlink. Without a safe live snapshot, disable editing.
                do { current = try await repository.fileComparison(path: path) }
                catch { try Task.checkCancellation(); current = nil }
            } else {
                let live = try await repository.fileComparison(path: path)
                current = live; snapshot = live
            }
            self.snapshot = snapshot
            latestSnapshot = current
            let working = current.map { live in preferredEncoding.map { live.worktree.reinterpreting(as: $0) } ?? live.worktree }
            let indexed = preferredEncoding.map { snapshot.index.reinterpreting(as: $0) } ?? snapshot.index
            savedWorktree = working
            historicalWorktree = isHistorical ? working : nil
            draft = (preferredEncoding.map { snapshot.worktree.reinterpreting(as: $0) } ?? snapshot.worktree).text ?? ""
            draftBaseline = draft; indexDraft = indexed.text ?? ""
            versionDrafts = revisions.filter { $0.key != "worktree" }.mapValues { revision in
                (preferredEncoding.map { revision.reinterpreting(as: $0) } ?? revision).text ?? ""
            }
            versionBaselines = versionDrafts; activePaneID = "worktree"
            await reloadPatch(); status = compareText("Loaded from disk")
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)) }
    }
    func reloadPatch() async {
        patchGeneration += 1
        guard !isHistorical, let comparison = latestSnapshot else { partial = nil; patch = ""; return }
        let generation = patchGeneration, unstage = unstagePartial
        let ignore = ignoreWhitespace, rules = comparisonRules, repository = repository, path = path
        let untracked = !comparison.index.exists && !comparison.isConflict
        do {
            async let partial = repository.partialStaging(path: path, unstage: unstage, snapshot: comparison)
            async let patch = repository.diff(target: .worktree(path: path, untracked: untracked), ignoreWhitespace: ignore)
            let values = try await (partial, patch)
            guard generation == patchGeneration else { return }
            let displayed = try await comparison.worktreeDisplayPatch(fallingBackFrom: values.1, ignoreWhitespace: ignore)
            guard generation == patchGeneration else { return }
            self.partial = values.0; self.patch = rules.filteringPatch(displayed)
        } catch { if generation == patchGeneration { self.error = compareText(OperationFailure.message(error, repository: repository.url)) } }
    }
    enum WorktreeChange {
        case convert(text: String, format: ComparisonTextFormat)
        case restore(FileRevisionContent)
        case delete
    }

    func changeWorktree(_ change: WorktreeChange) async -> Bool {
        guard let expected = latestSnapshot, !isBusy, !isDirty else { return false }
        isBusy = true
        error = nil
        defer { isBusy = false }
        do {
            let written: FileRevisionContent
            let stagesResolution: Bool
            switch change {
            case .convert(let text, let format):
                let current = try await repository.fileComparison(path: path)
                guard current.hasSameSourceRevisions(as: expected) else {
                    throw GitError("The index or working tree changed. Reload before partial staging.")
                }
                written = try await repository.convertWorktree(path: path, text: text, format: format, expected: expected.worktree)
                preferredEncoding = format.encoding
                stagesResolution = false
            case .restore(let source):
                stagesResolution = expected.isConflict
                written = try await repository.restoreComparedVersion(path: path, source: source, expected: expected, resolve: stagesResolution)
            case .delete:
                stagesResolution = expected.isConflict
                written = try await repository.deleteComparedFile(path: path, expected: expected, resolve: stagesResolution)
            }

            replaceWorktreeDraft(with: written)
            let updated = expected.replacing(worktree: written)
            if stagesResolution {
                await refreshAfterStaging(before: updated, status: compareText("Marked resolved and staged"))
            } else {
                _ = await refreshAfterSavedDraft(updated, destination: \.worktree, status: compareText("Saved editor drafts"))
            }
            return true
        } catch let failure as ComparisonResolutionStagingError {
            replaceWorktreeDraft(with: failure.worktree)
            comparisonDidWrite(expected: nil)
            self.error = compareText(OperationFailure.message(failure.cause, repository: repository.url))
            return false
        } catch {
            self.error = compareText(OperationFailure.message(error, repository: repository.url))
            return false
        }
    }

    func replaceWorktreeDraft(with written: FileRevisionContent) {
        let working = preferredEncoding.map { written.reinterpreting(as: $0) } ?? written
        savedWorktree = working
        if isHistorical {
            versionDrafts["current"] = working.text ?? ""
            versionBaselines["current"] = versionDrafts["current"]
        } else {
            draft = working.text ?? ""
            draftBaseline = draft
        }
    }

    func establishRename(from originalPath: String) async -> Bool {
        guard let expected = latestSnapshot, !isBusy, !isDirty else { return false }
        isBusy = true
        error = nil
        defer { isBusy = false }
        do {
            try await repository.prepareRenameIdentity(path: path, originalPath: originalPath, expected: expected)
            await refreshAfterStaging(before: expected, status: compareText("Staged"))
            return true
        } catch {
            self.error = compareText(OperationFailure.message(error, repository: repository.url))
            return false
        }
    }

    func reinterpret(as encoding: ComparisonEncoding) {
        guard !isBusy, !isDirty, let savedWorktree else { return }
        cancelForceCompare()
        preferredEncoding = encoding
        let working = savedWorktree.reinterpreting(as: encoding)
        self.savedWorktree = working
        draft = (isHistorical ? snapshot?.worktree.reinterpreting(as: encoding) : working)?.text ?? ""
        draftBaseline = draft
        versionDrafts = revisions.filter { $0.key != "worktree" }.mapValues { $0.reinterpreting(as: encoding).text ?? "" }
        versionBaselines = versionDrafts
    }
}
