import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

/// Changed-path set for the tree, rebuilt only when the file snapshot
/// changes instead of on every body pass during a repository switch.
/// `filesGeneration` changes with every published `files` array.
final class ChangedPathsCache {
    var key: (generation: UUID, repository: String, count: Int)?
    var cached: Set<String> = []
    func paths(generation: UUID, repository: String, files: [GitFile]) -> Set<String> {
        let key: (generation: UUID, repository: String, count: Int) = (generation, repository, files.count)
        if let existing = self.key, existing == key { return cached }
        self.key = key
        cached = Set(files.map(\.path))
        return cached
    }
}

struct MainWindow: View {
    @ObservedObject var shortcuts = KeyboardShortcuts.shared
    @State var historySearchFocusRequest: UUID?
    @State var fileShortcutRequest: FilePaneShortcutRequest?
    @State var rebaseCommit: GitCommit?
    @State var shortcutWindow: NSWindow?
    @ObservedObject var store: RepositoryStore
    @State var resetRequest: HistoryResetRequest?
    var usesBorderlessToolbar = false
    var shellToolbarModel: BorderlessToolbarModel? = nil
    var retainsPanels = true
    var isActiveProject = true
    @StateObject var fileFocus = WorkspaceFileFocus()
    @StateObject var historyFocus = WorkspaceFileFocus()
    @StateObject var sidebarFocus = WorkspaceFileFocus()
    @State var repositoryFocusRequest: UUID?
    @StateObject var branchesFocus = WorkspaceFileFocus()
    @StateObject var changesFocus = WorkspaceFileFocus()
    @StateObject var terminals = TerminalSessions()
    @StateObject var authentication = RemoteAuthenticationCoordinator()
    @SettingsValue(SettingsKeys.preferencesFilterCase) var preferenceFilterCase
    @SettingsValue(SettingsKeys.languagePreference) var languageCode
    @State var namePrompt: NamePrompt?
    @FocusState var commitFocused: Bool
    struct NamePrompt: Identifiable {
        let id = UUID()
        let title: String
        let initial: String
        let action: (String) -> Void
    }
    @State var showWorkspaceSearch = false
    @State var showAISettings = false
    @State var aiScopeRepository: GitRepository?
    @StateObject var aiCommit = AICommitController()
    @State var showActivity = false
    @State var showTools = false
    @State var fileTree = false
    @State var changedPathsCache = ChangedPathsCache()
    @State var showCreate = false
    @State var blamePath: String?
    @State var showNetwork = false
    @State var showTags = false
    @State var confirmation: PendingAction?
    @State var trackingBranch: String?
    @State var trackingRepository: GitRepository?
    @State var selectedUpstream = ""
    @State var pullPrompt: PullOperationPrompt?
    @State var fetchResult: FetchResultPrompt?
    @State var forcePushPrompt: ForcePushPrompt?
    @State var firstPushPrompt: FirstBranchPushPrompt?
    @State var mergeAction: MergeActionPrompt?
    @State var mainlineParent = 1
    struct MergeActionPrompt: Identifiable {
        let id = UUID()
        let action: HistoryAction
        let commit: GitCommit
        let repositoryURL: URL
    }
    @Environment(\.colorScheme) var toolbarColorScheme
    struct PendingAction: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let action: () -> Void
        var cancelled: (() -> Void)? = nil
        var informational = false
        var permanentlyDelete: (() -> Void)? = nil
    }
    @ViewBuilder var body: some View {
        if !usesBorderlessToolbar && EightPointWindowShell.usesBorderlessMode {
            toolbarContent
        } else {
            observedContent
            .onChange(of: isActiveProject, initial: true) { _, _ in resetProjectCommandScope() }
            .onDisappear { confirmation?.cancelled?(); confirmation = nil; authentication.cancel() }
            .background {
            repositoryAvailabilityContent.auvGitAlert(item: $confirmation) { action in
            AuvGitAlert(title: action.title, message: action.message, buttons: action.permanentlyDelete != nil ? [
                AuvGitAlertButton(fileContextText("permanentlyDelete"), role: .destructive) { confirmation = nil; action.permanentlyDelete?() },
                AuvGitAlertButton(mainText("cancel"), role: .cancel) { confirmation = nil },
                AuvGitAlertButton(fileContextText("moveToTrash")) { confirmation = nil; action.action() }
            ] : action.informational ? [
                AuvGitAlertButton(mainText("close"), role: .cancel) { confirmation = nil }
            ] : [
                AuvGitAlertButton(mainText("cancel"), role: .cancel) { confirmation = nil; action.cancelled?() },
                AuvGitAlertButton(mainText("continue")) { confirmation = nil; action.action() }
            ])
        }
        .auvGitSheet(item: Binding(get: { handlesStoreEvents ? authentication.request : nil }, set: { if handlesStoreEvents { authentication.request = $0 } })) { request in
            RemoteAuthenticationSheet(request: request, error: authentication.submissionError, isSubmitting: authentication.isSubmitting, submit: { submission in
                Task { await authentication.submit(submission, requestID: request.id, isCurrent: { store.canPresentAuthentication(for: request.repository) }) }
            }, cancel: { authentication.cancel() }, trustHostKey: {
                Task { await authentication.trustHostKey(requestID: request.id, isCurrent: { store.canPresentAuthentication(for: request.repository) }) }
            })
        }
        .auvGitSheet(item: $pullPrompt) { prompt in
            PullOperationConfirmation(hint: prompt.hint, remoteName: prompt.remoteName) { pullPrompt = nil } execute: { operation in
                pullPrompt = nil
                guard store.repository === prompt.repository, !store.isBusy else { return }
                runToolbarNetwork(operation, remoteName: prompt.remoteName)
            }
        }
        .auvGitSheet(item: $fetchResult, focusesOnPresentation: false) { prompt in
            FetchResultSheet(store: store, prompt: prompt) { fetchResult = nil }
        }
        .auvGitSheet(item: $forcePushPrompt) { prompt in
            ForcePushConfirmation(preview: prompt.preview) { forcePushPrompt = nil } execute: {
                forcePushPrompt = nil
                guard store.repository === prompt.repository else { return }
                runToolbarForcePush(prompt)
            }
        }
        .auvGitSheet(item: $firstPushPrompt, focusesOnPresentation: false) { prompt in
            FirstBranchPushSheet(store: store, prompt: prompt, close: { firstPushPrompt = nil }, submit: { remote, branch in
                firstPushPrompt = nil
                store.submitFirstBranchPush(prompt, remote: remote, branch: branch, authentication: authentication)
            })
        }
        .auvGitSheet(isPresented: Binding(get: { trackingBranch != nil }, set: { if !$0 { trackingBranch = nil; trackingRepository = nil } }), onDismiss: { trackingRepository = nil }) {
            VStack(alignment: .leading, spacing: 16) {
                Text(sidebarRefinementText("Set Tracking Branch…")).font(.headline)
                Text(trackingBranch ?? "")
                Text(sidebarRefinementText("Remote Branch")).font(.caption).foregroundStyle(.secondary)
                Picker(sidebarRefinementText("Remote Branch"), selection: $selectedUpstream) {
                    ForEach(store.branches.filter(\.isRemote)) { branch in Text(branch.name).tag("refs/remotes/" + branch.name) }
                }.auvGitCompactPicker().labelsHidden()
                HStack {
                    DialogButton(workflowText("Cancel"), role: .cancel) { trackingBranch = nil; trackingRepository = nil }
                    DialogButton(sidebarRefinementText("Set Tracking Branch…"), prominent: true) {
                        guard let branch = trackingBranch, let repository = trackingRepository, store.repository === repository else { trackingBranch = nil; trackingRepository = nil; return }
                        let upstream = selectedUpstream; trackingBranch = nil; trackingRepository = nil
                        store.operation(sidebarRefinementText("Set Tracking Branch…")) { try await $0.setUpstream(branch: branch, remoteBranch: upstream) }
                    }.disabled(selectedUpstream.isEmpty || store.isBusy)
                }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
            }.padding(24).frame(width: 360)
        }
        .auvGitSheet(item: $namePrompt) { prompt in
            NamePromptSheet(prompt: prompt, onCancel: { namePrompt = nil }) { value in
                namePrompt = nil; prompt.action(value)
            }.id(prompt.id)
        }
        .auvGitSheet(isPresented: $showWorkspaceSearch, focusesOnPresentation: true) { WorkspaceSearchSheet(store: store) }
        .auvGitSheet(item: Binding(get: { handlesStoreEvents ? store.workspaceCommitRequest : nil }, set: { if handlesStoreEvents { store.workspaceCommitRequest = $0 } })) { request in
            WorkspaceCommitSheet(store: store, request: request)
        }
        .auvGitSheet(isPresented: $showAISettings) { AICommitSettingsSheet() }
        .auvGitSheet(isPresented: Binding(get: { aiScopeRepository != nil }, set: { if !$0 { aiScopeRepository = nil } })) {
            AICommitScopeSheet { scope in
                guard let repository = aiScopeRepository, store.repository === repository else { aiScopeRepository = nil; return }
                aiScopeRepository = nil
                aiCommit.generate(store: store, scope: scope)
            }
        }
        .auvGitSheet(isPresented: $showTags) { TagManagementView(store: store) }
        .auvGitSheet(isPresented: $showNetwork) {
            NetworkOperationsView(store: store, submit: { operation in
                showNetwork = false
                if operation == .push { prepareToolbarPush() }
                else if operation == .pull {
                    store.checkNetworkPreflight(.pull) { hint in
                        if let hint, let repository = store.repository { pullPrompt = PullOperationPrompt(repository: repository, hint: hint) }
                        else { runToolbarNetwork(.pull) }
                    }
                }
                else { runToolbarNetwork(operation) }
            }, submitFirstPush: { prompt, remote, branch in
                showNetwork = false
                store.submitFirstBranchPush(prompt, remote: remote, branch: branch, authentication: authentication)
            }, submitForcePush: { prompt in
                showNetwork = false
                runToolbarForcePush(prompt)
            })
        }
        .auvGitSheet(isPresented: $showTools) { RepositoryTools(store: store) }
        .auvGitSheet(isPresented: Binding(
            get: { handlesCreationPresentation && showCreate },
            set: { showCreate = $0 }
        )) { CreateRepositorySheet(store: store).environment(\.isEnabled, true) }
        .background {
            if handlesCreationPresentation { RepositoryCreationAlerts(creation: store.creationOperation) }
        }
        .onReceive(store.creationOperation.$isPresented) { presented in
            if handlesCreationPresentation { showCreate = presented }
        }
        .onChange(of: showCreate) { _, presented in
            if !presented { store.creationOperation.isPresented = false }
        }
        .auvGitSheet(isPresented: Binding(get: { blamePath != nil }, set: { if !$0 { blamePath = nil } })) {
            if let repository = store.repository, let path = blamePath {
                VStack { StructuredHistoryView(repository: repository, blamePath: path, revision: "HEAD"); DialogButton(workflowText("Close"), prominent: true, role: .cancel) { blamePath = nil }.buttonStyle(AuvGitDialogButtonStyle()) }.padding().frame(width: 1000, height: 700)
            }
        }
        .auvGitSheet(item: $resetRequest) { HistoryResetSheet(store: store, request: $0) }
        .auvGitSheet(item: $rebaseCommit) { commit in
            RebaseWorkflowView(store: store, onClose: { rebaseCommit = nil }, initialBase: commit.hash).padding(20).frame(width: 1100, height: 850)
        }
        .auvGitSheet(isPresented: $showActivity) { OperationLogView(store: store) }
        .auvGitSheet(item: $mergeAction) { prompt in
            VStack(alignment: .leading, spacing: 16) {
                Text(interactionText(prompt.action == .cherryPick ? "Cherry-Pick Commit" : "Revert Commit")).font(.headline)
                Text(prompt.commit.subject).lineLimit(3)
                Text(L10n.text("explanation", table: "MergeActions")).font(.caption).foregroundStyle(.secondary)
                Picker(L10n.text("parent", table: "MergeActions"), selection: $mainlineParent) {
                    ForEach(Array(prompt.commit.parents.enumerated()), id: \.offset) { index, hash in
                        Text(L10n.text("parentChoice", table: "MergeActions", arguments: [index + 1, String(hash.prefix(12))])).tag(index + 1)
                    }
                }.auvGitCompactPicker()
                HStack {
                    DialogButton(mainText("cancel"), role: .cancel) { mergeAction = nil }
                    DialogButton(mainText("continue"), prominent: true) {
                        guard store.repositoryURL == prompt.repositoryURL, !store.isBusy, prompt.commit.parents.indices.contains(mainlineParent - 1) else { mergeAction = nil; return }
                        let selected = mainlineParent
                        mergeAction = nil
                        store.operation(interactionText(prompt.action == .cherryPick ? "Cherry-Pick Commit" : "Revert Commit")) { repository in
                            if prompt.action == .cherryPick { try await repository.cherryPick(hash: prompt.commit.hash, mainline: selected) }
                            else { try await repository.revert(hash: prompt.commit.hash, mainline: selected) }
                        }
                    }
                }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
            }.padding(20).frame(width: 360)
        }
        }
        }
    }
    func mainText(_ key: String, _ args: CVarArg...) -> String { L10n.text(key, table: "Main", arguments: args) }
    func confirm(_ title: String, _ message: String, action: @escaping () -> Void) {
        guard confirmation == nil, shortcutWindow?.hasActiveSheet != true else { return }
        let root = store.repositoryURL
        confirmation = PendingAction(title: title, message: message) { guard store.repositoryURL == root else { return }; action() }
    }
}
