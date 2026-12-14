import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension MainWindow {
    var observedContent: some View {
        toolbarContent.onReceive(NotificationCenter.default.publisher(for: .auvGitWorktreeChanged)) { event in
            guard handlesStoreEvents, (event.userInfo?["sourceStore"] as? RepositoryStore) !== store else { return }
            if let url = event.object as? URL, url == store.repositoryURL { Task { await store.refresh() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .auvGitReuseCommitMessage)) { event in
            guard handlesStoreEvents, let url = event.object as? URL, let message = event.userInfo?["message"] as? String, !store.isBusy else { return }
            (event.userInfo?["request"] as? CommitMessageReuseRequest)?.handled = true
            Task { @MainActor in
                if store.repositoryURL != url { await store.open(url) }
                guard store.repositoryURL == url, !store.isBusy else { return }
                shortcutWindow?.makeKeyAndOrderFront(nil)
                if CommitMessageReuse.decision(draft: store.commitMessage, message: message) == .confirmOverwrite {
                    confirm(shortcutText("Use Message for Commit"), mainText("replaceDraftMessage")) {
                        store.commitMessage = message; commitFocused = true
                    }
                } else {
                    store.commitMessage = message; commitFocused = true
                }
            }
        }
        .onChange(of: preferenceFilterCase) { _, _ in if handlesStoreEvents { store.objectWillChange.send() } }
        .onChange(of: store.amend) { _, value in if handlesStoreEvents { fillAmendMessage(value) } }
        .onChange(of: store.selectedPaths) { _, _ in guard handlesStoreEvents, !store.isRestoringViewState else { return }; if let file = store.selectedFile { let staged = file.isStaged && !file.isUnstaged; if store.stagedDiff != staged { store.stagedDiff = staged; return } }; Task { await store.loadDiff() } }
        .onChange(of: store.stagedDiff) { _, _ in guard handlesStoreEvents, !store.isRestoringViewState else { return }; Task { await store.loadDiff() } }
        .onChange(of: store.ignoreWhitespace) { _, _ in guard handlesStoreEvents, !store.isRestoringViewState else { return }; Task { await store.loadDiff() } }
        .onChange(of: store.mode) { _, mode in
            guard handlesStoreEvents, !store.isRestoringViewState else { return }
            if mode == "history" {
                if let repo = store.repository { LogPresenter.show(repository: repo, search: store.historySearch, selectedCommit: store.selectedCommit, applyFilter: true) }
                store.mode = "workspace"
            }
            Task { await store.loadDiff() }
        }
        .onChange(of: store.selectedCommit) { _, _ in guard handlesStoreEvents, !store.isRestoringViewState else { return }; store.historyPrimarySelectionChanged() }
        .onChange(of: store.selectedCommitPath) { _, _ in guard handlesStoreEvents, !store.isRestoringViewState else { return }; Task { await store.loadDiff() } }
        .onChange(of: store.historySearch) { _, _ in guard handlesStoreEvents, !store.isRestoringViewState else { return }; store.scheduleSearch() }
        .onChange(of: store.historyAuthor) { _, _ in guard handlesStoreEvents, !store.isRestoringViewState else { return }; store.scheduleSearch() }
        .onChange(of: store.repositoryURL) { _, directory in
            guard handlesStoreEvents else { return }
            resetProjectCommandScope()
            authentication.cancel()
            aiCommit.cancel()
            if store.workspaceCommitRequest != nil { store.workspaceCommitRequest = nil }
            aiScopeRepository = nil
            if let directory, terminals.visible { terminals.show(for: directory, store: store) }
            else if directory == nil, store.pendingRepositoryPath == nil { terminals.hide() }
        }
        .onChange(of: store.pendingRepositoryPath) { _, path in
            if handlesStoreEvents, path == nil, store.repositoryURL == nil { terminals.hide() }
        }
        .onChange(of: store.openRepositories) { _, paths in if handlesStoreEvents { terminals.retainRepositories(paths) } }
    }
    var repositoryAvailabilityContent: some View {
        Color.clear.frame(width: 0, height: 0).auvGitAlert(item: Binding(get: { handlesStoreEvents ? store.unavailableRepository : nil }, set: { store.unavailableRepository = $0 })) { request in
            if request.directoryToInitialize != nil {
                AuvGitAlert(title: sidebarRefinementText("Initialize Git repository?"),
                    message: sidebarRefinementText("Initialize existing folder message", request.path), buttons: [
                        AuvGitAlertButton(mainText("cancel"), role: .cancel) { store.unavailableRepository = nil },
                        AuvGitAlertButton(sidebarRefinementText("Initialize Git")) { store.initializeProject(request) }
                    ])
            } else {
                AuvGitAlert(title: sidebarRefinementText("Project is unavailable"),
                message: sidebarRefinementText("Remove missing project message", request.path), buttons: [
                    AuvGitAlertButton(mainText("cancel"), role: .cancel) { store.unavailableRepository = nil },
                    AuvGitAlertButton(sidebarRefinementText("Remove from project list")) { store.removeRecentRepository(request.path) }
                ])
            }
        }
    }
    var sidebar: some View { RepositorySidebar(store: store, onAction: sidebarAction, onApplyStash: applyStash, onDropStashes: dropStashes, repositoryFocusRequest: repositoryFocusRequest, branchFocus: branchesFocus, isActiveProject: isActiveProject).background(WorkspaceFileFocusRegion(focus: sidebarFocus).allowsHitTesting(false).accessibilityHidden(true)) }
    var welcome: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.triangle.branch").font(.system(size: 32, weight: .medium)).foregroundStyle(Color.accentColor)
                .frame(width: 64, height: 64).background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            Text("AuvGit").font(.system(size: 28, weight: .semibold)).tracking(-0.6)
            Text(mainText("welcomeSubtitle")).font(.system(size: 13)).foregroundStyle(.secondary)
            Button(mainText("openLocal")) { store.chooseRepository() }.buttonStyle(AuvGitCommitButtonStyle())
            Text([ShortcutCommand.open, .refresh].map { shortcuts.binding($0).displayString + " " + shortcutText($0.title) }.joined(separator: "  ·  ")).font(.caption).foregroundStyle(.tertiary)
        }
    }
    var workspace: some View {
        WorkspacePaneSplit(
            holdsPreviousPresentation: store.pendingRepositoryPath.map { $0 != store.repositoryURL?.path } ?? false,
            compact: terminals.visible,
            files: filesPane,
            diff: diffPane,
            history: historyPane(compact: true),
            commit: commitPane
        ).frame(minHeight: terminals.visible ? 422 : 432, maxHeight: .infinity)
            .frame(maxWidth: .infinity)
    }
    var filesPane: some View {
        VStack(spacing: 0) {
            if let operation = store.repositoryOperation {
                let continuation: RepositoryWorkflow = switch operation {
                case .merge: .mergeContinue
                case .rebase: .rebaseContinue
                case .cherryPick: .cherryContinue
                case .revert: .revertContinue
                }
                let abort: RepositoryWorkflow = switch operation {
                case .merge: .mergeAbort
                case .rebase: .rebaseAbort
                case .cherryPick: .cherryAbort
                case .revert: .revertAbort
                }
                let operationTitle: String = switch operation {
                case .merge: "Merge in progress"
                case .rebase: "Rebase in progress"
                case .cherryPick: "Cherry-pick in progress"
                case .revert: "Revert in progress"
                }
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.branch").accessibilityHidden(true)
                    Text(workflowText(operationTitle))
                        .fontWeight(.medium)
                    Spacer()
                    Button(workflowText(continuation.rawValue)) {
                        store.operation(workflowText(continuation.rawValue)) { repo in
                            guard try await repo.operationState() == operation else { return }
                            guard !(try await repo.status()).contains(where: \.isConflict) else {
                                throw GitError("Resolve conflicts before continuing")
                            }
                            _ = try await repo.advancedOperation(continuation, first: "", second: "")
                        }
                    }.disabled(store.isBusy || store.pendingRepositoryPath != nil || store.workspaceStatusFailure != nil || store.files.contains(where: \.isConflict))
                    Button(workflowText(abort.rawValue)) {
                        guard let repository = store.repository else { return }
                        confirm(workflowText(abort.rawValue), workflowText(abort.rawValue + ".help")) {
                            guard store.repository === repository, store.repositoryOperation == operation else { return }
                            store.operation(workflowText(abort.rawValue)) { repo in
                                guard try await repo.operationState() == operation else { return }
                                _ = try await repo.advancedOperation(abort, first: "", second: "")
                            }
                        }
                    }.disabled(store.isBusy || store.pendingRepositoryPath != nil)
                }.font(.system(size: 12)).padding(.horizontal, AuvGitStyle.horizontalInset).padding(.vertical, 7)
                    .background(Color.orange.opacity(0.12))
                Divider()
            }
            WorkspaceFilesPane(files: store.files, recreatableConflicts: store.recreatableConflicts, statusFailure: store.workspaceStatusFailure == nil ? nil : store.error, automaticallySelectedPath: store.automaticallySelectedPath, initialSelectionReady: store.initialWorkspaceSelectionReady, selection: $store.selectedPaths, filter: $store.fileFilter, treeMode: $fileTree, isBusy: store.isBusy || store.workspaceStatusFailure != nil, onAction: fileAction, treeContent: { paths in workspaceTreeContent(paths) }, repository: store.repository, fileFocus: fileFocus, shortcutRequest: fileShortcutRequest)
            .onChange(of: fileTree) { _, visible in if handlesStoreEvents { store.showsWorkspaceTree = visible } }
        }
    }
    func workspaceTreeContent(_ paths: Set<String>?) -> some View {
        Group {
            if let repository = store.repository {
                WorkspaceTree(repository: repository, openFile: { path in
                    ComparePresenter.show(title: path, repository: repository, target: .worktree(path: path, untracked: store.files.first(where: { $0.path == path })?.isUntracked ?? false))
                }, visiblePaths: paths, selection: $store.selectedPaths, changedPaths: changedPathsCache.paths(generation: store.filesGeneration, repository: repository.url.path, files: store.files), primaryAction: { path in
                    guard !store.isBusy, store.repositoryURL == repository.url else { return }
                    if AuvGitPreferences.doubleClick == "stage", let file = store.files.first(where: { $0.path == path }), !file.isConflict {
                        fileAction(file.isUnstaged ? .stage : .unstage, [path])
                    } else { fileAction(.compare, [path]) }
                }, isBusy: store.isBusy, permitsMutation: { store.pendingRepositoryPath == nil && !store.isBusy && store.repositoryURL == repository.url }, setBusy: { store.isBusy = $0 }, files: store.files, recreatableConflicts: store.recreatableConflicts, refreshID: store.filesGeneration, onAction: { action, targets in
                    guard store.repositoryURL == repository.url else { return }; fileAction(action, targets)
                })
            }
        }
    }
    var diffPane: some View {
        VStack(spacing: 0) {
            if let snapshot = store.conflictPreview, let repository = store.repository {
                WorkspaceConflictPreview(snapshot: snapshot, repository: repository, edits: store.conflictEdits,
                    permitsEditing: !store.isBusy && store.canMutateDisplayedDiff && store.selectedFile?.path == snapshot.path,
                    saveDraft: { await store.saveWorkspaceConflictDraft($0) }, onOpenEditorSearch: { options, replacement in
                    guard !store.isBusy, store.canMutateDisplayedDiff, store.selectedFile?.path == snapshot.path, let repository = store.repository else { return }
                    ComparePresenter.show(title: (snapshot.path as NSString).lastPathComponent, repository: repository,
                        target: .worktree(path: snapshot.path, untracked: false), searchOptions: options, replacement: replacement)
                }, onOpenEditorLine: { pane, line in
                    guard !store.isBusy, store.canMutateDisplayedDiff, store.selectedFile?.path == snapshot.path, let repository = store.repository else { return }
                    ComparePresenter.show(title: (snapshot.path as NSString).lastPathComponent, repository: repository,
                        target: .worktree(path: snapshot.path, untracked: false), initialLine: line, initialPaneID: pane)
                }, isActive: isActiveProject && handlesStoreEvents).id(repository.url.appendingPathComponent(snapshot.path))
            } else {
                DiffPane(text: store.diffText, title: store.diffTitle, isLoading: store.loadingDiff, extraMenuItems: AnyView(workspaceDiffMenuItems), preview: store.staticPreview,
                    leftRevisionTitle: store.diffLeftRevisionTitle, rightRevisionTitle: store.diffRightRevisionTitle,
                    onOpenEditableComparison: editableDiffSearch, isActive: isActiveProject && handlesStoreEvents,
                    scope: store.selectedFile == nil ? nil : Binding(get: { store.effectiveStagedDiff }, set: { store.stagedDiff = $0 }),
                    scopeDisabled: store.displaysHistorySelection,
                    openEditor: store.selectedPaths.count == 1 ? {
                        guard !store.isBusy, store.canMutateDisplayedDiff else { return }
                        fileAction(.compare, store.selectedPaths)
                    } : nil,
                    editorDisabled: store.isBusy || !store.canMutateDisplayedDiff)
            }
        }.background(WorkspaceFileFocusRegion(focus: changesFocus).allowsHitTesting(false).accessibilityHidden(true))
    }
    var editableDiffSearch: ((ComparisonSearchOptions, String) -> Void)? {
        guard store.mode == "workspace", let repository = store.repository, let file = store.selectedFile,
              file.worktreeStatus != "D", !store.isBusy, store.canMutateDisplayedDiff else { return nil }
        return { options, replacement in
            guard !store.isBusy, store.canMutateDisplayedDiff, store.repository === repository, store.selectedFile?.path == file.path else { return }
            ComparePresenter.show(title: (file.path as NSString).lastPathComponent, repository: repository,
                target: store.usesStagedDiff(for: file) ? .staged(path: file.path) : .worktree(path: file.path, untracked: file.isUntracked), searchOptions: options, replacement: replacement)
        }
    }
    @ViewBuilder var workspaceDiffMenuItems: some View {
        Toggle(mainText("ignoreWhitespace"), isOn: $store.ignoreWhitespace)
    }
    var commitPane: some View {
        let state = store.commitPaneState
        return VStack(alignment: .leading, spacing: 8) {
            if terminals.visible {
                ScrollView(.vertical) { commitForm }
            } else { commitForm }
            if let scopeText = state.scopeText {
                Text(scopeText).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Toggle(mainText("amend"), isOn: $store.amend).toggleStyle(.checkbox).font(.caption)
                Spacer()
                Button {
                    store.commit()
                } label: { Label(mainText("commit"), systemImage: "checkmark") }
                    .buttonStyle(AuvGitCommitButtonStyle())
                    .disabled(!state.canCommit)
            }
        }.controlSize(.small).padding(.horizontal, AuvGitStyle.horizontalInset).padding(.bottom, 10).background(AuvGitStyle.canvas)
    }
    func requestAICommit() {
        guard AICommitConfiguration.isConfigured else { showAISettings = true; return }
        if let scope = AICommitScopeChoice.remembered() { aiCommit.generate(store: store, scope: scope) }
        else { aiScopeRepository = store.repository }
    }
    var commitForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                AuvGitSectionLabel(title: mainText("commit"), systemImage: "checkmark.circle")
                if store.stagedCount > 0 {
                    AuvGitBadge(mainText("stagedRatio", store.stagedCount, store.files.count), tint: .green)
                }
                Spacer(minLength: 0)
                if let error = aiCommit.error {
                    FloatingNotice(message: error,
                        guidance: aiCommit.canGenerateSummary ? aiCommitText("Increase the patch limit in AI settings, or generate from file names and change counts. Summary mode cannot describe code details.") : "",
                        command: aiCommit.canGenerateSummary ? (aiCommit.scope == .staged ? "git diff --cached --stat" : "git diff --cached --stat; git diff --stat; git ls-files --others --exclude-standard") : nil,
                        actions: aiCommit.canGenerateSummary && !aiCommit.isLoading ? [
                            (aiCommitText("Generate from summary"), { aiCommit.generate(store: store, scope: aiCommit.scope, summaryOnly: true) }),
                            (aiCommitText("Settings"), { showAISettings = true })
                        ] : [(aiCommitText("Settings"), { showAISettings = true })])
                }
                if aiCommit.isLoading { ProgressView().controlSize(.small); Button { aiCommit.cancel() } label: { Image(systemName: "xmark.circle").frame(width: 24, height: 24).contentShape(Rectangle()) }.buttonStyle(ToolbarRowButtonStyle()).help(aiCommitText("Cancel")) }
                else {
                    Button { requestAICommit() } label: {
                        Label(aiCommitText("Generate"), systemImage: "sparkles")
                            .font(AuvGitStyle.captionMediumFont).foregroundStyle(AuvGitStyle.blue)
                            .padding(.horizontal, 7).frame(height: 24)
                            .background(AuvGitStyle.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                    }
                        .buttonStyle(ToolbarRowButtonStyle()).help(aiCommitText("Generate commit message")).accessibilityLabel(aiCommitText("Generate commit message"))
                        .disabled(store.isBusy || store.repository == nil)
                }
                Menu {
                    Button(aiCommitText("AI Commit Settings…")) { showAISettings = true }
                    Button(aiCommitText("Generation scope…")) { aiScopeRepository = store.repository }
                        .disabled(store.repository == nil || aiCommit.isLoading)
                    Divider()
                    Button(mainText("Add Signed-off-by"), action: addSignoff)
                    Section(refinementText("Recent commit messages")) {
                        if store.recentCommitMessages.isEmpty {
                            Text(refinementText("No recent commit messages"))
                        } else {
                            ForEach(store.recentCommitMessages, id: \.self) { message in
                                Button { store.commitMessage = message } label: {
                                    Text(CommitMessageHistory.menuTitle(message)).lineLimit(1)
                                }
                            }
                        }
                        Divider()
                        Button(refinementText("Clear commit history"), role: .destructive) {
                            store.clearRecentCommitMessages()
                        }.disabled(store.recentCommitMessages.isEmpty)
                    }.disabled(store.repository == nil)
                } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24).contentShape(Rectangle()) }
                    .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
                    .buttonStyle(ToolbarRowButtonStyle()).help(refinementText("Commit options"))
                    .accessibilityLabel(refinementText("Commit options")).disabled(store.isBusy)
            }.frame(height: AuvGitStyle.sectionHeight)
            CommitMessageEditor(text: $store.commitMessage, focused: Binding(get: { commitFocused }, set: { commitFocused = $0 }), placeholder: mainText("commitPlaceholder"))
                .auvGitInputSurface().frame(minHeight: 64, maxHeight: .infinity).disabled(store.pendingRepositoryPath != nil)

        }
    }
    func jumpToCommit(_ value: String) {
        guard let repo = store.repository, !value.isEmpty else { return }
        Task { do { let hash = try await repo.workflowRevision(value); if let commit = try await repo.log(limit: 1, ref: hash).first, store.repositoryURL == repo.url { CommitDetailPresenter.show(commit: commit, repository: repo) } } catch { store.report(error) } }
    }
    func fillAmendMessage(_ value: Bool) {
        guard value, !store.isRestoringViewState, store.commitMessage.isEmpty, let repo = store.repository else { return }
        Task { do {
            let message = try await repo.headCommitMessage()
            // Re-check emptiness on return: text typed while the lookup was
            // in flight must not be overwritten.
            if CommitMessageEditing.shouldFillAmendMessage(currentMessage: store.commitMessage,
                                                            repositoryMatches: store.repositoryURL == repo.url,
                                                            amend: store.amend) {
                store.commitMessage = message
            }
        } catch { store.report(error) } }
    }
    func addSignoff() {
        guard let repo = store.repository else { return }
        Task { do {
            let identity = try await repo.userIdentity()
            if store.repositoryURL == repo.url {
                store.commitMessage = CommitMessageEditing.appendingSignoff(to: store.commitMessage, name: identity.name, email: identity.email)
            }
        } catch { store.report(error) } }
    }
    func statusName(_ status: String) -> String { [" ": "—", "?": mainText("untracked"), "M": mainText("modified"), "A": mainText("added"), "D": mainText("deleted"), "R": mainText("renamed"), "C": mainText("copied"), "U": mainText("conflict"), "T": mainText("type") ][status] ?? status }
    func statusColor(_ status: String) -> Color { switch status { case "?": return .blue; case "A": return .green; case "D": return .red; case "M", "R", "U": return .orange; default: return .secondary } }
}
