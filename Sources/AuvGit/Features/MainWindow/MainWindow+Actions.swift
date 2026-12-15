import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension MainWindow {
    var handlesStoreEvents: Bool { (usesBorderlessToolbar || !EightPointWindowShell.usesBorderlessMode) && (store.workspaceProjects == nil || store.workspaceProjects?.active === store) }
    func resetProjectCommandScope() {
        fileFocus.setDefaultScope(isActiveProject && handlesStoreEvents)
        for scope in [historyFocus, sidebarFocus, branchesFocus, changesFocus] { scope.setDefaultScope(false) }
        if isActiveProject, handlesStoreEvents, let shortcutWindow {
            NativeFocusAppearance.forWindow(shortcutWindow).defaultFileScope = fileFocus
        }
    }

    func historyPane(compact: Bool) -> some View {
        VStack(spacing: 0) {
            if compact {
                HStack(spacing: 8) {
                    AuvGitSectionLabel(title: interactionText("Log"), systemImage: "clock.arrow.circlepath")
                    HistorySearchControl(search: $store.historySearch, focusRequest: historySearchFocusRequest).frame(maxWidth: .infinity)
                    HistoryAuxiliaryBranchMenu(store: store)
                    HistoryDisplayMenu(showMergedCommits: Binding(get: { store.showMergedCommits }, set: { store.setShowMergedCommits($0) }))
                    Button { if let repo = store.repository { LogPresenter.show(repository: repo) } } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 24, height: 24).contentShape(Rectangle())
                    }.buttonStyle(ToolbarRowButtonStyle()).help(interactionText("Expand History")).accessibilityLabel(interactionText("Expand History"))
                }.padding(.horizontal, AuvGitStyle.horizontalInset).frame(height: AuvGitStyle.sectionHeight).auvGitSectionChrome()
            }
            HistoryPane(commits: store.commits, selection: $store.selectedCommit, search: $store.historySearch, isLoading: store.loadingHistory, hasMore: store.hasMore, onLoadMore: { Task { await store.loadHistory(reset: false) } }, isBusy: store.isBusy, onAction: historyAction, onShowChanges: showSelectedJournalLog, compact: compact, showsSearch: !compact, remoteBranchNames: Set(store.branches.filter(\.isRemote).map(\.name)), visibleRemoteBranchNames: store.visibleHistoryRemoteBranchNames, currentBranch: store.branches.first { $0.isCurrent && !$0.isRemote }, localUnpushedCommitHashes: store.localUnpushedCommitHashes, navigationGeneration: store.historyNavigationGeneration, onJump: jumpToCommit, firstParentGraph: store.followsCurrentBranch && !store.showMergedCommits, onFind: { historySearchFocusRequest = UUID() }, authorFilter: $store.historyAuthor, selectedCommitIDs: store.selectedHistoryIDs, onSelectCommits: store.selectJournalRows, virtualRows: [], onGraphDrop: store.performHistoryGraphDrop, overlapLoader: store.loadHistoryOverlap, graphRepositoryIdentity: store.graphRepositoryIdentity, branches: store.branches, graphHeadCommitID: store.graphHeadCommitID, terminalVisible: terminals.visible, toolTipsEnabled: isActiveProject, isActive: isActiveProject && handlesStoreEvents)
                .background(WorkspaceFileFocusRegion(focus: historyFocus).allowsHitTesting(false).accessibilityHidden(true))
        }
    }
    func copyText(_ text: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
    @discardableResult func workspaceShortcut(_ command: ShortcutCommand, fromMenu: Bool = false) -> Bool {
        guard store.workspaceProjects == nil || store.workspaceProjects?.active === store else { return false }
        guard handlesStoreEvents else { return false }
        if fromMenu, command == .stage || command == .unstage {
            performToolbarCommand(command.rawValue); return true
        }
        let journalHasFocus = shortcutWindow?.firstResponder is CompactHistoryTableView
        if !fromMenu, journalHasFocus, let action = command.historyAction {
            guard HistoryBatchCopy.allowsKeyboardAction(action, selectedCount: store.selectedHistoryIDs.count) else { return true }
            if let commit = store.commits.first(where: { $0.hash == store.selectedCommit }) {
                historyAction(action, commit)
                return true
            }
        }
        if command == .reset || command == .resetAdvanced {
            guard let repository = store.repository, !store.isBusy else { return store.repository != nil }
            Task {
                do {
                    if let request = try await store.historyResetRequest(advanced: command == .resetAdvanced) {
                        resetRequest = request
                    }
                } catch { if store.repository === repository { store.report(error) } }
            }
            return true
        }
        if historyFocus.hasFileFocus,
           let action = command.historyAction, let commit = store.commits.first(where: { $0.hash == store.selectedCommit }) {
            historyAction(action, commit); return true
        }
        if command.scopes.contains(.files) {
            guard fileFocus.hasFileFocus, store.repository != nil else { return false }
            if store.isBusy { return true }
            let selection = store.selectedPaths
            switch command {
            case .selectAllFiles:
                guard let shortcutWindow else { return false }
                return fileFocus.selectAll(in: shortcutWindow)
            case .copyFiles:
                guard !selection.isEmpty else { return true }
                fileAction(.copyName, selection)
            case .filterFiles, .showUnversionedFiles, .showIgnoredFiles: fileShortcutRequest = FilePaneShortcutRequest(command: command)
            case .selectCommittable: store.selectedPaths = WorkspaceFileActionTargets.paths(for: .stage, files: store.files, selection: [])
            case .copyPath: fileAction(.copyPath, selection)
            case .copyRelativePath: fileAction(.copyRelativePath, selection)
            case .stage: fileAction(.stage, selection)
            case .unstage: fileAction(.unstage, selection)
            case .discard: fileAction(.discard, selection)
            case .deleteFile: fileAction(.trash, selection)
            case .renameFile: fileAction(.rename, selection)
            case .ignore: fileAction(.ignore, selection)
            case .editFile: fileAction(.open, selection)
            case .showChanges: fileAction(.compare, selection)
            case .blame:
                guard selection.count == 1, let file = store.selectedFile, (!file.isUntracked || file.isStaged) else { return true }
                blamePath = file.path
            default: return false
            }
            return true
        }
        switch command {
        case .activateRepositories: repositoryFocusRequest = UUID()
        case .activateBranches: if let shortcutWindow { branchesFocus.focus(in: shortcutWindow) }
        case .activateFiles: if let shortcutWindow { fileFocus.focus(in: shortcutWindow) }
        case .activateChanges: if let shortcutWindow { changesFocus.focus(in: shortcutWindow, text: true) }
        case .activateHistory: if let shortcutWindow { historyFocus.focus(in: shortcutWindow) }
        case .activateCommit: commitFocused = true
        case .activateOutput: showActivity = true
        case .findObject: showWorkspaceSearch = true
        case .applyStash:
            if sidebarFocus.hasFileFocus && !fromMenu { return false }
            guard store.repository != nil, !store.isBusy else { return true }
            performToolbarCommand("applyStash")
        case .refresh, .refreshAlternate: Task { await store.refresh() }
        case .showLogWindow:
            if let repository = store.repository { LogPresenter.show(repository: repository) }
        case .viewLog:
            if sidebarFocus.hasFileFocus && !fromMenu { return false }
            if fileFocus.hasFileFocus, let path = store.selectedPaths.sorted().first { fileAction(.history, [path]) }
            else if let repository = store.repository { LogPresenter.show(repository: repository) }
        case .clone: store.creationOperation.present(initialClone: true)
        case .commit: guard store.repository != nil, !store.isBusy else { return true }; commitFocused = true
        case .pull, .fetch, .push, .stash:
            guard store.repository != nil, !store.isBusy else { return true }
            performToolbarCommand(command.rawValue)
        case .createBranch:
            guard store.repository != nil, !store.isBusy else { return true }
            performToolbarCommand("newBranch")
        case .createTag:
            guard store.repository != nil, !store.isBusy else { return true }
            askName(interactionText("Create Tag")) { name in store.operation(interactionText("Create Tag")) { try await $0.createTag(name: name, commit: "HEAD") } }
        default: return false
        }
        return true
    }
    func askName(_ title: String, initial: String = "", action: @escaping (String) -> Void) {
        guard namePrompt == nil, shortcutWindow?.hasActiveSheet != true else { return }
        let root = store.repositoryURL
        namePrompt = NamePrompt(title: title, initial: initial) { value in guard store.repositoryURL == root, !store.isBusy else { return }; action(value) }
    }
    func showSelectedJournalLog() {
        guard let repository = store.repository, let hash = store.selectedCommit,
              store.commits.contains(where: { $0.hash == hash }) else { return }
        LogPresenter.show(repository: repository, selectedCommit: hash, applyFilter: true)
    }
    /// Error summarizing a partially completed batch instead of reporting
    /// only the last failure.
    func batchSummaryError(_ label: String, completed: [String], failures: [(String, Error)]) -> GitError {
        let failed = failures.map { "\($0.0) (\($0.1.localizedDescription))" }.joined(separator: ", ")
        return GitError("\(label) partially completed. Completed \(completed.count): \(completed.joined(separator: ", ")). Failed \(failures.count): \(failed)")
    }
    func historyAction(_ action: HistoryAction, _ commit: GitCommit) {
        guard let repository = store.repository else { return }
        if action.isMutation && store.isBusy { return }
        if (action == .cherryPick || action == .revert) && commit.parents.count > 1 {
            mainlineParent = 1
            mergeAction = MergeActionPrompt(action: action, commit: commit, repositoryURL: repository.url)
            return
        }
        switch action {
        case .rebase: rebaseCommit = commit
        case .useCommitMessage:
            let message = commit.body.isEmpty ? commit.subject : commit.body
            if CommitMessageReuse.decision(draft: store.commitMessage, message: message) == .confirmOverwrite {
                confirm(shortcutText("Use Message for Commit"), mainText("replaceDraftMessage")) {
                    store.commitMessage = message; commitFocused = true
                }
            } else {
                store.commitMessage = message; commitFocused = true
            }
        case .reset, .resetAdvanced:
            guard !store.isBusy else { return }
            resetRequest = HistoryResetRequest(commit: commit, repositoryURL: repository.url, advanced: action == .resetAdvanced)
        case .show: CommitDetailPresenter.show(commit: commit, repository: repository)
        case .viewLog: LogPresenter.show(repository: repository, selectedCommit: commit.hash, applyFilter: true)
        case .copyHash: copyText(commit.hash)
        case .copyMessage: copyText(commit.body.isEmpty ? commit.subject : commit.body)
        case .createBranch: askName(interactionText("Create Branch at %@", commit.shortHash)) { name in store.operation(interactionText("Create Branch")) { try await $0.createBranch(name: name, startPoint: commit.hash, switchAfterCreation: true) } }
        case .createTag: askName(interactionText("Create Tag at %@", commit.shortHash)) { name in store.operation(interactionText("Create Tag")) { try await $0.createTag(name: name, commit: commit.hash) } }
        case .checkout: confirm(interactionText("Check Out Commit"), interactionText("Detached Message", commit.shortHash)) { store.operation(interactionText("Check Out Commit")) { try await $0.checkoutCommit(hash: commit.hash) } }
        case .cherryPick: confirm(interactionText("Cherry-Pick Commit"), interactionText("Cherry-Pick Message", commit.shortHash)) { store.operation(interactionText("Cherry-Pick Commit")) { try await $0.cherryPick(hash: commit.hash) } }
        case .revert: confirm(interactionText("Revert Commit"), interactionText("Revert Message", commit.shortHash)) { store.operation(interactionText("Revert Commit")) { try await $0.revert(hash: commit.hash) } }
        }
    }
    func applyStash(_ stash: GitStash, confirms: Bool) {
        guard let repository = store.repository, !store.isBusy else { return }
        let apply = {
            guard store.repository === repository else { return }
            store.operation("应用贮藏") { try await $0.applyStash(stash) }
        }
        if confirms { confirm(mainText("applyTitle", stash.ref), mainText("applyMessage"), action: apply) }
        else { apply() }
    }

    func dropStashes(_ stashes: [GitStash]) {
        guard !stashes.isEmpty, let repository = store.repository, !store.isBusy else { return }
        let title = stashes.count > 1 ? interactionText("Drop %@ Stashes…", String(stashes.count)) : interactionText("Drop Stash…")
        let message = stashes.count > 1
            ? interactionText("Drop Multiple Stashes Message", String(stashes.count), stashes.map { "\($0.ref): \($0.subject)" }.joined(separator: "\n"))
            : interactionText("Drop Stash Message", stashes[0].ref)
        confirm(title, message) {
            guard store.repository === repository else { return }
            store.operation(title) { try await $0.dropStashes(stashes) }
        }
    }
    func sidebarAction(_ action: SidebarAction, _ value: String) {
        switch action {
        case .openRepository: store.requestOpen(URL(fileURLWithPath: value))
        case .revealRepository: NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: value)])
        case .removeRecent: store.removeRecentRepository(value)
        case .copy: copyText(value)
        case .history: store.showHistory(path: nil, ref: value)
        case .fetchRemoteBranches:
            runToolbarNetwork(.fetch, remoteName: value)
        case .pullRemote:
            guard let repository = store.repository, !store.isBusy else { return }
            store.checkNetworkPreflight(.pull) { hint in
                guard store.repository === repository else { return }
                pullPrompt = PullOperationPrompt(repository: repository, hint: hint, remoteName: value)
            }
        case .createLocalBranch:
            askName(interactionText("Create Branch at %@", value), initial: String(value.split(separator: "/", maxSplits: 1).last ?? "")) { name in
                store.operation(sidebarRefinementText("Create Local Branch…")) { try await $0.createBranch(name: name, startPoint: "refs/remotes/" + value, switchAfterCreation: true) }
            }
        case .checkout, .checkoutRemote:
            store.switchBranch(to: value, isRemote: action == .checkoutRemote) { stash in
                confirmation = PendingAction(title: sidebarRefinementText("Changes Saved in Stash"), message: sidebarRefinementText("Auto Stash Retained", String(stash.prefix(12))), action: {}, informational: true)
            }
        case .createBranchFromLocal:
            askName(interactionText("Create Branch at %@", value)) { name in
                store.operation(sidebarRefinementText("Create Branch from This Branch…")) { try await $0.createBranch(name: name, startPoint: "refs/heads/" + value, switchAfterCreation: true) }
            }
        case .merge: confirm(sidebarRefinementText("Merge into Current Branch"), sidebarRefinementText("Merge Branch Message", value, store.branch)) { store.operation(sidebarRefinementText("Merge into Current Branch")) { _ = try await $0.advancedOperation(.merge, first: value, second: "") } }
        case .stopTracking:
            store.operation(sidebarRefinementText("Stop Tracking Remote Branch")) {
                if value.hasPrefix("refs/remotes/") { try await $0.stopTracking(remoteBranch: value) }
                else { try await $0.setUpstream(branch: value, remoteBranch: nil) }
            }
        case .setTracking:
            trackingRepository = store.repository
            selectedUpstream = store.branches.first(where: \.isRemote).map { "refs/remotes/" + $0.name } ?? ""
            trackingBranch = value
        case .rename:
            askName(interactionText("Rename Branch…"), initial: value) { name in
                guard name != value else { return }
                store.operation(interactionText("Rename Branch…")) { try await $0.renameBranch(oldName: value, newName: name) }
            }
        case .delete:
            let repository = store.repository
            confirm(interactionText("Delete Branch…"), interactionText("Delete Branch Message", value)) {
                guard let repository, store.repository === repository else { return }
                deleteLocalBranch(value, repository: repository)
            }
        case .deleteRemote:
            let repository = store.repository
            confirm(sidebarRefinementText("Delete Remote Branch…"), sidebarRefinementText("Delete Remote Branch Message", value)) {
                guard let repository, store.repository === repository else { return }
                executeRemoteBranchDeletion(repository, reference: value)
            }
        case .stashShow: store.showStashHistory(ref: value)
        case .stashApply:
            if let stash = store.stashes.first(where: { $0.ref == value }) { applyStash(stash, confirms: true) }
        case .stashDrop:
            if let stash = store.stashes.first(where: { $0.ref == value }) { dropStashes([stash]) }
        }
    }
    func deleteLocalBranch(_ name: String, repository: GitRepository, force: Bool = false, expectedHash: String? = nil, releasingWorktree: String? = nil) {
        guard store.repository === repository else { return }
        store.operation(interactionText("Delete Branch…"), onFailure: { error in
            guard store.repository === repository else { return }
            if let refusal = error as? BranchDeletionNeedsWorktreeRelease {
                confirm(sidebarRefinementText("Release Worktree Branch…"), sidebarRefinementText("Release Worktree Branch Message", name, refusal.path)) {
                    deleteLocalBranch(name, repository: repository, force: force, expectedHash: refusal.hash, releasingWorktree: refusal.path)
                }
            } else if let refusal = error as? BranchDeletionNeedsForce {
                confirm(sidebarRefinementText("Force Delete Branch…"), sidebarRefinementText("Force Delete Branch Message", name) + "\n" + String(refusal.hash.prefix(12))) {
                    deleteLocalBranch(name, repository: repository, force: true, expectedHash: refusal.hash)
                }
            }
        }) { try await $0.deleteBranch(name: name, force: force, expectedHash: expectedHash, releasingWorktree: releasingWorktree) }
    }
    func executeRemoteBranchDeletion(_ repository: GitRepository, reference: String, credential supplied: NetworkCredential? = nil, credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard store.repository === repository, !store.isBusy else { return }
        Task { @MainActor in
            do {
                let target = try await repository.remoteBranchDestination(reference)
                let credential = await authentication.credential(for: repository, operation: .push, remoteName: target.remote,
                                                                 preferring: supplied)
                guard store.repository === repository, !store.isBusy else { return }
                store.operation(sidebarRefinementText("Delete Remote Branch…"), onFailure: { error in
                    Task { @MainActor in
                        guard store.repository === repository else { return }
                        _ = await authentication.presentIfNeeded(error: error, repository: repository, operation: .push, remoteName: target.remote,
                            isCurrent: { store.canPresentAuthentication(for: repository) }) { retry in
                            executeRemoteBranchDeletion(repository, reference: reference, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget)
                        }
                    }
                }) { active in
                    try await authentication.perform(with: credential) { try await active.deleteRemoteBranch(reference: reference, credential: credential) }
                    await saveToolbarCredentialAfterSuccess(credential, target: credentialSaveTarget, repository: active, operation: .push, remoteName: target.remote)
                }
            } catch { if store.repository === repository { store.report(error) } }
        }
    }
}
