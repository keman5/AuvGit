import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

/// Changed-path set for the tree, rebuilt only when the file snapshot
/// changes instead of on every body pass during a repository switch.
/// `filesGeneration` changes with every published `files` array.
final class ChangedPathsCache {
    private var key: (generation: UUID, repository: String, count: Int)?
    private var cached: Set<String> = []
    func paths(generation: UUID, repository: String, files: [GitFile]) -> Set<String> {
        let key: (generation: UUID, repository: String, count: Int) = (generation, repository, files.count)
        if let existing = self.key, existing == key { return cached }
        self.key = key
        cached = Set(files.map(\.path))
        return cached
    }
}

struct MainWindow: View {
    @ObservedObject private var shortcuts = KeyboardShortcuts.shared
    @State private var historySearchFocusRequest: UUID?
    @State private var fileShortcutRequest: FilePaneShortcutRequest?
    @State private var rebaseCommit: GitCommit?
    @State private var shortcutWindow: NSWindow?
    @ObservedObject var store: RepositoryStore
    @State private var resetRequest: HistoryResetRequest?
    var usesBorderlessToolbar = false
    var shellToolbarModel: BorderlessToolbarModel? = nil
    var retainsPanels = true
    var isActiveProject = true
    @StateObject private var fileFocus = WorkspaceFileFocus()
    @StateObject private var historyFocus = WorkspaceFileFocus()
    @StateObject private var sidebarFocus = WorkspaceFileFocus()
    @State private var repositoryFocusRequest: UUID?
    @StateObject private var branchesFocus = WorkspaceFileFocus()
    @StateObject private var changesFocus = WorkspaceFileFocus()
    @StateObject private var terminals = TerminalSessions()
    @StateObject private var authentication = RemoteAuthenticationCoordinator()
    @AppStorage("preferences.filterCase") private var preferenceFilterCase = "insensitive"
    @AppStorage(L10n.preferenceKey) private var languageCode = "system"
    @State private var namePrompt: NamePrompt?
    @FocusState private var commitFocused: Bool
    struct NamePrompt: Identifiable {
        let id = UUID()
        let title: String
        let initial: String
        let action: (String) -> Void
    }
    @State private var showWorkspaceSearch = false
    @State private var showAISettings = false
    @State private var aiScopeRepository: GitRepository?
    @StateObject private var aiCommit = AICommitController()
    @State private var showActivity = false
    @State private var showTools = false
    @State var fileTree = false
    @State private var changedPathsCache = ChangedPathsCache()
    @State private var showCreate = false
    @State private var blamePath: String?
    @State private var showNetwork = false
    @State private var showTags = false
    @State private var confirmation: PendingAction?
    @State private var trackingBranch: String?
    @State private var trackingRepository: GitRepository?
    @State private var selectedUpstream = ""
    @State private var pullPrompt: PullOperationPrompt?
    @State private var fetchResult: FetchResultPrompt?
    @State private var forcePushPrompt: ForcePushPrompt?
    @State private var firstPushPrompt: FirstBranchPushPrompt?
    @State private var mergeAction: MergeActionPrompt?
    @State private var mainlineParent = 1
    private struct MergeActionPrompt: Identifiable {
        let id = UUID()
        let action: HistoryAction
        let commit: GitCommit
        let repositoryURL: URL
    }
    @Environment(\.colorScheme) private var toolbarColorScheme
    struct PendingAction: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let action: () -> Void
        var cancelled: (() -> Void)? = nil
        var informational = false
        var permanentlyDelete: (() -> Void)? = nil
    }
    private var windowContent: some View {
        VStack(spacing: 0) {
            if usesBorderlessToolbar, let model = shellToolbarModel {
                BorderlessToolbarView(model: model, commands: shellCommands) { command, text in
                    shellCommandControl(command, showsText: text)
                }.background(WorkspaceFileFocusRegion(focus: fileFocus, toolbar: true).allowsHitTesting(false).accessibilityHidden(true))
            }
            if retainsPanels {
                VSplitView {
                    HSplitView {
                        sidebar.frame(minWidth: 190, idealWidth: 225, maxWidth: 245)
                        if store.repository != nil || store.pendingRepositoryPath != nil { workspace.frame(minWidth: 640) }
                        else { welcome.frame(maxWidth: .infinity, maxHeight: .infinity) }
                    }.frame(minHeight: terminals.visible ? 464 : 450)
                    if terminals.visible, let directory = store.repositoryURL {
                        TerminalPane(terminals: terminals, store: store, directory: directory)
                            .frame(minHeight: 160, idealHeight: 240)
                            .id(TerminalConfiguration.identity(for: directory))
                    }
                }
            } else { Color.clear.frame(minHeight: 450) }
            Divider()
            HStack(spacing: 8) {
                if store.isBusy || store.creationOperation.busy { ProgressView().controlSize(.mini) }
                else { Circle().fill(store.error == nil ? Color.green : .orange).frame(width: 6, height: 6) }
                Text(L10n.text("stagedRatio", table: "Main", arguments: [store.stagedCount, store.files.count]))
                    .monospacedDigit().fixedSize(horizontal: true, vertical: false).layoutPriority(1)
                Divider().frame(height: 14)
                Button { showActivity = true } label: {
                    Text(store.footerStatus).lineLimit(1).truncationMode(.tail)
                        .frame(minHeight: 24, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).help(store.footerStatus).accessibilityLabel(refinementText("Open operation log") + ": " + store.footerStatus)
                Spacer(minLength: 0)
                if store.canCancelUserOperation || store.creationOperation.busy {
                    Button(networkText("cancel")) {
                        store.cancelUserOperation()
                        store.creationOperation.cancel()
                    }.buttonStyle(.bordered).controlSize(.mini)
                }
                if let fraction = store.visibleProgress?.fraction, store.isBusy || store.creationOperation.busy {
                    ProgressView(value: fraction).frame(width: 90)
                    Text("\(Int(fraction * 100))%").monospacedDigit()
                }
                if !store.branch.isEmpty {
                    Label(store.branch, systemImage: "arrow.triangle.branch")
                        .font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 180, alignment: .trailing)
                }
                Button { terminals.toggle(for: store.repositoryURL, store: store) } label: { Image(systemName: "terminal").frame(width: 24, height: 24).contentShape(Rectangle()) }.buttonStyle(ToolbarRowButtonStyle()).help(terminalText("toggle")).accessibilityLabel(terminalText("toggle")).disabled(store.repository == nil)
                Button { showActivity = true } label: { Image(systemName: "list.bullet.rectangle").frame(width: 24, height: 24).contentShape(Rectangle()) }.buttonStyle(ToolbarRowButtonStyle()).help(mainText("activity")).accessibilityLabel(mainText("activity"))
            }.font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 12).frame(height: 28).auvGitChrome()
        }
        .background(AuvGitStyle.canvas)
        .controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6))
        .frame(minHeight: terminals.visible ? 750 : 680)
        .navigationTitle(store.highlightedRepositoryPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "AuvGit")
        .background(TerminalShortcutMonitor(isActive: store.workspaceProjects == nil || store.workspaceProjects?.active === store) {
            terminals.toggle(for: store.repositoryURL, store: store)
        }.frame(width: 0, height: 0))
        .background(WorkspaceKeyboardRegion(action: { workspaceShortcut($0) }, onWindow: { window in
            shortcutWindow = window
            if handlesStoreEvents, let window { NativeFocusAppearance.forWindow(window).defaultFileScope = fileFocus }
        }, menuAction: { workspaceShortcut($0, fromMenu: true) }).allowsHitTesting(false).accessibilityHidden(true))
    }
    @ViewBuilder private var toolbarContent: some View {
        if usesBorderlessToolbar { installedContent }
        else if EightPointWindowShell.usesBorderlessMode {
            // The bootstrap window owns the scene, but only the visible shell renders workspace panels.
            Color.clear.frame(minWidth: 1000, minHeight: 680)
                .background(TitlebarToolbarSupport(shellContent: makeShellContent).frame(width: 0, height: 0))
        }
        else { nativeToolbarContent }
    }
    private func makeShellContent(_ model: BorderlessToolbarModel) -> NSView {
        if let projects = store.workspaceProjects {
            return NSHostingView(rootView: WorkspaceProjectsView(projects: projects, usesBorderlessToolbar: true, shellToolbarModel: model).nativeFocusRoot())
        }
        return NSHostingView(rootView: MainWindow(store: store, usesBorderlessToolbar: true, shellToolbarModel: model).nativeFocusRoot())
    }
    private var installedContent: some View {
        // Recreate localized descendants without recreating MainWindow's session owner.
        windowContent.id(languageCode)
            .background {
                if store.workspaceProjects == nil || store.workspaceProjects?.active === store {
                    TitlebarToolbarSupport(shellContent: makeShellContent, hidesNativeToolbar: usesBorderlessToolbar, shellWindowTitle: usesBorderlessToolbar ? (store.highlightedRepositoryPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "AuvGit") : nil).frame(width: 0, height: 0)
                }
            }
            .modifier(ToolbarWindowTitleRemoval())
    }
    private var nativeToolbarContent: some View {
        installedContent
            // Version the customization identity: the old AppKit-injected identifiers
            // cannot be restored into SwiftUI's item storage. Keep other preferences intact.
            .toolbar(id: "AuvGit.mainToolbar.design.v7") {
                ToolbarItem(id: "pull") {
                    Button { performToolbarCommand("pull") } label: { toolbarLabel(mainText("pull"), systemImage: "arrow.down.to.line") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6)).help(mainText("pull")).disabled(store.repository == nil || store.isBusy)
                }.compactMainToolbarItem()
                ToolbarItem(id: "push") {
                    Button { performToolbarCommand("push") } label: { toolbarLabel(mainText("push"), systemImage: "arrow.up.to.line") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6)).help(mainText("push")).disabled(store.repository == nil || store.isBusy)
                }.compactMainToolbarItem()
                if #available(macOS 26.0, *) { ToolbarSpacer(.flexible) }
                ToolbarItem(id: "stage") {
                    Button { performToolbarCommand("stage") } label: { toolbarLabel(mainText("stage"), systemImage: "plus.circle") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6)).help(refinementText("Stage selected files, or all eligible files when none are selected")).disabled(!toolbarCanStage)
                }.compactMainToolbarItem()
                ToolbarItem(id: "unstage") {
                    Button { performToolbarCommand("unstage") } label: { toolbarLabel(mainText("unstage"), systemImage: "minus.circle") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6)).help(refinementText("Unstage selected files, or all eligible files when none are selected")).disabled(!toolbarCanUnstage)
                }.compactMainToolbarItem()
                ToolbarItem(id: "discard") {
                    Button { performToolbarCommand("discard") } label: { toolbarLabel(refinementText("Discard"), systemImage: "arrow.uturn.backward") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6)).help(refinementText("Discard selected unstaged changes, or all eligible changes when none are selected")).disabled(!toolbarCanDiscard)
                }.compactMainToolbarItem()
                ToolbarItem(id: "stash") {
                    Button { performToolbarCommand("stash") } label: { toolbarLabel(mainText("stash"), systemImage: "archivebox") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6)).help(mainText("stash")).disabled(store.repository == nil || store.isBusy || store.files.isEmpty)
                }.compactMainToolbarItem()
                ToolbarItem(id: "applyStash") {
                    UnifiedToolbarSplitButton(title: interactionText("Apply Stash…"), action: { performToolbarCommand("applyStash") }) {
                        toolbarLabel(refinementText("Apply"), systemImage: "archivebox.fill")
                    } menu: {
                        ForEach(store.stashes) { stash in
                            Button { applyStash(stash, confirms: true) } label: { Text(stashMenuTitle(stash)).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading) }
                        }
                    }
                    .boundedMenu(width: 230)
                    .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6)).help(interactionText("Apply Stash…"))
                    .disabled(store.repository == nil || store.isBusy || store.stashes.isEmpty)
                }.compactMainToolbarItem()
                if #available(macOS 26.0, *) { ToolbarSpacer(.flexible) }
                ToolbarItem(id: "refresh") {
                    Button { performToolbarCommand("refresh") } label: { toolbarLabel(mainText("refresh"), systemImage: "arrow.clockwise") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6)).help(shortcutText(ShortcutCommand.refresh.title) + " " + shortcuts.binding(.refresh).displayString).disabled(store.repository == nil || store.isBusy)
                }.compactMainToolbarItem()
                ToolbarItem(id: "create") {
                    Button { performToolbarCommand("create") } label: { toolbarLabel(refinementText("Create"), systemImage: "folder.badge.plus") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6)).help(workflowText("Create Repository")).disabled(store.isBusy)
                }.compactMainToolbarItem()
                ToolbarItem(id: "open") {
                    Button { store.chooseRepository() } label: { toolbarLabel(mainText("open"), systemImage: "folder.badge.plus") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6)).help(shortcutText(ShortcutCommand.open.title) + " " + shortcuts.binding(.open).displayString).disabled(store.isBusy)
                }.compactMainToolbarItem().defaultCustomization(.hidden)
                ToolbarItem(id: "fetch") {
                    Button { runToolbarNetwork(.fetch) } label: { toolbarLabel(mainText("fetch"), systemImage: "arrow.down.to.line") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32))
                        .disabled(store.repository == nil || store.isBusy)
                }.compactMainToolbarItem().defaultCustomization(.hidden)
                ToolbarItem(id: "commit") {
                    Button { store.mode = "workspace"; commitFocused = true } label: { toolbarLabel(mainText("commit"), systemImage: "checkmark.square") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32))
                        .disabled(store.repository == nil || store.isBusy)
                }.compactMainToolbarItem().defaultCustomization(.hidden)
                ToolbarItem(id: "newBranch") {
                    Button { askName(mainText("createBranch")) { name in store.operation("创建分支") { try await $0.createBranch(name: name) } } } label: { toolbarLabel(mainText("newBranch"), systemImage: "arrow.triangle.branch") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32))
                        .disabled(store.repository == nil || store.isBusy)
                }.compactMainToolbarItem().defaultCustomization(.hidden)
                ToolbarItem(id: "network") {
                    Button { showNetwork = true } label: { toolbarLabel(workflowText("Network"), systemImage: "point.3.connected.trianglepath.dotted") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32))
                        .disabled(store.repository == nil || store.isBusy)
                }.compactMainToolbarItem().defaultCustomization(.hidden)
                ToolbarItem(id: "tags") {
                    Button { showTags = true } label: { toolbarLabel(workflowText("Tag Management"), systemImage: "tag") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32))
                        .disabled(store.repository == nil || store.isBusy)
                }.compactMainToolbarItem().defaultCustomization(.hidden)
                ToolbarItem(id: "search") {
                    Button { showWorkspaceSearch = true } label: { toolbarLabel(designWorkspaceText("Search files, commits, branches…"), systemImage: "magnifyingglass") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32))
                        .disabled(store.repository == nil)
                }.compactMainToolbarItem().defaultCustomization(.hidden)
                ToolbarItem(id: "tools") {
                    Menu {
                        Button(workflowText("Repository Tools")) { showTools = true }
                        Button(workflowText("Network")) { showNetwork = true }
                        Button(workflowText("Tag Management")) { showTags = true }
                        Button(designWorkspaceText("Search files, commits, branches…")) { showWorkspaceSearch = true }
                        Divider()
                        Button(refinementText("Open in Finder")) {
                            if let repository = store.repository { NSWorkspace.shared.open(repository.url) }
                        }.disabled(store.repository == nil)
                        Divider()
                        Button(aiCommitText("Settings")) { showAISettings = true }
                    } label: { toolbarLabel(refinementText("More"), systemImage: "ellipsis").frame(minHeight: 24).contentShape(Rectangle()) }
                        .menuIndicator(.hidden).menuStyle(.borderlessButton).frame(height: 28).buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6)).help(refinementText("More")).disabled(store.isBusy)
                }.compactMainToolbarItem()
            ToolbarItem(id: "language") {
                Menu {
                    ForEach(AppLanguage.allCases) { language in
                        Button { languageCode = language.rawValue } label: {
                            HStack {
                                Text(language.rawValue == "system" ? mainText("systemLanguage") : language.nativeName)
                                if languageCode == language.rawValue { Image(systemName: "checkmark") }
                            }
                        }
                    }
                } label: { toolbarLabel(mainText("language"), systemImage: "globe") }.menuStyle(.borderlessButton).frame(height: 28).buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6)).help(mainText("language"))
            }.compactMainToolbarItem().defaultCustomization(.hidden)

            }
    }
    private func refinementText(_ key: String) -> String { L10n.text(key, table: "MainRefinement") }
    private var shellCommands: [ShellToolbarCommand] {
        let values: [(String, String, String, Bool)] = [
            ("pull", mainText("pull"), "arrow.down.to.line", toolbarReady),
            ("push", mainText("push"), "arrow.up.to.line", toolbarReady),
            ("stage", mainText(toolbarSelection.isEmpty ? "stageAll" : "stage"), "plus.circle", toolbarCanStage),
            ("unstage", mainText(toolbarSelection.isEmpty ? "unstageAll" : "unstage"), "minus.circle", toolbarCanUnstage),
            ("discard", refinementText(toolbarSelection.isEmpty ? "Discard All" : "Discard"), "arrow.uturn.backward", toolbarCanDiscard),
            ("stash", mainText("stash"), "archivebox", toolbarReady && !store.files.isEmpty),
            ("applyStash", refinementText("Apply"), "archivebox.fill", toolbarReady && !store.stashes.isEmpty),
            ("refresh", mainText("refresh"), "arrow.clockwise", toolbarReady),
            ("create", refinementText("Create"), "folder.badge.plus", !store.isBusy),
            ("tools", refinementText("More"), "ellipsis", !store.isBusy),
            ("open", mainText("open"), "folder.badge.plus", !store.isBusy),
            ("fetch", mainText("fetch"), "arrow.down.to.line", toolbarReady),
            ("commit", mainText("commit"), "checkmark.square", toolbarReady),
            ("newBranch", mainText("newBranch"), "arrow.triangle.branch", toolbarReady),
            ("network", workflowText("Network"), "point.3.connected.trianglepath.dotted", toolbarReady),
            ("tags", workflowText("Tag Management"), "tag", toolbarReady),
            ("search", designWorkspaceText("Search files, commits, branches…"), "magnifyingglass", store.repository != nil),
            ("language", mainText("language"), "globe", true)
        ]
        return values.map { id, title, symbol, enabled in ShellToolbarCommand(id: id, title: title, symbol: symbol, enabled: enabled, action: { performToolbarCommand(id) }) }
    }
    @ViewBuilder private func shellCommandControl(_ command: ShellToolbarCommand, showsText: Bool) -> some View {
        if command.id == "applyStash" {
            UnifiedToolbarSplitButton(title: interactionText("Apply Stash…"), action: command.action) {
                shellCommandLabel(command, showsText: showsText)
            } menu: {
                ForEach(store.stashes) { stash in Button { applyStash(stash, confirms: true) } label: { Text(stashMenuTitle(stash)).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading) } }
            }.boundedMenu(width: 230)
        } else if command.id == "tools" {
            Menu {
                Button(workflowText("Repository Tools")) { showTools = true }
                Button(workflowText("Network")) { showNetwork = true }
                Button(workflowText("Tag Management")) { showTags = true }
                Button(designWorkspaceText("Search files, commits, branches…")) { showWorkspaceSearch = true }
                Divider()
                Button(refinementText("Open in Finder")) {
                    if let repository = store.repository { NSWorkspace.shared.open(repository.url) }
                }.disabled(store.repository == nil)
                Divider()
                Button(aiCommitText("Settings")) { showAISettings = true }
            } label: { shellCommandLabel(command, showsText: showsText) }
                .menuIndicator(.hidden)
                .menuStyle(.borderlessButton).frame(height: 28)
        } else if command.id == "language" {
            Menu { ForEach(AppLanguage.allCases) { language in Button(language.nativeName) { languageCode = language.rawValue } } }
                label: { shellCommandLabel(command, showsText: showsText) }
                .menuStyle(.borderlessButton).frame(height: 28)
        } else { Button(action: command.action) { shellCommandLabel(command, showsText: showsText) }.buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).accessibilityLabel(command.title) }
    }
    private func shellCommandLabel(_ command: ShellToolbarCommand, showsText: Bool) -> some View {
        HStack(spacing: 3) {
            if command.id == "tools" {
                Image(systemName: "ellipsis").font(.system(size: 11, weight: .medium))
                    .frame(width: 20, height: 23).accessibilityHidden(true)
            } else {
                Image(nsImage: RepositoryOperationIcon.toolbarImage(symbol: command.symbol, colorScheme: toolbarColorScheme))
                    .resizable().scaledToFit().frame(width: command.id == "create" ? 20 : 24, height: command.id == "create" ? 19 : 23)
                    .accessibilityHidden(true)
            }
            if showsText { Text(command.title).font(.system(size: 11, weight: .medium)).lineLimit(1) }
        }.frame(minWidth: 32).frame(width: showsText ? nil : 32, height: 28).contentShape(Rectangle())
    }
    private func performToolbarCommand(_ id: String) {
        switch id {
        case "pull": store.checkNetworkPreflight(.pull) { hint in
            if let repository = store.repository { pullPrompt = PullOperationPrompt(repository: repository, hint: hint) }
        }
        case "push": prepareToolbarPush()
        case "stage": fileAction(.stage, toolbarSelection)
        case "unstage": fileAction(.unstage, toolbarSelection)
        case "discard": fileAction(.discard, toolbarSelection)
        case "stash": confirm(mainText("stashTitle"), mainText("stashMessage")) { store.operation("贮藏") { try await $0.stash(message: "AuvGit stash") } }
        case "applyStash": if let stash = store.stashes.first { applyStash(stash, confirms: true) }
        case "refresh": Task { await store.refresh() }
        case "create": store.creationOperation.present()
        case "open": store.chooseRepository()
        case "fetch": runToolbarNetwork(.fetch)
        case "commit": store.mode = "workspace"; commitFocused = true
        case "newBranch": askName(mainText("createBranch")) { name in store.operation("创建分支") { try await $0.createBranch(name: name) } }
        case "network": showNetwork = true
        case "tags": showTags = true
        case "search": showWorkspaceSearch = true
        default: break
        }
    }
    private func toolbarLabel(_ title: String, systemImage: String) -> some View {
        Label { Text(title) } icon: { Image(nsImage: RepositoryOperationIcon.toolbarImage(symbol: systemImage, colorScheme: toolbarColorScheme)).resizable().scaledToFit().frame(width: systemImage == "folder.badge.plus" ? 20 : 24, height: systemImage == "folder.badge.plus" ? 19 : 23) }
            .font(.system(size: 11, weight: .medium)).frame(height: 28).contentShape(Rectangle())
    }
    private func stashMenuTitle(_ stash: GitStash) -> String {
        let value = stash.datedTitle.replacingOccurrences(of: "\n", with: " ") + " · " + stash.ref
        return value.count > 65 ? String(value.prefix(64)) + "…" : value
    }
    private var toolbarSelection: Set<String> { fileFocus.hasFileFocus ? store.selectedPaths : [] }
    private func toolbarTargets(_ action: FileAction) -> Set<String> {
        WorkspaceFileActionTargets.paths(for: action, files: store.files, selection: toolbarSelection)
    }
    private var toolbarReady: Bool { store.repository != nil && store.workspaceStatusFailure == nil && !store.isBusy }
    private var toolbarCanStage: Bool { toolbarReady && WorkspaceFileActionTargets.hasEligibleTarget(for: .stage, files: store.files, selection: toolbarSelection) }
    private var toolbarCanUnstage: Bool { toolbarReady && WorkspaceFileActionTargets.hasEligibleTarget(for: .unstage, files: store.files, selection: toolbarSelection) }
    private var toolbarCanDiscard: Bool { toolbarReady && WorkspaceFileActionTargets.hasEligibleTarget(for: .discard, files: store.files, selection: toolbarSelection) }
    private var handlesStoreEvents: Bool { (usesBorderlessToolbar || !EightPointWindowShell.usesBorderlessMode) && (store.workspaceProjects == nil || store.workspaceProjects?.active === store) }
    private func resetProjectCommandScope() {
        fileFocus.setDefaultScope(isActiveProject && handlesStoreEvents)
        for scope in [historyFocus, sidebarFocus, branchesFocus, changesFocus] { scope.setDefaultScope(false) }
        if isActiveProject, handlesStoreEvents, let shortcutWindow {
            NativeFocusAppearance.forWindow(shortcutWindow).defaultFileScope = fileFocus
        }
    }
    private var handlesCreationPresentation: Bool { store.workspaceProjects == nil }

    private var observedContent: some View {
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
    private var repositoryAvailabilityContent: some View {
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
                }.labelsHidden()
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
        .auvGitSheet(isPresented: $showWorkspaceSearch) { WorkspaceSearchSheet(store: store) }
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
                }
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
    private func mainText(_ key: String, _ args: CVarArg...) -> String { L10n.text(key, table: "Main", arguments: args) }
    func confirm(_ title: String, _ message: String, action: @escaping () -> Void) {
        guard confirmation == nil, shortcutWindow?.hasActiveSheet != true else { return }
        let root = store.repositoryURL
        confirmation = PendingAction(title: title, message: message) { guard store.repositoryURL == root else { return }; action() }
    }
    private func runToolbarNetwork(_ operation: NetworkOperation, remoteName: String? = nil, credential suppliedCredential: NetworkCredential? = nil, credentialSaveTarget: RemoteAuthenticationTarget? = nil, credentialRemote: String? = nil) {
        guard let repository = store.repository, !store.isBusy else { return }
        Task { @MainActor in
            let credential = await authentication.credential(for: repository, operation: operation, remoteName: credentialRemote ?? remoteName,
                                                             preferring: suppliedCredential)
            var credentialsByRemote: [String: NetworkCredential] = [:]
            if operation == .fetch, remoteName == nil {
                for remote in store.remoteNames {
                    if remote == credentialRemote, let credential {
                        credentialsByRemote[remote] = credential
                    } else if let stored = await authentication.credential(for: repository, operation: .fetch, remoteName: remote) {
                        credentialsByRemote[remote] = stored
                    }
                }
            }
            guard store.repository === repository, !store.isBusy else { return }
            let name = operation == .pull ? "Pull" : "Fetch"
            store.operation(name, onFailure: { error in
                Task { @MainActor in
                    let failedRemote = (error as? NetworkRemoteFailure)?.remote
                    let prompted = await authentication.presentIfNeeded(error: error, repository: repository, operation: operation, remoteName: failedRemote ?? remoteName,
                        isCurrent: { store.canPresentAuthentication(for: repository) }) { retry in
                        runToolbarNetwork(operation, remoteName: remoteName, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget, credentialRemote: failedRemote)
                    }
                    if operation == .pull, !prompted, store.repository === repository {
                        confirmation = PendingAction(title: networkText("pullRecoveryTitle"), message: PullResultNotice(error: error).message, action: {}, informational: true)
                    }
                }
            }) { active in
                try await authentication.perform(with: credential) {
                    if operation == .pull {
                        let result = try await active.runNetwork(.pull, credential: credential, remoteName: remoteName, progress: { _ in })
                        if let outcome = result.pullOutcome, outcome.needsNotice, store.repository === active {
                            confirmation = PendingAction(title: networkText("pullRecoveryTitle"), message: PullResultNotice(outcome: outcome).message, action: {}, informational: true)
                        }
                    }
                    else {
                        let outcome: FetchOperationOutcome?
                        var failedRemotes: [String] = []
                        var fetchOutput = ""
                        if let remoteName { outcome = try await active.fetchAllRemoteBranches(remote: remoteName, credential: credential) }
                        else {
                            let result = try await active.runNetwork(.fetch, credential: credential,
                                                                     credentialsByRemote: credentialsByRemote,
                                                                     progress: { _ in })
                            outcome = result.fetchOutcome
                            failedRemotes = result.failedRemotes
                            fetchOutput = result.output
                        }
                        if let outcome, store.repository === active {
                            fetchResult = FetchResultPrompt(repository: active, outcome: outcome)
                        }
                        if let failedRemote = failedRemotes.first, store.repository === active {
                            // Partial success: prompt only for the failed remote.
                            _ = await authentication.presentIfNeeded(error: GitError(fetchOutput), repository: active, operation: .fetch, remoteName: failedRemote,
                                isCurrent: { store.canPresentAuthentication(for: active) }) { retry in
                                Task { @MainActor in
                                    for _ in 0..<300 where store.isBusy {
                                        try? await Task.sleep(for: .milliseconds(100))
                                    }
                                    runToolbarNetwork(.fetch, credential: retry.credential,
                                                      credentialSaveTarget: retry.credentialSaveTarget,
                                                      credentialRemote: failedRemote)
                                }
                            }
                        }
                    }
                }
                await saveToolbarCredentialAfterSuccess(credential, target: credentialSaveTarget, repository: active, operation: operation, remoteName: remoteName)
            }
        }
    }
    private func prepareToolbarPush() {
        guard let repository = store.repository, !store.isBusy else { return }
        Task { @MainActor in
            do {
                let request = try await repository.firstPushRequest()
                guard store.repository === repository, !store.isBusy else { return }
                if let request { firstPushPrompt = FirstBranchPushPrompt(repository: repository, request: request); return }
                store.checkNetworkPreflight(.push) { hint in
                    let execute = { executeToolbarPush(repository) }
                    if case let .pushBehind(preview) = hint { forcePushPrompt = ForcePushPrompt(repository: repository, preview: preview) }
                    else if let hint { confirm(mainText("pushTitle"), networkPreflightMessage(hint), action: execute) }
                    else { execute() }
                }
            } catch { if store.repository === repository { store.report(error) } }
        }
    }
    private func executeToolbarPush(_ repository: GitRepository, credential suppliedCredential: NetworkCredential? = nil, credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard store.repository === repository, !store.isBusy else { return }
        Task { @MainActor in
            let credential = await authentication.credential(for: repository, operation: .push,
                                                             preferring: suppliedCredential)
            guard store.repository === repository, !store.isBusy else { return }
            store.operation("Push", onFailure: { error in
                if ForcePushRejection.isNonFastForward(error), store.repository === repository {
                    prepareRejectedPush(repository, credential: credential, credentialSaveTarget: credentialSaveTarget)
                } else {
                    Task { @MainActor in
                        _ = await authentication.presentIfNeeded(error: error, repository: repository, operation: .push,
                            isCurrent: { store.canPresentAuthentication(for: repository) }) { retry in
                            executeToolbarPush(repository, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget)
                        }
                    }
                }
            }) { active in
                try await authentication.perform(with: credential) {
                    if let preview = try await active.preparePush(credential: credential) {
                        await saveToolbarCredentialAfterSuccess(credential, target: credentialSaveTarget, repository: active, operation: .push)
                        await MainActor.run {
                            if store.repository === active {
                                forcePushPrompt = ForcePushPrompt(repository: active, preview: preview,
                                                                  credential: credential, credentialSaveTarget: credentialSaveTarget)
                            }
                        }
                        throw CancellationError()
                    }
                    try await active.push(credential: credential)
                }
                await saveToolbarCredentialAfterSuccess(credential, target: credentialSaveTarget, repository: active, operation: .push)
            }
        }
    }
    private func prepareRejectedPush(_ repository: GitRepository, credential suppliedCredential: NetworkCredential? = nil, credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard store.repository === repository, !store.isBusy else { return }
        Task { @MainActor in
            let credential = await authentication.credential(for: repository, operation: .push,
                                                             preferring: suppliedCredential)
            guard store.repository === repository, !store.isBusy else { return }
            store.operation("Push preview", onFailure: { error in
                Task { @MainActor in
                    _ = await authentication.presentIfNeeded(error: error, repository: repository, operation: .push,
                        isCurrent: { store.canPresentAuthentication(for: repository) }) { retry in
                        prepareRejectedPush(repository, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget)
                    }
                }
            }) { active in
                let preview = try await authentication.perform(with: credential) { try await active.prepareForcePush(credential: credential) }
                await saveToolbarCredentialAfterSuccess(credential, target: credentialSaveTarget, repository: active, operation: .push)
                await MainActor.run {
                    guard store.repository === active else { return }
                    forcePushPrompt = ForcePushPrompt(repository: active, preview: preview,
                                                      credential: credential, credentialSaveTarget: credentialSaveTarget)
                }
            }
        }
    }
    private func runToolbarForcePush(_ prompt: ForcePushPrompt, credential suppliedCredential: NetworkCredential? = nil, credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard store.repository === prompt.repository, !store.isBusy else { return }
        Task { @MainActor in
            let credential = await authentication.credential(for: prompt.repository, operation: .push,
                                                             preferring: suppliedCredential ?? prompt.credential)
            let saveTarget = suppliedCredential == nil ? prompt.credentialSaveTarget : credentialSaveTarget
            guard store.repository === prompt.repository, !store.isBusy else { return }
            store.operation(forcePushText("action"), onFailure: { error in
                Task { @MainActor in
                    _ = await authentication.presentIfNeeded(error: error, repository: prompt.repository, operation: .push,
                        isCurrent: { store.canPresentAuthentication(for: prompt.repository) }) { retry in
                        if retry.requiresFreshForcePushPreparation {
                            executeToolbarPush(prompt.repository, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget)
                        } else {
                            runToolbarForcePush(prompt, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget)
                        }
                    }
                }
            }) { active in
                _ = try await authentication.perform(with: credential) {
                    try await active.forcePush(prompt.preview, credential: credential) { _ in }
                }
                await saveToolbarCredentialAfterSuccess(credential, target: saveTarget, repository: active, operation: .push)
            }
        }
    }
    private func saveToolbarCredentialAfterSuccess(_ credential: NetworkCredential?, target: RemoteAuthenticationTarget?, repository: GitRepository, operation: NetworkOperation, remoteName: String? = nil) async {
        guard let target, let credential else { return }
        do { try await authentication.save(credential, for: repository, operation: operation, remoteName: remoteName, expected: target) }
        catch {
            guard store.repository === repository else { return }
            store.error = OperationFailure.message(error, repository: repository.url)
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
                }.font(.system(size: 12)).padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Color.orange.opacity(0.12))
                Divider()
            }
            WorkspaceFilesPane(files: store.files, recreatableConflicts: store.recreatableConflicts, statusFailure: store.workspaceStatusFailure == nil ? nil : store.error, automaticallySelectedPath: store.automaticallySelectedPath, initialSelectionReady: store.initialWorkspaceSelectionReady, selection: $store.selectedPaths, filter: $store.fileFilter, treeMode: $fileTree, isBusy: store.isBusy || store.workspaceStatusFailure != nil, onAction: fileAction, treeContent: { paths in workspaceTreeContent(paths) }, repository: store.repository, fileFocus: fileFocus, shortcutRequest: fileShortcutRequest)
            .onChange(of: fileTree) { _, visible in if handlesStoreEvents { store.showsWorkspaceTree = visible } }
        }
    }
    private func workspaceTreeContent(_ paths: Set<String>?) -> some View {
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
                    onOpenEditableComparison: editableDiffSearch, isActive: isActiveProject && handlesStoreEvents)
            }
        }.background(WorkspaceFileFocusRegion(focus: changesFocus).allowsHitTesting(false).accessibilityHidden(true))
    }
    private var editableDiffSearch: ((ComparisonSearchOptions, String) -> Void)? {
        guard store.mode == "workspace", let repository = store.repository, let file = store.selectedFile,
              file.worktreeStatus != "D", !store.isBusy, store.canMutateDisplayedDiff else { return nil }
        return { options, replacement in
            guard !store.isBusy, store.canMutateDisplayedDiff, store.repository === repository, store.selectedFile?.path == file.path else { return }
            ComparePresenter.show(title: (file.path as NSString).lastPathComponent, repository: repository,
                target: store.usesStagedDiff(for: file) ? .staged(path: file.path) : .worktree(path: file.path, untracked: file.isUntracked), searchOptions: options, replacement: replacement)
        }
    }
    @ViewBuilder private var workspaceDiffMenuItems: some View {
        Picker(mainText("diffScope"), selection: Binding(get: { store.effectiveStagedDiff }, set: { store.stagedDiff = $0 })) {
            Text(mainText("workspace")).tag(false)
            Text(mainText("staged")).tag(true)
        }.disabled(store.displaysHistorySelection)
        if store.selectedPaths.count == 1 {
            Button(compareText("Edit / Three-way Compare")) {
                guard !store.isBusy, store.canMutateDisplayedDiff else { return }
                fileAction(.compare, store.selectedPaths)
            }.disabled(store.isBusy || !store.canMutateDisplayedDiff)
        }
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
        }.controlSize(.small).padding(.horizontal, 12).padding(.bottom, 10).padding(.top, 4).background(AuvGitStyle.chrome)
    }
    private func requestAICommit() {
        guard AICommitConfiguration.isConfigured else { showAISettings = true; return }
        if let scope = AICommitScopeChoice.remembered() { aiCommit.generate(store: store, scope: scope) }
        else { aiScopeRepository = store.repository }
    }
    private var commitForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                AuvGitSectionLabel(title: mainText("commit"), systemImage: "checkmark.circle")
                Spacer(minLength: 0)
                if let notice = aiCommit.scopeNotice, aiCommit.isLoading {
                    FloatingNotice(message: notice, guidance: "")
                }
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
                    Button { requestAICommit() } label: { Image(systemName: "sparkles").foregroundStyle(AuvGitStyle.blue).frame(width: 24, height: 24).contentShape(Rectangle()) }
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
            }.frame(height: 28)
            CommitMessageEditor(text: $store.commitMessage, focused: Binding(get: { commitFocused }, set: { commitFocused = $0 }), placeholder: mainText("commitPlaceholder"))
                .auvGitInputSurface().frame(minHeight: 64, maxHeight: .infinity).disabled(store.pendingRepositoryPath != nil)

        }
    }
    private func jumpToCommit(_ value: String) {
        guard let repo = store.repository, !value.isEmpty else { return }
        Task { do { let hash = try await repo.workflowRevision(value); if let commit = try await repo.log(limit: 1, ref: hash).first, store.repositoryURL == repo.url { CommitDetailPresenter.show(commit: commit, repository: repo) } } catch { store.report(error) } }
    }
    private func fillAmendMessage(_ value: Bool) {
        guard value, !store.isRestoringViewState, store.commitMessage.isEmpty, let repo = store.repository else { return }
        Task { do {
            let message = try await repo.workflowRead(["log", "-1", "--format=%B"])
            // Re-check emptiness on return: text typed while the lookup was
            // in flight must not be overwritten.
            if CommitMessageEditing.shouldFillAmendMessage(currentMessage: store.commitMessage,
                                                            repositoryMatches: store.repositoryURL == repo.url,
                                                            amend: store.amend) {
                store.commitMessage = message
            }
        } catch { store.report(error) } }
    }
    private func addSignoff() {
        guard let repo = store.repository else { return }
        Task { do {
            let name = try await repo.workflowRead(["config", "user.name"]).trimmingCharacters(in: .newlines)
            let email = try await repo.workflowRead(["config", "user.email"]).trimmingCharacters(in: .newlines)
            if store.repositoryURL == repo.url {
                store.commitMessage = CommitMessageEditing.appendingSignoff(to: store.commitMessage, name: name, email: email)
            }
        } catch { store.report(error) } }
    }
    func statusName(_ status: String) -> String { [" ": "—", "?": mainText("untracked"), "M": mainText("modified"), "A": mainText("added"), "D": mainText("deleted"), "R": mainText("renamed"), "C": mainText("copied"), "U": mainText("conflict"), "T": mainText("type") ][status] ?? status }
    func statusColor(_ status: String) -> Color { switch status { case "?": return .blue; case "A": return .green; case "D": return .red; case "M", "R", "U": return .orange; default: return .secondary } }
}

extension MainWindow {
    private func historyPane(compact: Bool) -> some View {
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
                }.padding(.horizontal, 12).frame(height: AuvGitStyle.sectionHeight).auvGitSectionChrome()
            }
            HistoryPane(commits: store.commits, selection: $store.selectedCommit, search: $store.historySearch, isLoading: store.loadingHistory, hasMore: store.hasMore, onLoadMore: { Task { await store.loadHistory(reset: false) } }, isBusy: store.isBusy, onAction: historyAction, onShowChanges: showSelectedJournalLog, compact: compact, showsSearch: !compact, remoteBranchNames: Set(store.branches.filter(\.isRemote).map(\.name)), visibleRemoteBranchNames: store.visibleHistoryRemoteBranchNames, currentBranch: store.branches.first { $0.isCurrent && !$0.isRemote }, localUnpushedCommitHashes: store.localUnpushedCommitHashes, navigationGeneration: store.historyNavigationGeneration, onJump: jumpToCommit, firstParentGraph: store.followsCurrentBranch && !store.showMergedCommits, onFind: { historySearchFocusRequest = UUID() }, authorFilter: $store.historyAuthor, selectedCommitIDs: store.selectedHistoryIDs, onSelectCommits: store.selectJournalRows, virtualRows: [], onGraphDrop: store.performHistoryGraphDrop, overlapLoader: store.loadHistoryOverlap, graphRepositoryIdentity: store.graphRepositoryIdentity, branches: store.branches, graphHeadCommitID: store.graphHeadCommitID, terminalVisible: terminals.visible, toolTipsEnabled: isActiveProject, isActive: isActiveProject && handlesStoreEvents)
                .background(WorkspaceFileFocusRegion(focus: historyFocus).allowsHitTesting(false).accessibilityHidden(true))
        }
    }
    private func copyText(_ text: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
    @discardableResult private func workspaceShortcut(_ command: ShortcutCommand, fromMenu: Bool = false) -> Bool {
        guard store.workspaceProjects == nil || store.workspaceProjects?.active === store else { return false }
        guard handlesStoreEvents else { return false }
        if fromMenu, command == .stage || command == .unstage {
            performToolbarCommand(command.rawValue); return true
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
    private func askName(_ title: String, initial: String = "", action: @escaping (String) -> Void) {
        guard namePrompt == nil, shortcutWindow?.hasActiveSheet != true else { return }
        let root = store.repositoryURL
        namePrompt = NamePrompt(title: title, initial: initial) { value in guard store.repositoryURL == root, !store.isBusy else { return }; action(value) }
    }
    private func showSelectedJournalLog() {
        guard let repository = store.repository, let hash = store.selectedCommit,
              store.commits.contains(where: { $0.hash == hash }) else { return }
        LogPresenter.show(repository: repository, selectedCommit: hash, applyFilter: true)
    }
    /// Error summarizing a partially completed batch instead of reporting
    /// only the last failure.
    private func batchSummaryError(_ label: String, completed: [String], failures: [(String, Error)]) -> GitError {
        let failed = failures.map { "\($0.0) (\($0.1.localizedDescription))" }.joined(separator: ", ")
        return GitError("\(label) partially completed. Completed \(completed.count): \(completed.joined(separator: ", ")). Failed \(failures.count): \(failed)")
    }
    private func fileAction(_ action: FileAction, _ paths: Set<String>) {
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
                store.operation(interactionText("Discard…"), refreshFilesOnly: true) {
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
                    let key = "AuvGit.TrashRecords." + root.standardizedFileURL.path
                    var records = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([TrashedRepositoryFile].self, from: $0) } ?? []
                    var completed: [String] = [], failures: [(String, Error)] = []
                    for path in ordered {
                        do {
                            records.append(try repo.trashWorkspaceFile(path: path))
                            UserDefaults.standard.set(try JSONEncoder().encode(records), forKey: key)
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
    private func historyAction(_ action: HistoryAction, _ commit: GitCommit) {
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
    private func applyStash(_ stash: GitStash, confirms: Bool) {
        guard let repository = store.repository, !store.isBusy else { return }
        let apply = {
            guard store.repository === repository else { return }
            store.operation("应用贮藏") { try await $0.applyStash(stash) }
        }
        if confirms { confirm(mainText("applyTitle", stash.ref), mainText("applyMessage"), action: apply) }
        else { apply() }
    }

    private func dropStashes(_ stashes: [GitStash]) {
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
    private func sidebarAction(_ action: SidebarAction, _ value: String) {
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
    private func deleteLocalBranch(_ name: String, repository: GitRepository, force: Bool = false, expectedHash: String? = nil, releasingWorktree: String? = nil) {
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
    private func executeRemoteBranchDeletion(_ repository: GitRepository, reference: String, credential supplied: NetworkCredential? = nil, credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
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

private struct NamePromptSheet: View {
    let prompt: MainWindow.NamePrompt
    let onCancel: () -> Void
    let onSubmit: (String) -> Void
    @State private var value: String
    init(prompt: MainWindow.NamePrompt, onCancel: @escaping () -> Void, onSubmit: @escaping (String) -> Void) {
        self.prompt = prompt; self.onCancel = onCancel; self.onSubmit = onSubmit
        _value = State(initialValue: prompt.initial)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(prompt.title).font(.headline)
            StableTextField(interactionText("Name"), text: $value, onSubmit: submit).textFieldStyle(.roundedBorder)
            HStack {
                KeyViewProxy(label: L10n.text("cancel", table: "Main"), keyEquivalent: "\u{1b}", minimumWidth: AuvGitDialogButtonStyle.minimumWidth, action: onCancel)
                KeyViewProxy(label: L10n.text("continue", table: "Main"), prominent: true, minimumWidth: AuvGitDialogButtonStyle.minimumWidth, action: submit)
                    .disabled(value.trimmingCharacters(in: .whitespaces).isEmpty)
            }.frame(maxWidth: .infinity)
        }.padding(20).frame(width: 360)
    }
    private func submit() {
        let name = value == prompt.initial ? value : value.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        onSubmit(name)
    }
}

/// Own this split directly so SwiftUI's equal distribution cannot overwrite its dividers.
private struct WorkspacePaneSplit<Files: View, Diff: View, History: View, Commit: View>: NSViewRepresentable {
    let holdsPreviousPresentation: Bool
    let compact: Bool
    let files: Files
    let diff: Diff
    let history: History
    let commit: Commit

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> WorkspaceSplitView {
        let split = WorkspaceSplitView(compact: compact)
        context.coordinator.hosts.forEach { split.addArrangedSubview($0) }
        return split
    }
    func updateNSView(_ split: WorkspaceSplitView, context: Context) {
        split.holdsPreviousPresentation = holdsPreviousPresentation
        // Do not lay out the old project again while the target snapshot is being read.
        if !holdsPreviousPresentation { context.coordinator.update(self) }
        split.compact = compact
    }
    @MainActor final class Coordinator {
        let files: NSHostingView<AnyView>
        let diff: NSHostingView<AnyView>
        let footer: HistoryCommitSplitView
        let history: NSHostingView<AnyView>
        let commit: NSHostingView<AnyView>
        var hosts: [NSView] { [files, diff, footer] }
        init(_ model: WorkspacePaneSplit) {
            files = NSHostingView(rootView: Self.focusRoot(model.files))
            diff = NSHostingView(rootView: Self.focusRoot(model.diff))
            history = NSHostingView(rootView: Self.focusRoot(model.history))
            commit = NSHostingView(rootView: Self.focusRoot(model.commit))
            footer = HistoryCommitSplitView()
            footer.addArrangedSubview(history)
            footer.addArrangedSubview(commit)
            files.sizingOptions = []; diff.sizingOptions = []; history.sizingOptions = []; commit.sizingOptions = []
        }
        func update(_ model: WorkspacePaneSplit) {
            files.rootView = Self.focusRoot(model.files)
            diff.rootView = Self.focusRoot(model.diff)
            history.rootView = Self.focusRoot(model.history)
            commit.rootView = Self.focusRoot(model.commit)
        }
        private static func focusRoot<V: View>(_ view: V) -> AnyView {
            AnyView(view.controlSize(.small).nativeFocusRoot()
                .background(AuvGitStyle.canvas, in: RoundedRectangle(cornerRadius: AuvGitStyle.panelCornerRadius))
                .clipShape(RoundedRectangle(cornerRadius: AuvGitStyle.panelCornerRadius))
                .padding(AuvGitStyle.panelSpacing).background(AuvGitStyle.gutter)
                .transaction { $0.animation = nil; $0.disablesAnimations = true })
        }
    }
}

final class WorkspaceSplitView: NSSplitView, NSSplitViewDelegate {
    private lazy var layoutDelegate = SplitViewLayoutDelegate(owner: self)
    var holdsPreviousPresentation = false {
        didSet {
            if holdsPreviousPresentation && !oldValue { window?.makeFirstResponder(self) }
            setAccessibilityEnabled(!holdsPreviousPresentation)
        }
    }
    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        holdsPreviousPresentation && bounds.contains(convert(point, from: superview)) ? self : super.hitTest(point)
    }
    override func keyDown(with event: NSEvent) {
        if !holdsPreviousPresentation { super.keyDown(with: event) }
    }
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        rememberExpandedHeights()
    }
    override func setPosition(_ position: CGFloat, ofDividerAt dividerIndex: Int) {
        super.setPosition(position, ofDividerAt: dividerIndex)
        rememberExpandedHeights()
    }
    var compact: Bool {
        didSet {
            guard compact != oldValue, initialized else { return }
            let preferred = expandedHeights ?? (subviews[0].frame.height, subviews[2].frame.height)
            distribute(fileHeight: preferred.0, footerHeight: compact ? footerMinimum : preferred.1)
        }
    }
    private var initialized = false
    private var expandedHeights: (CGFloat, CGFloat)?
    private var distributing = false
    private var fileMinimum: CGFloat { compact ? 100 : 120 }
    private var diffMinimum: CGFloat { compact ? 160 : 150 }
    private let footerMinimum: CGFloat = 160
    override var isFlipped: Bool { true }
    override var dividerThickness: CGFloat { AuvGitStyle.panelSpacing }

    init(compact: Bool) {
        self.compact = compact
        super.init(frame: .zero)
        isVertical = false
        dividerStyle = .thin
        delegate = layoutDelegate
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() {
        super.layout()
        if !initialized { initializeDistribution() }
    }
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        guard subviews.count == 3 else { return }
        if !initialized { initializeDistribution() }
        else {
            let preferred = expandedHeights ?? (subviews[0].frame.height, subviews[2].frame.height)
            distribute(fileHeight: compact ? subviews[0].frame.height : preferred.0,
                       footerHeight: compact ? subviews[2].frame.height : preferred.1)
        }
    }
    private func initializeDistribution() {
        guard subviews.count == 3, bounds.height >= fileMinimum + diffMinimum + footerMinimum + 2 * dividerThickness else { return }
        distribute(fileHeight: 340, footerHeight: compact ? 160 : 180)
        // Startup can pass through a smaller frame before the window reaches its final size.
        initialized = subviews[0].frame.height >= 340
        if initialized, !compact { expandedHeights = (subviews[0].frame.height, subviews[2].frame.height) }
    }
    private func distribute(fileHeight: CGFloat, footerHeight: CGFloat) {
        guard subviews.count == 3 else { return }
        distributing = true
        defer { distributing = false }
        let available = max(0, bounds.height - 2 * dividerThickness)
        var file = max(fileMinimum, fileHeight)
        var footer = max(footerMinimum, footerHeight)
        var overflow = max(0, file + footer + diffMinimum - available)
        let fileReduction = min(overflow, file - fileMinimum)
        file -= fileReduction; overflow -= fileReduction
        footer -= min(overflow, footer - footerMinimum)
        let diff = max(0, available - file - footer)
        let heights = [file, diff, footer]
        var y: CGFloat = 0
        for (view, height) in zip(subviews, heights) {
            let frame = NSRect(x: 0, y: y, width: bounds.width, height: height)
            if view.frame != frame { view.frame = frame; view.needsLayout = true }
            y += height + dividerThickness
        }
    }
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        dividerIndex == 0 ? fileMinimum : subviews[0].frame.maxY + dividerThickness + diffMinimum
    }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        dividerIndex == 0 ? subviews[2].frame.minY - dividerThickness - diffMinimum : bounds.height - dividerThickness - footerMinimum
    }
    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { false }
    private func rememberExpandedHeights() {
        guard initialized, !compact, !distributing, subviews.count == 3 else { return }
        expandedHeights = (subviews[0].frame.height, subviews[2].frame.height)
    }
}

/// Remove SwiftUI's expanding default title so the toolbar controls its own spaces.
private struct ToolbarWindowTitleRemoval: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbar(removing: .title)
        } else {
            content
        }
    }
}

private extension CustomizableToolbarContent {
    @ToolbarContentBuilder
    func compactMainToolbarItem() -> some CustomizableToolbarContent {
        if #available(macOS 26.0, *) { self.sharedBackgroundVisibility(.hidden) }
        else { self }
    }
}
