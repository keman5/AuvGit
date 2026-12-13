import AppKit
import SwiftUI
import Combine
import GitCore
import AuvGitLocalization

/// Phase 3: log window commit details, changed files and mutation
/// actions, split from LogWindow.swift (400-line file limit).
extension LogWindowContent {
    var commitMetadata: some View {
        Group {
            if let commit {
                let comparisonTitle = store.historyComparisonRange.map {
                    historyEndpointTitle($0.from) + " → " + historyEndpointTitle($0.to)
                }
                let isStash = store.historyStashHash == commit.hash || store.stashes.contains { $0.hash == commit.hash }
                LogCommitMetadata(commit: commit, files: store.commitFiles,
                                  lineStats: LogMetadataPresentation.showsLineStats(comparisonTitle: comparisonTitle, isStash: isStash) ? commitLineStats : nil,
                                  comparisonTitle: comparisonTitle)
            }
            else { AuvGitEmptyState(title: logText("Select a commit"), systemImage: "clock.arrow.circlepath") }
        }.background(AuvGitStyle.canvas)
    }
    func loadCommitLineStats() async {
        commitLineStats = nil
        guard let hash = store.selectedCommit, let repository = store.repository else { return }
        do {
            let stats = try await repository.commitLineStats(hash: hash)
            guard !Task.isCancelled, store.repository === repository, store.selectedCommit == hash else { return }
            commitLineStats = stats
        } catch { }
    }
    var changedFiles: some View {
        VStack(spacing: 0) {
            HistoryComparisonControls(store: store)
            AuvGitPaneHeader(title: historyActionText("files"), systemImage: "doc.on.doc", count: store.commitFiles.count)
            if store.selectedCommit == nil { AuvGitEmptyState(title: logText("Select a commit"), systemImage: "doc.on.doc") }
            else if store.commitFiles.isEmpty { AuvGitEmptyState(title: historyActionText("noFiles"), systemImage: "doc.on.doc") }
            else {
                Table(LogFileSorting.sorted(store.commitFiles, by: fileSortOrder), selection: ListSelectionState.binding($fileRange, primary: $store.selectedCommitPath, orderedIDs: LogFileSorting.sorted(store.commitFiles, by: fileSortOrder).map(\.path)),
                      sortOrder: Binding(get: { fileSortOrder }, set: { fileSortOrder = LogFileSorting.cycle($0, after: fileSortOrder) })) {
                    TableColumn(L10n.text("name", table: "Files"), value: \.logFileName) { file in
                        Label(file.logFileName, systemImage: "doc")
                            .font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                            .help(file.logFileName)
                    }.width(min: 100, ideal: 150)
                    TableColumn(designWorkspaceText("Status"), value: \.status) { file in
                        let key = ["M": "modified", "A": "added", "D": "deleted", "R": "renamed", "C": "copied", "T": "type", "U": "conflict"][String(file.status.prefix(1))]
                        Text(String(file.status.prefix(1)))
                            .font(.system(size: 11, design: .monospaced)).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .foregroundStyle(store.selectedCommitPath == file.path ? Color.primary : file.status.hasPrefix("D") ? Color.red : file.status.hasPrefix("A") ? Color.green : Color.orange)
                            .help(key.map { L10n.text($0, table: "Files") } ?? file.status)
                    }.width(36)
                    TableColumn(workflowText("File path"), value: \.path) { file in
                        Text(file.path).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(store.selectedCommitPath == file.path ? Color.primary : Color.secondary)
                            .help(file.logPathHelp)
                    }.width(min: 100, ideal: 190)
                }.tableStyle(.inset(alternatesRowBackgrounds: true)).scrollContentBackground(.hidden)
                    .contextMenu(forSelectionType: String.self) { paths in
                        if let path = HistoryContextTarget.resolve(selected: paths, primary: store.selectedCommitPath) {
                            Button(interactionText("Show Changes")) { compare(path) }.configuredShortcut(.showChanges, using: shortcuts)
                            if let root = store.repositoryURL {
                                let fileURL = root.appendingPathComponent(path)
                                let exists = FileManager.default.fileExists(atPath: fileURL.path)
                                Divider()
                                Button(L10n.text("copyPath", table: "Files")) { copy(paths.sorted().map { root.appendingPathComponent($0).path }.joined(separator: "\n")) }
                                Divider()
                                Button(L10n.text("open", table: "Files")) { NSWorkspace.shared.open(fileURL) }.disabled(!exists)
                                Button(L10n.text("reveal", table: "Files")) { NSWorkspace.shared.activateFileViewerSelecting([fileURL]) }.disabled(!exists)
                            }
                        }
                    } primaryAction: { paths in if let path = HistoryContextTarget.resolve(selected: paths, primary: store.selectedCommitPath) { compare(path) } }
            }
        }.background(AuvGitStyle.canvas)
    }
    func loadTags() async {
        guard let repository = store.repository else { return }
        if tagsLoading { tagsReloadPending = true; return }
        tagsLoading = true
        defer {
            tagsLoading = false
            if tagsReloadPending { tagsReloadPending = false; Task { await loadTags() } }
        }
        let token = UUID(); tagsRequest = token
        do {
            let loaded = try await repository.managedTags()
            guard tagsRequest == token, store.repository === repository else { return }
            tags = loaded; lastTagsError = nil
        } catch {
            guard tagsRequest == token, store.repository === repository else { return }
            // Pagination retriggers this often; report each failure once.
            let message = error.localizedDescription
            if lastTagsError != message { lastTagsError = message; store.report(error) }
        }
    }
    func compare(_ path: String) {
        guard let repository = store.repository, let target = store.historyComparisonTarget(for: path) else { return }
        ComparePresenter.show(title: path, repository: repository, target: target)
    }
    func jump(_ value: String) {
        guard let repository = store.repository, !value.isEmpty, !store.isBusy else { return }
        let token = UUID(); jumpRequest = token
        Task {
            do {
                let hash = try await repository.workflowRevision(value)
                guard jumpRequest == token, store.repository === repository else { return }
                guard let commit = try await repository.log(limit: 1, ref: hash).first else {
                    if jumpRequest == token, store.repository === repository {
                        store.report(GitError(logText("Selected commit was not found in the loaded history.")))
                    }
                    return
                }
                guard jumpRequest == token, store.repository === repository else { return }
                if store.commits.contains(where: { $0.hash == hash }) {
                    store.selectedCommit = hash
                } else {
                    // Never append an out-of-query commit to a filtered list;
                    // open its details instead, like the main window jump.
                    CommitDetailPresenter.show(commit: commit, repository: repository)
                }
            } catch {
                if jumpRequest == token, store.repository === repository { store.report(error) }
            }
        }
    }
    func copy(_ text: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
    func historyAction(_ action: HistoryAction, _ commit: GitCommit) {
        guard let repository = store.repository else { return }
        switch action {
        case .rebase: guard !store.isBusy else { return }; rebaseCommit = commit
        case .useCommitMessage:
            let request = CommitMessageReuseRequest()
            NotificationCenter.default.post(name: .auvGitReuseCommitMessage, object: repository.url,
                userInfo: ["message": commit.body.isEmpty ? commit.subject : commit.body, "request": request])
            if !request.handled {
                store.report(GitError(logText("Open the main window to use this commit message.")))
            }
        case .reset, .resetAdvanced:
            guard !store.isBusy else { return }
            resetRequest = HistoryResetRequest(commit: commit, repositoryURL: repository.url, advanced: action == .resetAdvanced)
        case .viewLog: LogPresenter.show(repository: repository, selectedCommit: commit.hash, applyFilter: true)
        case .show: CommitDetailPresenter.show(commit: commit, repository: repository)
        case .copyHash: copy(commit.hash)
        case .copyMessage: copy(commit.body.isEmpty ? commit.subject : commit.body)
        default: guard !store.isBusy else { return }; name = ""; parent = 1; switchAfterBranch = true; mutationError = nil; mutation = Mutation(action: action, commit: commit)
        }
    }
    func mutationSheet(_ request: Mutation) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(historyActionText(request.action.rawValue)).font(.title3.weight(.semibold))
            Text(request.commit.subject).font(.system(size: 13)).lineLimit(3)
            Text(request.commit.hash).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
            if request.action == .createBranch || request.action == .createTag {
                TextField(logText("Name"), text: $name).textFieldStyle(.roundedBorder)
                if request.action == .createBranch {
                    Toggle(logText("Switch to the new branch after creation"), isOn: $switchAfterBranch)
                        .toggleStyle(.checkbox)
                }
            } else {
                Text(logText("This operation changes the repository. Review the selected commit before continuing.")).font(.caption).foregroundStyle(.secondary)
            }
            if [.cherryPick, .revert].contains(request.action), request.commit.parents.count > 1 {
                Text(L10n.text("explanation", table: "MergeActions")).font(.caption).foregroundStyle(.secondary)
                Picker(L10n.text("parent", table: "MergeActions"), selection: $parent) {
                    ForEach(Array(request.commit.parents.enumerated()), id: \.offset) { index, hash in
                        Text(L10n.text("parentChoice", table: "MergeActions", arguments: [index + 1, String(hash.prefix(12))])).tag(index + 1)
                    }
                }
            }
            if let mutationError { Text(mutationError).font(.caption).foregroundStyle(.red) }
            HStack {
                DialogButton(workflowText("Cancel"), role: .cancel) { mutation = nil }
                DialogButton(workflowText("Continue"), prominent: true) { perform(request) }
                    .disabled(store.isBusy || ([.createBranch, .createTag].contains(request.action) && name.trimmingCharacters(in: .whitespaces).isEmpty))
            }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
        }.padding(22).frame(width: 360)
    }
    func perform(_ request: Mutation) {
        let name = name.trimmingCharacters(in: .whitespaces), mainline = request.commit.parents.count > 1 ? parent : nil
        let switchAfter = switchAfterBranch
        mutationError = nil
        let started = store.operation(historyActionText(request.action.rawValue), onFailure: { error in
            // Keep the sheet and the typed name so the user can fix and retry.
            if mutation == nil {
                mutationError = OperationFailure.display(error.localizedDescription)
                mutation = request
            }
        }) { repository in
            switch request.action {
            case .createBranch: try await repository.createBranch(name: name, startPoint: request.commit.hash, switchAfterCreation: switchAfter)
            case .createTag: try await repository.createTag(name: name, commit: request.commit.hash)
            case .checkout: try await repository.checkoutCommit(hash: request.commit.hash)
            case .cherryPick: try await repository.cherryPick(hash: request.commit.hash, mainline: mainline)
            case .revert: try await repository.revert(hash: request.commit.hash, mainline: mainline)
            default: break
            }
        }
        if started {
            mutation = nil
        } else {
            // The operation never started (busy / status failure): say so and
            // keep the sheet open instead of a silent fake success.
            mutationError = store.workspaceStatusFailure ?? L10n.text("busy", table: "HistoryReset")
        }
    }
    func stashApplySheet(_ stash: GitStash) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.text("applyTitle", table: "Main", arguments: [stash.ref])).font(.title3.weight(.semibold))
            Text(stash.subject).font(.system(size: 13)).lineLimit(3)
            Text(L10n.text("applyMessage", table: "Main")).font(.caption).foregroundStyle(.secondary)
            if let stashApplyError { Text(stashApplyError).font(.caption).foregroundStyle(.red) }
            HStack {
                DialogButton(workflowText("Cancel"), role: .cancel) { stashApplyRequest = nil }
                DialogButton(interactionText("Apply Stash…"), prominent: true) {
                    stashApplyError = nil
                    let started = store.operation(interactionText("Apply Stash…"), onFailure: { error in
                        if stashApplyRequest == nil {
                            stashApplyError = OperationFailure.display(error.localizedDescription)
                            stashApplyRequest = stash
                        }
                    }) { try await $0.applyStash(stash) }
                    if started {
                        stashApplyRequest = nil
                    } else {
                        stashApplyError = store.workspaceStatusFailure ?? L10n.text("busy", table: "HistoryReset")
                    }
                }.disabled(store.isBusy)
            }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
        }.padding(22).frame(width: 360)
    }
}
