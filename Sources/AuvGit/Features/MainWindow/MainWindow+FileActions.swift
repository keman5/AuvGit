import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension MainWindow {
    func fileAction(_ action: FileAction, _ paths: Set<String>) {
        guard store.pendingRepositoryPath == nil else { return }
        guard let repository = store.repository, let root = store.repositoryURL else { return }
        let files = store.files.filter { paths.contains($0.path) }
        let ordered = paths.sorted()
        switch action {
        case .resolveOurs, .resolveTheirs, .resolveBoth:
            let conflicts = files.filter(\.isConflict).sorted { $0.path < $1.path }
            guard !store.isBusy, !paths.isEmpty, conflicts.count == paths.count else { return }
            let side: ConflictDraft.Side = action == .resolveOurs ? .ours : action == .resolveTheirs ? .theirs : .oursThenTheirs
            let sideLabel = fileContextText(action == .resolveOurs ? "resolveOurs" : action == .resolveTheirs ? "resolveTheirs" : "resolveBoth")
            let targets = conflicts.map(\.path)
            confirm(fileContextText("resolveConflict"),
                    L10n.text("resolveConflictMessage", table: "FileContext", arguments: [targets.count, sideLabel])
                        + "\n\n" + DialogAppearance.fileListSummary(targets)) {
                guard store.repository === repository, !store.isBusy else { return }
                store.operation(fileContextText("resolveConflict"), refreshFilesOnly: true) { repo in
                    try await repo.resolveConflicts(paths: targets, side: side)
                }
            }
        case .recreateConflict:
            guard !store.isBusy,
                  WorkspaceContextEligibility(paths: paths, files: store.files, existing: [], recreatableConflicts: store.recreatableConflicts).canRecreateConflict else { return }
            confirm(fileContextText("recreateConflict"), fileContextText("recreateConflictMessage")) {
                guard store.repository === repository, !store.isBusy else { return }
                store.operation(fileContextText("recreateConflict"), refreshFilesOnly: true) { repo in
                    var completed: [String] = [], failures: [(String, Error)] = []
                    for path in ordered {
                        do { try await repo.recreateConflict(path: path); completed.append(path) }
                        catch { failures.append((path, error)) }
                    }
                    if !failures.isEmpty { throw batchSummaryError("Recreate conflict", completed: completed, failures: failures) }
                }
            }
        case .compare:
            guard paths.count == 1, let path = ordered.first else { return }
            guard let file = files.first else {
                guard FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) else { return }
                ComparePresenter.show(title: path, repository: repository, target: .worktree(path: path, untracked: false))
                return
            }
            let staged = paths == store.selectedPaths ? store.usesStagedDiff(for: file) : (file.isStaged && !file.isUnstaged)
            ComparePresenter.show(title: file.path, repository: repository, target: staged ? .staged(path: file.path) : .worktree(path: file.path, untracked: file.isUntracked))
        case .open:
            for path in ordered { NSWorkspace.shared.open(root.appendingPathComponent(path)) }
        case .reveal: NSWorkspace.shared.activateFileViewerSelecting(ordered.map { root.appendingPathComponent($0) })
        case .history: if let path = ordered.first { store.showHistory(path: path, ref: nil) }
        case .stage, .stageAll:
            let eligible = WorkspaceFileActionTargets.paths(for: .stage, files: store.files, selection: paths)
            let targets = store.files.filter { eligible.contains($0.path) }.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) }
            guard !targets.isEmpty else { return }
            let stage: () -> Void = { _ = store.operation("暂存", refreshFilesOnly: true, fileStatusPaths: targets) { try await $0.stage(paths: targets) } }
            // Stage-all sweeps in whatever is untracked: name large files and
            // nested repositories before they enter the index.
            if action == .stageAll || paths.isEmpty {
                let summary = AutoStageSummary.compute(files: store.files.filter { eligible.contains($0.path) }, root: root)
                if summary.hasWarnings {
                    let warnings = summary.largeFiles.map { L10n.text("Large file over 50 MB: %@", table: "Workflow", arguments: [$0]) }
                        + summary.nestedRepositories.map { L10n.text("Nested Git repository (staged as a gitlink): %@", table: "Workflow", arguments: [$0]) }
                    confirm(mainText("stageAll"), warnings.joined(separator: "\n"), action: stage)
                    return
                }
            }
            stage()
        case .unstage, .unstageAll:
            let eligible = WorkspaceFileActionTargets.paths(for: .unstage, files: store.files, selection: paths)
            let targets = store.files.filter { eligible.contains($0.path) }.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) }
            guard !targets.isEmpty else { return }
            store.operation("取消暂存", refreshFilesOnly: true, fileStatusPaths: targets) { try await $0.unstage(paths: targets) }
        case .discard:
            let targets = WorkspaceFileActionTargets.paths(for: .discard, files: store.files, selection: paths).sorted()
            guard !targets.isEmpty else { return }
            let hasConflict = store.files.contains { $0.isConflict && targets.contains($0.path) }
            var message = interactionText(hasConflict ? "Discard Conflict Workspace Message" : "Discard Workspace Message")
            if hasConflict, store.repositoryOperation != nil {
                message += "\n" + interactionText("Discard Conflict During Operation Message")
            }
            // Fingerprint the targets now; an external edit while the dialog
            // is open aborts the discard instead of being swept into it.
            let fingerprint = try? repository.workspaceTargetFingerprint(paths: targets)
            confirm(interactionText("Discard Working Tree Changes"), message + "\n\n" + DialogAppearance.fileListSummary(targets)) {
                store.operation(interactionText("Discard…"), refreshFilesOnly: true,
                                precondition: { repository in
                                    // Re-check the confirmed fingerprint at
                                    // execution time; discardWorkspace
                                    // checks again inside GitCore.
                                    try repository.verifyWorkspaceTargets(paths: targets, fingerprint: fingerprint)
                                },
                                verify: { repository in
                                    let remaining = try await repository.status()
                                        .filter { targets.contains($0.path) && ($0.isUnstaged || $0.isConflict) }
                                    guard remaining.isEmpty else {
                                        throw GitError("The selected files changed since this was confirmed. Review them and try again.")
                                    }
                                }) {
                    try await $0.discardWorkspace(paths: targets, expectedFingerprint: fingerprint)
                }
            }
        case .rename:
            guard !store.isBusy, ordered.count == 1, let path = ordered.first else { return }
            askName(fileContextText("rename"), initial: path) { destination in
                guard store.repositoryURL == root, !store.isBusy, destination != path else { return }
                store.operation(fileContextText("rename")) { repo in
                    guard repo.url == root else { return }
                    try repo.renameWorkspaceFile(path: path, destination: destination)
                }
            }
        case .ignore:
            guard !store.isBusy, !paths.isEmpty, files.count == paths.count, files.allSatisfy(\.isUntracked) else { return }
            store.operation(fileContextText("ignore")) { repo in
                guard repo.url == root else { return }
                try repo.ignoreWorkspacePaths(ordered, directory: false)
            }
        case .trash:
            guard !store.isBusy, !ordered.isEmpty, confirmation == nil, shortcutWindow?.hasActiveSheet != true else { return }
            // Name every target; directories are deleted recursively
            // (including ignored/untracked contents), so mark them.
            let classified = try? repository.workspaceDeleteTargets(paths: ordered)
            let directories = Set(classified?.directories ?? [])
            let listing = ordered.map { directories.contains($0) ? $0 + " " + fileContextText("directoryContents") : $0 }
            let fingerprint = try? repository.workspaceTargetFingerprint(paths: ordered)
            confirmation = PendingAction(title: fileContextText("deleteTitle"),
                                         message: String(format: fileContextText("deleteCount"), ordered.count)
                                            + "\n\n" + DialogAppearance.fileListSummary(listing)) {
                guard store.repositoryURL == root, !store.isBusy else { return }
                store.operation(fileContextText("trash")) { repo in
                    guard repo.url == root else { return }
                    try repo.verifyWorkspaceTargets(paths: ordered, fingerprint: fingerprint)
                    let key = SettingsKeys.trashRecords(repositoryPath: root.standardizedFileURL.path)
                    var records = SettingsStore.shared.optionalData(for: key).flatMap { try? JSONDecoder().decode([TrashedRepositoryFile].self, from: $0) } ?? []
                    var completed: [String] = [], failures: [(String, Error)] = []
                    for path in ordered {
                        do {
                            records.append(try repo.trashWorkspaceFile(path: path))
                            SettingsStore.shared.set(try JSONEncoder().encode(records), for: key)
                            completed.append(path)
                        } catch { failures.append((path, error)) }
                    }
                    if !failures.isEmpty { throw batchSummaryError("Move to Trash", completed: completed, failures: failures) }
                }
            }
            confirmation?.permanentlyDelete = {
                guard store.repositoryURL == root, !store.isBusy else { return }
                store.operation(fileContextText("permanentlyDelete")) { repo in
                    guard repo.url == root else { return }
                    try repo.verifyWorkspaceTargets(paths: ordered, fingerprint: fingerprint)
                    var completed: [String] = [], failures: [(String, Error)] = []
                    for path in ordered {
                        do {
                            // The confirmation above named these targets,
                            // directories included.
                            try repo.permanentlyDeleteWorkspaceFile(path: path, allowDirectory: true)
                            completed.append(path)
                        } catch { failures.append((path, error)) }
                    }
                    if !failures.isEmpty { throw batchSummaryError("Delete", completed: completed, failures: failures) }
                }
            }
        case .copyName: copyText(ordered.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: "\n"))
        case .copyFiles:
            let urls = ordered.map { root.appendingPathComponent($0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
            guard !urls.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects(urls as [NSURL])
        case .copyPath: copyText(paths.sorted().map { root.appendingPathComponent($0).path }.joined(separator: "\n"))
        case .copyRelativePath: copyText(ordered.joined(separator: "\n"))
        }
    }
}
