import AppKit
import SwiftUI
import Combine
import GitCore
import AuvGitLocalization

func logText(_ key: String) -> String { L10n.text(key, table: "LogWindow") }
enum LogCommitMessage {
    static func body(_ commit: GitCommit) -> String {
        let message = commit.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if message == commit.subject { return "" }
        if message.hasPrefix(commit.subject + "\n") {
            return String(message.dropFirst(commit.subject.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return message
    }
}
extension Notification.Name { static let auvGitReuseCommitMessage = Notification.Name("AuvGitReuseCommitMessage") }

/// Reference search applies to every sidebar row, including HEAD, recyclable
/// commits and stashes — not only branches and tags.
enum LogReferenceFilter {
    static func matches(title: String, query: String) -> Bool {
        query.isEmpty || title.localizedCaseInsensitiveContains(query)
    }
}

/// Display name copied for a sidebar reference; internal scope tokens such as
/// `$recyclable` must never reach the pasteboard.
enum LogReferenceCopy {
    static func name(reference: String, branches: [GitBranch],
                     stashes: [GitStash], recyclableTitle: String) -> String {
        if reference == HistoryBranchScope.recyclable { return recyclableTitle }
        if let branch = branches.first(where: { HistoryBranchScope.branchRef($0) == reference }) { return branch.name }
        if reference.hasPrefix("refs/tags/") { return String(reference.dropFirst("refs/tags/".count)) }
        if let stash = stashes.first(where: { HistoryBranchScope.stashRef($0) == reference }) { return stash.subject }
        return reference
    }
}

/// Hand-off for "Use Message for Commit": the receiver marks the request
/// handled synchronously so the sender can report when no main window took it.
final class CommitMessageReuseRequest {
    var handled = false
}

enum CommitMessageReuse {
    enum Decision: Equatable { case apply, confirmOverwrite }
    static func decision(draft: String, message: String) -> Decision {
        draft.isEmpty || draft == message ? .apply : .confirmOverwrite
    }
}

extension GitCommitFile {
    var logFileName: String { (path as NSString).lastPathComponent }
    var logPathHelp: String { originalPath.map { $0 + " → " + path } ?? path }
}

enum LogFileSorting {
    static func cycle(_ proposed: [KeyPathComparator<GitCommitFile>], after previous: [KeyPathComparator<GitCommitFile>]) -> [KeyPathComparator<GitCommitFile>] {
        guard let next = proposed.first else { return [] }
        if let old = previous.first, old.keyPath == next.keyPath,
           old.order == .reverse, next.order == .forward { return [] }
        return [next]
    }
    static func sorted(_ files: [GitCommitFile], by order: [KeyPathComparator<GitCommitFile>]) -> [GitCommitFile] {
        guard !order.isEmpty else { return files }
        return files.sorted(using: order + [KeyPathComparator(\.path, comparator: .localizedStandard)])
    }
}

@MainActor
enum LogPresenter {
    private static var controllers: [String: LogWindowController] = [:]
    static var hasWindows: Bool { !controllers.isEmpty }
    static var isLogWindowActive: Bool { controllers.values.contains { $0.window === NSApp.keyWindow } }
    static func refreshCurrentWindow() -> Bool {
        guard let current = controllers.values.first(where: { $0.window === NSApp.keyWindow }) else { return false }
        Task { await current.store.refresh() }
        return true
    }
    static func showForCurrentWindow(fallback: GitRepository?) {
        if let current = controllers.values.first(where: { $0.window === NSApp.keyWindow }) {
            if let repository = current.store.repository { show(repository: repository) }
        } else if let fallback { show(repository: fallback) }
    }
    static func show(repository: GitRepository, path: String? = nil, ref: String? = nil, search: String? = nil, selectedCommit: String? = nil, stashCommit: String? = nil, stashRef: String? = nil, applyFilter: Bool = false) {
        NSApp.activate()
        let key = RepositoryLocation.key(for: repository.url)
        if let existing = controllers[key] {
            // A plain reopen only brings the window forward; it must not
            // clear the user's search, scope or selection.
            if applyFilter {
                existing.apply(path: path, ref: ref, search: search, selectedCommit: selectedCommit, stashCommit: stashCommit, stashRef: stashRef)
            }
            existing.showWindow(nil); existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = LogWindowController(repository: repository) { controllers.removeValue(forKey: key) }
        controllers[key] = controller
        controller.apply(path: path, ref: ref, search: search, selectedCommit: selectedCommit, stashCommit: stashCommit, stashRef: stashRef)
        controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private final class LogWindowController: NSWindowController, NSWindowDelegate {
    let store = RepositoryStore(persistsSession: false, usesCheckedHistoryScope: true)
    private let historyFocus = WorkspaceFileFocus()
    private let closed: () -> Void
    private var ready = false
    private var requested: (path: String?, ref: String?, search: String?, selection: String?, stashCommit: String?, stashRef: String?) = (nil, nil, nil, nil, nil, nil)
    private var requestVersion = UUID()
    private var opening: Task<Void, Never>?
    init(repository: GitRepository, closed: @escaping () -> Void) {
        self.closed = closed
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1420, height: 880), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = repository.url.lastPathComponent + " — " + logText("Log")
        window.minSize = NSSize(width: 1040, height: 640)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LogWindowContent(store: store, historyFocus: historyFocus).nativeFocusRoot().background(WindowFrameStyle()))
        WindowFrameAppearance.clip(window)
        super.init(window: window)
        window.delegate = self; window.center()
        opening = Task { [weak self] in
            guard let self else { return }
            await store.open(repository.url)
            guard !Task.isCancelled else { return }
            ready = true
            await loadRequested()
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func windowDidBecomeKey(_ notification: Notification) {
        RepositoryStore.checkRecentRepositoryRemotes()
        Task { await store.refreshIfChanged() }
    }
    func apply(path: String?, ref: String?, search: String?, selectedCommit: String?, stashCommit: String?, stashRef: String?) {
        requested = (path, ref, search, selectedCommit, stashCommit, stashRef)
        requestVersion = UUID()
        if ready { Task { await loadRequested() } }
    }
    private func loadRequested() async {
        let request = requested, version = requestVersion
        store.isRestoringViewState = true
        defer { if version == requestVersion { store.isRestoringViewState = false } }
        store.mode = "history"
        store.configureCheckedHistoryRefs()
        // A selection-only request (double-click / View Log) keeps the user's
        // search, author and path filters; explicit contexts replace them.
        let selectionOnly = request.selection != nil && request.path == nil && request.ref == nil
            && request.search == nil && request.stashCommit == nil
        var reference = HistoryReference.canonical(request.ref, branches: store.branches)
        if reference == nil, let selection = request.selection, request.stashCommit == nil,
           let repository = store.repository {
            reference = HistoryBranchScope.preferred(containing: (try? await repository.branchesContaining(commit: selection)) ?? [], branches: store.branches) ?? selection
            guard version == requestVersion else { return }
        }
        let branchRefs = Set(store.branches.map(HistoryBranchScope.branchRef))
        if let reference, branchRefs.contains(reference) {
            // Make the target visible by widening the checked scope for this
            // window only. Never replace or persist the user's own scope.
            let current = store.checkedHistoryRefs ?? HistoryBranchScope.defaultRefs(branches: store.branches, branch: store.branch)
            store.checkedHistoryRefs = HistoryBranchScope.widened(current, forBranch: reference)
        }
        if !selectionOnly {
            store.historyPath = request.path
            store.historySearch = request.search ?? ""; store.historyAuthor = ""
        }
        store.historyRef = HistoryBranchScope.presentationReference(requested: reference, previous: store.historyRef, availableBranches: branchRefs)
        store.historyPinnedCommit = request.stashCommit == nil && reference == request.selection ? request.selection : nil
        store.historyStashHash = request.stashCommit; store.historyStashRef = request.stashRef
        store.selectedCommit = request.selection
        store.clearHistoryFileSelection()
        await store.loadHistory(reset: true)
        guard version == requestVersion else { return }
        if let selection = request.selection {
            await pageToSelection(selection, version: version)
            guard version == requestVersion else { return }
            if selectionOnly, !store.commits.contains(where: { $0.hash == selection }),
               (!store.historySearch.isEmpty || !store.historyAuthor.isEmpty || store.historyPath != nil) {
                // The preserved filter hides the target; only then clear it.
                store.historySearch = ""; store.historyAuthor = ""; store.historyPath = nil
                await store.loadHistory(reset: true)
                guard version == requestVersion else { return }
                await pageToSelection(selection, version: version)
                guard version == requestVersion else { return }
            }
            if !store.commits.contains(where: { $0.hash == selection }) {
                // Never silently retarget to the first commit: the user may
                // be about to reset/check out what they asked to open.
                store.report(GitError(logText("Selected commit was not found in the loaded history.")))
            }
        } else if !store.commits.contains(where: { $0.hash == store.selectedCommit }) {
            store.selectedCommit = store.commits.first?.hash
        }
        store.historyNavigationGeneration = UUID()
        await store.loadCommitFiles()
        DispatchQueue.main.async { [weak self] in
            guard let self, version == requestVersion, let window, window.isKeyWindow,
                  (window.firstResponder as? NSTextView)?.isFieldEditor != true else { return }
            window.contentView?.layoutSubtreeIfNeeded()
            historyFocus.focus(in: window)
        }
    }
    /// Pages toward a requested selection with a bound, so opening a missing
    /// or filtered-out commit cannot load the entire history.
    private func pageToSelection(_ selection: String, version: UUID) async {
        var pages = 0
        while !store.commits.contains(where: { $0.hash == selection }), store.hasMore, pages < 10 {
            let count = store.commits.count
            await store.loadHistory(reset: false)
            guard version == requestVersion else { return }
            pages += 1
            if store.commits.count == count { break }
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { !store.isBusy }
    func windowWillClose(_ notification: Notification) { opening?.cancel(); store.closeTransientSession(); closed() }
}

private struct LogWindowContent: View {
    @ObservedObject var store: RepositoryStore
    var historyFocus: WorkspaceFileFocus? = nil
    @ObservedObject private var shortcuts = KeyboardShortcuts.shared
    @State private var resetRequest: HistoryResetRequest?
    @AppStorage(L10n.preferenceKey) private var language = "system"
    @State private var refSearch = ""
    @State private var highlightedReference: String?
    @State private var referenceRange = ListSelectionState<String>()
    @StateObject private var branchSelection = LogBranchSelection()
    @State private var fileRange = ListSelectionState<String>()
    @State private var tags: [ManagedTag] = []
    @State private var showOperationLog = false
    @State private var mutation: Mutation?
    @State private var mutationError: String?
    @State private var stashApplyRequest: GitStash?
    @State private var stashApplyError: String?
    @State private var jumpRequest = UUID()
    @State private var tagsRequest = UUID()
    @State private var tagsLoading = false
    @State private var tagsReloadPending = false
    @State private var lastTagsError: String?
    @State private var rebaseCommit: GitCommit?
    @State private var name = ""
    @State private var switchAfterBranch = true
    @State private var parent = 1
    @State private var fileSortOrder: [KeyPathComparator<GitCommitFile>] = []
    @State private var commitLineStats: GitCommitLineStats?
    private struct Mutation: Identifiable {
        let id = UUID()
        let action: HistoryAction
        let commit: GitCommit
    }
    private var commit: GitCommit? { store.commits.first { $0.hash == store.selectedCommit } }
    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                referenceSidebar.frame(minWidth: 185, idealWidth: 220, maxWidth: 300)
                LogComparisonSplit(overview:
                    HSplitView {
                        HistoryPane(commits: store.commits, selection: $store.selectedCommit, search: $store.historySearch,
                            isLoading: store.loadingHistory, hasMore: store.hasMore,
                            onLoadMore: { Task { await store.loadHistory(reset: false) } }, isBusy: store.isBusy,
                            onAction: historyAction, onShowChanges: { if let path = store.selectedCommitPath { compare(path) } }, showsDetails: false, remoteBranchNames: Set(store.branches.filter(\.isRemote).map(\.name)), visibleRemoteBranchNames: store.visibleHistoryRemoteBranchNames, currentBranch: store.branches.first { $0.isCurrent && !$0.isRemote }, localUnpushedCommitHashes: store.localUnpushedCommitHashes, navigationGeneration: store.historyNavigationGeneration, scrollGeneration: branchSelection.navigationGeneration, onJump: jump, authorFilter: $store.historyAuthor, selectedCommitIDs: store.selectedHistoryIDs, onSelectCommits: store.selectHistoryRows, virtualRows: store.historyVirtualRows, onGraphDrop: store.performHistoryGraphDrop, overlapLoader: store.loadHistoryOverlap, graphRepositoryIdentity: store.graphRepositoryIdentity, branches: store.branches, graphHeadCommitID: store.graphHeadCommitID, onResetFallback: { advanced in
                                guard let repository = store.repository, !store.isBusy else { return }
                                Task {
                                    do {
                                        if let request = try await store.historyResetRequest(advanced: advanced) {
                                            resetRequest = request
                                        }
                                    } catch { if store.repository === repository { store.report(error) } }
                                }
                            })
                            .frame(minWidth: 520, minHeight: 270, idealHeight: 470)
                            .background { if let historyFocus { WorkspaceFileFocusRegion(focus: historyFocus) } }
                        VStack(spacing: 0) {
                            commitMetadata.frame(minHeight: 110, idealHeight: 145, maxHeight: 220)
                            Rectangle().fill(AuvGitStyle.border).frame(height: 0.5)
                            changedFiles.frame(minHeight: 180)
                        }
                        .background(AuvGitStyle.canvas, in: RoundedRectangle(cornerRadius: AuvGitStyle.panelCornerRadius))
                        .clipShape(RoundedRectangle(cornerRadius: AuvGitStyle.panelCornerRadius))
                        .frame(minWidth: 270, idealWidth: 420, maxWidth: 580)
                    }
                    .padding(AuvGitStyle.panelSpacing).background(AuvGitStyle.gutter)
                    .frame(minHeight: 300, idealHeight: 500), comparison:
                    DiffPane(text: store.diffText, title: store.diffTitle, isLoading: store.loadingDiff, preview: store.staticPreview, leftRevisionTitle: store.diffLeftRevisionTitle, rightRevisionTitle: store.diffRightRevisionTitle)
                        .background(AuvGitStyle.canvas, in: RoundedRectangle(cornerRadius: AuvGitStyle.panelCornerRadius))
                        .clipShape(RoundedRectangle(cornerRadius: AuvGitStyle.panelCornerRadius))
                )
                .padding(AuvGitStyle.panelSpacing).background(AuvGitStyle.gutter)
            }
            Divider()
            HStack(spacing: 10) {
                if store.isBusy || store.loadingHistory { ProgressView().controlSize(.mini) }
                if store.error != nil {
                    Button { showOperationLog = true } label: {
                        Label(store.displayStatus, systemImage: "exclamationmark.triangle.fill")
                            .lineLimit(1).truncationMode(.tail).foregroundStyle(Color.orange).frame(height: 24)
                    }.buttonStyle(.plain).help(sidebarRefinementText("operationLog"))
                        .accessibilityLabel(sidebarRefinementText("operationLog") + ": " + store.displayStatus)
                } else {
                    Button { showOperationLog = true } label: {
                        Text(store.hasLatestOperation ? store.status : (store.repositoryURL?.path ?? "")).lineLimit(1).truncationMode(.middle)
                    }.buttonStyle(.plain).help(sidebarRefinementText("operationLog"))
                }
                Spacer()
                Text("\(store.commits.count)").monospacedDigit().fixedSize(horizontal: true, vertical: false).layoutPriority(1)
                if !store.branch.isEmpty { Label(store.branch, systemImage: "arrow.triangle.branch") }
            }.font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 12).frame(height: 28).auvGitChrome()
        }.background(AuvGitStyle.canvas).buttonBorderShape(.roundedRectangle(radius: 6)).environment(\.locale, L10n.locale)
            .onDisappear { branchSelection.cancel() }
            .onChange(of: store.checkedHistoryRefs) { _, _ in branchSelection.cancel() }
            .onChange(of: store.historyNavigationGeneration) { _, _ in branchSelection.reset() }
            .onChange(of: store.selectedCommit) { _, _ in
                // A file range belongs to one commit; never carry it to the
                // next commit just because the primary path happens to match.
                fileRange = .init()
                guard !store.isRestoringViewState else { return }; store.historyPrimarySelectionChanged()
            }
            .onChange(of: store.historyRef) { _, _ in syncHighlightedReference() }
            .onChange(of: store.historyStashRef) { _, _ in syncHighlightedReference() }
            .task(id: store.selectedCommit) { await loadCommitLineStats() }
            .onChange(of: store.selectedCommitPath) { _, _ in guard !store.isRestoringViewState else { return }; Task { await store.loadDiff() } }
            .onChange(of: store.historySearch) { _, _ in guard !store.isRestoringViewState else { return }; store.scheduleSearch() }
            .onChange(of: store.historyAuthor) { _, _ in guard !store.isRestoringViewState else { return }; store.scheduleSearch() }
            .onChange(of: store.branches) { _, _ in Task { await loadTags() } }
            .onChange(of: store.commits) { _, _ in Task { await loadTags() } }
            .onReceive(NotificationCenter.default.publisher(for: .auvGitWorktreeChanged)) { event in
                guard (event.userInfo?["sourceStore"] as? RepositoryStore) !== store,
                      let url = event.object as? URL, let root = store.repositoryURL,
                      RepositoryLocation.matches(url, root) else { return }
                Task { await store.refreshAfterRepositoryChange(at: url); await loadTags() }
            }
            .auvGitSheet(item: $resetRequest) { HistoryResetSheet(store: store, request: $0) }
        .auvGitSheet(isPresented: $showOperationLog) { OperationLogView(store: store) }
            .auvGitSheet(item: $mutation) { request in mutationSheet(request) }
            .auvGitSheet(item: $stashApplyRequest) { stash in stashApplySheet(stash) }
            .auvGitSheet(item: $rebaseCommit) { commit in
                RebaseWorkflowView(store: store, onClose: { rebaseCommit = nil }, initialBase: commit.hash)
                    .padding(20).frame(width: 1100, height: 850)
            }
    }
    private var referenceSidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Label(store.repositoryURL?.lastPathComponent ?? logText("Log"), systemImage: "folder").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer()
                Button { Task { await store.refresh(); await loadTags() } } label: { Image(systemName: "arrow.clockwise").frame(width: 24, height: 24).contentShape(Rectangle()) }.buttonStyle(.plain).disabled(store.isBusy)
            }.padding(12).auvGitChrome()
            HStack { Image(systemName: "magnifyingglass").foregroundStyle(.secondary); StableTextField(logText("Filter references"), text: $refSearch, rounded: false) }
                .font(.system(size: 12)).padding(8).auvGitInputSurface().padding(10)
            ScrollViewReader { proxy in
            List(selection: referenceListSelection) {
                if LogReferenceFilter.matches(title: "HEAD", query: refSearch) {
                    scopeRow("HEAD", title: "HEAD", symbol: "arrow.triangle.branch")
                }
                if LogReferenceFilter.matches(title: logText("Recyclable commits"), query: refSearch) {
                    scopeRow(HistoryBranchScope.recyclable, title: logText("Recyclable commits"), symbol: "arrow.uturn.backward")
                }
                Section(logText("Local branches")) { referenceRows(remote: false) }
                Section(logText("Remote branches")) { referenceRows(remote: true) }
                if !tags.isEmpty {
                    Section(logText("Tags")) {
                        ForEach(tags.filter { refSearch.isEmpty || $0.name.localizedCaseInsensitiveContains(refSearch) }) { tag in
                            Label(tag.name, systemImage: "tag").tag("refs/tags/" + tag.name).id("refs/tags/" + tag.name).lineLimit(1)
                        }
                    }
                }
                if !visibleStashes.isEmpty {
                    Section(interactionText("Stashes")) {
                        ForEach(visibleStashes) { stash in
                            // Double-click opens the stash history (never applies);
                            // applying is a context-menu action with confirmation,
                            // matching the main window.
                            scopeRow(HistoryBranchScope.stashRef(stash), title: stash.datedTitle, symbol: "archivebox",
                                     onDoubleClick: { guard !store.isBusy else { return }; store.showStashHistory(ref: stash.ref) })
                                .contextMenu {
                                    Button(interactionText("Apply Stash…")) { stashApplyError = nil; stashApplyRequest = stash }
                                        .disabled(store.isBusy)
                                }
                        }
                    }
                }
            }.listStyle(.sidebar).scrollContentBackground(.hidden).font(.system(size: 12))
                .onCopyCommand(perform: copyReference)
                .onChange(of: store.historyNavigationGeneration) { _, _ in referenceRange = .init(); fileRange = .init(); refSearch = ""; highlightedReference = referenceSelection; proxy.scrollTo(referenceSelection, anchor: .center) }
                .onChange(of: store.branches) { _, _ in proxy.scrollTo(referenceSelection, anchor: .center) }
                .onChange(of: tags.map(\.name)) { _, _ in proxy.scrollTo(referenceSelection, anchor: .center) }
                .onAppear { highlightedReference = referenceSelection; proxy.scrollTo(referenceSelection, anchor: .center) }
            }

        }.background(AuvGitStyle.sidebar)
    }
    private var referenceSelection: String { store.historyStashRef ?? HistoryReference.canonical(store.historyRef, branches: store.branches, tags: tags.map(\.name)) ?? "" }
    private var referenceListSelection: Binding<Set<String>> {
        let selection = ListSelectionState.binding($referenceRange, primary: $highlightedReference, orderedIDs: visibleReferenceIDs)
        return Binding(get: { selection.wrappedValue }, set: { references in
            selection.wrappedValue = references
            branchSelection.select(references, in: store)
        })
    }
    private var visibleStashes: [GitStash] {
        store.stashes.filter { LogReferenceFilter.matches(title: $0.datedTitle, query: refSearch) }
    }
    private var visibleReferenceIDs: [String] {
        (LogReferenceFilter.matches(title: "HEAD", query: refSearch) ? ["HEAD"] : [])
        + (LogReferenceFilter.matches(title: logText("Recyclable commits"), query: refSearch) ? [HistoryBranchScope.recyclable] : [])
        + [false, true].flatMap { remote in
            store.branches.filter { $0.isRemote == remote && LogReferenceFilter.matches(title: $0.name, query: refSearch) }.map(HistoryBranchScope.branchRef)
        }
        + tags.filter { LogReferenceFilter.matches(title: $0.name, query: refSearch) }.map { "refs/tags/" + $0.name }
        + visibleStashes.map(HistoryBranchScope.stashRef)
    }
    private func copyReference() -> [NSItemProvider] {
        let selected = referenceRange.selected(primary: highlightedReference, orderedIDs: visibleReferenceIDs)
        let names = visibleReferenceIDs.filter(selected.contains).map { reference in
            LogReferenceCopy.name(reference: reference, branches: store.branches,
                                  stashes: store.stashes, recyclableTitle: logText("Recyclable commits"))
        }
        return names.isEmpty ? [] : [NSItemProvider(object: names.joined(separator: "\n") as NSString)]
    }
    private func syncHighlightedReference() {
        // External navigation moves the highlight; an explicit multi-range
        // selection by the user is left alone.
        let selected = referenceRange.selected(primary: highlightedReference, orderedIDs: visibleReferenceIDs)
        guard selected.count <= 1 else { return }
        let target = referenceSelection
        if !target.isEmpty, highlightedReference != target { highlightedReference = target }
    }
    private func referenceRows(remote: Bool) -> some View {
        ForEach(store.branches.filter { $0.isRemote == remote && (refSearch.isEmpty || $0.name.localizedCaseInsensitiveContains(refSearch)) }) { branch in
            let ref = HistoryBranchScope.branchRef(branch)
            scopeRow(ref, title: branch.name, symbol: branch.isCurrent ? "checkmark.circle.fill" : "arrow.triangle.branch")
        }
    }
    private func scopeRow(_ ref: String, title: String, symbol: String, onDoubleClick: (() -> Void)? = nil) -> some View {
        HStack(spacing: 6) {
            LogScopeCheckbox(title: title, isOn: Binding(get: { HistoryBranchScope.isChecked(ref, in: store.checkedHistoryRefs ?? []) }, set: { store.setHistoryBranchChecked(ref, checked: $0) }))
                .frame(width: 22, height: 24)
            // The double-click gesture covers the label only, so double-clicking
            // the scope checkbox just toggles it twice (a no-op).
            if let onDoubleClick {
                Label(title, systemImage: symbol).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { onDoubleClick() }
            } else {
                Label(title, systemImage: symbol).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.contentShape(Rectangle()).tag(ref).id(ref).help(ref)
    }
    private var commitMetadata: some View {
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
    private func loadCommitLineStats() async {
        commitLineStats = nil
        guard let hash = store.selectedCommit, let repository = store.repository else { return }
        do {
            let stats = try await repository.commitLineStats(hash: hash)
            guard !Task.isCancelled, store.repository === repository, store.selectedCommit == hash else { return }
            commitLineStats = stats
        } catch { }
    }
    private var changedFiles: some View {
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
    private func loadTags() async {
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
    private func compare(_ path: String) {
        guard let repository = store.repository, let target = store.historyComparisonTarget(for: path) else { return }
        ComparePresenter.show(title: path, repository: repository, target: target)
    }
    private func jump(_ value: String) {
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
    private func copy(_ text: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
    private func historyAction(_ action: HistoryAction, _ commit: GitCommit) {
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
    private func mutationSheet(_ request: Mutation) -> some View {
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
    private func perform(_ request: Mutation) {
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
    private func stashApplySheet(_ stash: GitStash) -> some View {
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
