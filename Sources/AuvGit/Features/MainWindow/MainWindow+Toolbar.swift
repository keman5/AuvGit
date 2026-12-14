import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension MainWindow {
    /// Bottom status-bar text: while AI generation runs in workspace
    /// scope, the untracked-contents privacy notice replaces the regular
    /// footer status here instead of floating over the commit pane.
    var footerStatusText: String { aiCommit.footerStatus(fallback: store.footerStatus) }
    var windowContent: some View {
        VStack(spacing: 0) {
            if usesBorderlessToolbar, let model = shellToolbarModel {
                BorderlessToolbarView(model: model, commands: shellCommands) { command, text in
                    shellCommandControl(command, showsText: text)
                }
                .background(WorkspaceFileFocusRegion(focus: fileFocus, toolbar: true).allowsHitTesting(false).accessibilityHidden(true))
                .padding(.leading, AuvGitStyle.windowButtonsWidth + 6)
                .padding(.trailing, 8)
                .padding(.vertical, 3)
            }

            AuvGitSplit {
                if retainsPanels {
                    sidebar
                        .background(AuvGitNavigationSurface(sidebar: true))
                        .frame(minWidth: 155, idealWidth: 185, maxWidth: 225)
                }
            } second: {
                Group {
                    if retainsPanels { workspaceContent } else { Color.clear }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
                .frame(minWidth: 640)
            }
            .frame(maxHeight: .infinity)

            workspaceStatusBar
                .padding(.horizontal, AuvGitStyle.horizontalInset)
                .frame(height: 30)
                .background(AuvGitStyle.chrome)
                .overlay(alignment: .top) {
                    Rectangle().fill(AuvGitStyle.border).frame(height: 0.5).allowsHitTesting(false)
                }
        }
        .background(AuvGitStyle.window)
        .controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6))
        .frame(minHeight: terminals.visible ? 750 : 680)
        .navigationTitle(workspaceTitle)
        .background(TerminalShortcutMonitor(isActive: store.workspaceProjects == nil || store.workspaceProjects?.active === store) {
            terminals.toggle(for: store.repositoryURL, store: store)
        }.frame(width: 0, height: 0))
        .background(WorkspaceKeyboardRegion(action: { workspaceShortcut($0) }, onWindow: { window in
            shortcutWindow = window
            if handlesStoreEvents, let window { NativeFocusAppearance.forWindow(window).defaultFileScope = fileFocus }
        }, menuAction: { workspaceShortcut($0, fromMenu: true) }).allowsHitTesting(false).accessibilityHidden(true))
    }
    private var workspaceTitle: String {
        store.highlightedRepositoryPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "AuvGit"
    }
    private var workspaceContent: some View {
        AuvGitSplit(axis: .vertical) {
            Group {
                if store.repository != nil || store.pendingRepositoryPath != nil { workspace }
                else { welcome.auvGitPanel() }
            }.frame(minHeight: terminals.visible ? 464 : 450)
        } second: {
            if terminals.visible, let directory = store.repositoryURL {
                TerminalPane(terminals: terminals, store: store, directory: directory)
                    .auvGitPanel()
                    .frame(minHeight: 160, idealHeight: 240)
                    .id(TerminalConfiguration.identity(for: directory))
            }
        }
    }
    private var workspaceStatusBar: some View {
            HStack(spacing: 8) {
                if store.isBusy || store.creationOperation.busy { ProgressView().controlSize(.mini) }
                else { Circle().fill(store.error == nil ? Color.green : .orange).frame(width: 6, height: 6) }
                Text(L10n.text("stagedRatio", table: "Main", arguments: [store.stagedCount, store.files.count]))
                    .monospacedDigit().fixedSize(horizontal: true, vertical: false).layoutPriority(1)
                Text("·").accessibilityHidden(true)
                Button { showActivity = true } label: {
                    Text(footerStatusText).lineLimit(1).truncationMode(.tail)
                        .frame(minHeight: 24, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).help(footerStatusText).accessibilityLabel(refinementText("Open operation log") + ": " + footerStatusText)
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
                        .font(AuvGitStyle.captionMediumFont).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 180, alignment: .trailing)
                }
                Button { terminals.toggle(for: store.repositoryURL, store: store) } label: { Image(systemName: "terminal").frame(width: 24, height: 24).contentShape(Rectangle()) }.buttonStyle(ToolbarRowButtonStyle()).help(terminalText("toggle")).accessibilityLabel(terminalText("toggle")).disabled(store.repository == nil)
                Button { showActivity = true } label: { Image(systemName: "list.bullet.rectangle").frame(width: 24, height: 24).contentShape(Rectangle()) }.buttonStyle(ToolbarRowButtonStyle()).help(mainText("activity")).accessibilityLabel(mainText("activity"))
            }.font(.system(size: 11)).foregroundStyle(.secondary)
    }
    @ViewBuilder var toolbarContent: some View {
        if usesBorderlessToolbar { installedContent }
        else if EightPointWindowShell.usesBorderlessMode {
            // The bootstrap window owns the scene, but only the visible shell renders workspace panels.
            Color.clear.frame(minWidth: 1000, minHeight: 680)
                .background(TitlebarToolbarSupport(shellContent: makeShellContent).frame(width: 0, height: 0))
        }
        else { nativeToolbarContent }
    }
    func makeShellContent(_ model: BorderlessToolbarModel) -> NSView {
        if let projects = store.workspaceProjects {
            return NSHostingView(rootView: WorkspaceProjectsView(projects: projects, usesBorderlessToolbar: true, shellToolbarModel: model).nativeFocusRoot())
        }
        return NSHostingView(rootView: MainWindow(store: store, usesBorderlessToolbar: true, shellToolbarModel: model).nativeFocusRoot())
    }
    var installedContent: some View {
        // Recreate localized descendants without recreating MainWindow's session owner.
        windowContent.id(languageCode)
            .background {
                if store.workspaceProjects == nil || store.workspaceProjects?.active === store {
                    TitlebarToolbarSupport(shellContent: makeShellContent, hidesNativeToolbar: usesBorderlessToolbar, shellWindowTitle: usesBorderlessToolbar ? (store.highlightedRepositoryPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "AuvGit") : nil).frame(width: 0, height: 0)
                }
            }
            .modifier(ToolbarWindowTitleRemoval())
    }
    var nativeToolbarContent: some View {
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
                    Button { showWorkspaceSearch = true } label: { toolbarLabel(designWorkspaceText("Search"), systemImage: "magnifyingglass") }
                        .buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32))
                        .disabled(store.repository == nil)
                }.compactMainToolbarItem().defaultCustomization(.hidden)
                ToolbarItem(id: "tools") {
                    Menu {
                        Button(workflowText("Repository Tools")) { showTools = true }
                        Button(workflowText("Network")) { showNetwork = true }
                        Button(workflowText("Tag Management")) { showTags = true }
                        Button(designWorkspaceText("Search")) { showWorkspaceSearch = true }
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
    func refinementText(_ key: String) -> String { L10n.text(key, table: "MainRefinement") }
    var shellCommands: [ShellToolbarCommand] {
        let values: [(String, String, String, Bool)] = [
            ("pull", mainText("pull"), "arrow.down.to.line", toolbarReady),
            ("push", mainText("push"), "arrow.up.to.line", toolbarReady),
            ("stage", mainText("stage"), "plus.circle", toolbarCanStage),
            ("unstage", mainText("unstage"), "minus.circle", toolbarCanUnstage),
            ("discard", refinementText("Discard"), "arrow.uturn.backward", toolbarCanDiscard),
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
            ("tags", logText("Tags"), "tag", toolbarReady),
            ("search", designWorkspaceText("Search"), "magnifyingglass", store.repository != nil),
            ("language", mainText("language"), "globe", true)
        ]
        let scopeHelp: [String: String] = toolbarSelection.isEmpty ? [
            "stage": mainText("stageAll"), "unstage": mainText("unstageAll"),
            "discard": refinementText("Discard All")
        ] : [:]
        return values.map { id, title, symbol, enabled in
            ShellToolbarCommand(id: id, title: title, symbol: symbol, enabled: enabled,
                                action: { performToolbarCommand(id) }, help: scopeHelp[id])
        }
    }
    @ViewBuilder func shellCommandControl(_ command: ShellToolbarCommand, showsText: Bool) -> some View {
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
                Button(designWorkspaceText("Search")) { showWorkspaceSearch = true }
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
        } else if command.id == "search" {
            Button(action: command.action) {
                HStack(spacing: 6) {
                    Image(systemName: command.symbol)
                    if showsText {
                        Text(command.title).lineLimit(1)
                        Text(shortcuts.binding(.findObject).displayString)
                            .font(.system(size: 10, design: .monospaced))
                            .padding(.horizontal, 4).padding(.vertical, 2)
                            .background(AuvGitStyle.controlFill, in: RoundedRectangle(cornerRadius: 4))
                    }
                }.font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(.horizontal, showsText ? 8 : 2).frame(height: 28)
                    .contentShape(Rectangle())
            }.buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32))
                .accessibilityLabel(command.title)
        } else { Button(action: command.action) { shellCommandLabel(command, showsText: showsText) }.buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: 32)).accessibilityLabel(command.title) }
    }
    func shellCommandLabel(_ command: ShellToolbarCommand, showsText: Bool) -> some View {
        HStack(spacing: 3) {
            if command.id == "tools" {
                Image(systemName: "ellipsis").font(AuvGitStyle.captionMediumFont)
                    .frame(width: 20, height: 23).accessibilityHidden(true)
            } else {
                Image(nsImage: RepositoryOperationIcon.toolbarImage(symbol: command.symbol, colorScheme: toolbarColorScheme))
                    .resizable().scaledToFit().frame(width: 19, height: 19)
                    .accessibilityHidden(true)
            }
            if showsText { Text(command.title).font(AuvGitStyle.captionMediumFont).lineLimit(1) }
            if showsText, let count = toolbarSyncCount(command.id), count > 0 {
                AuvGitBadge(String(count), tint: AuvGitStyle.selectionInk)
            }
        }.padding(.horizontal, showsText ? 5 : 0)
            .frame(minWidth: 32).frame(width: showsText ? nil : 32, height: 28).contentShape(Rectangle())
    }
    private func toolbarSyncCount(_ id: String) -> Int? {
        guard id == "pull" || id == "push",
              let current = store.branches.first(where: { $0.isCurrent && !$0.isRemote }) else { return nil }
        return id == "pull" ? current.behind : current.ahead
    }
    func performToolbarCommand(_ id: String) {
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
    func toolbarLabel(_ title: String, systemImage: String) -> some View {
        Label { Text(title) } icon: { Image(nsImage: RepositoryOperationIcon.toolbarImage(symbol: systemImage, colorScheme: toolbarColorScheme)).resizable().scaledToFit().frame(width: systemImage == "folder.badge.plus" ? 20 : 24, height: systemImage == "folder.badge.plus" ? 19 : 23) }
            .font(AuvGitStyle.captionMediumFont).frame(height: 28).contentShape(Rectangle())
    }
    func stashMenuTitle(_ stash: GitStash) -> String {
        let value = stash.datedTitle.replacingOccurrences(of: "\n", with: " ") + " · " + stash.ref
        return value.count > 65 ? String(value.prefix(64)) + "…" : value
    }
    var toolbarSelection: Set<String> { fileFocus.hasFileFocus ? store.selectedPaths : [] }
    func toolbarTargets(_ action: FileAction) -> Set<String> {
        WorkspaceFileActionTargets.paths(for: action, files: store.files, selection: toolbarSelection)
    }
    var toolbarReady: Bool { store.repository != nil && store.workspaceStatusFailure == nil && !store.isBusy }
    var toolbarCanStage: Bool { toolbarReady && WorkspaceFileActionTargets.hasEligibleTarget(for: .stage, files: store.files, selection: toolbarSelection) }
    var toolbarCanUnstage: Bool { toolbarReady && WorkspaceFileActionTargets.hasEligibleTarget(for: .unstage, files: store.files, selection: toolbarSelection) }
    var toolbarCanDiscard: Bool { toolbarReady && WorkspaceFileActionTargets.hasEligibleTarget(for: .discard, files: store.files, selection: toolbarSelection) }
    var handlesStoreEvents: Bool { (usesBorderlessToolbar || !EightPointWindowShell.usesBorderlessMode) && (store.workspaceProjects == nil || store.workspaceProjects?.active === store) }
    func resetProjectCommandScope() {
        fileFocus.setDefaultScope(isActiveProject && handlesStoreEvents)
        for scope in [historyFocus, sidebarFocus, branchesFocus, changesFocus] { scope.setDefaultScope(false) }
        if isActiveProject, handlesStoreEvents, let shortcutWindow {
            NativeFocusAppearance.forWindow(shortcutWindow).defaultFileScope = fileFocus
        }
    }
    var handlesCreationPresentation: Bool { store.workspaceProjects == nil }

}
