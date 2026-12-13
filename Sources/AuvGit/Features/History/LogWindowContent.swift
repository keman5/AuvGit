import AppKit
import SwiftUI
import Combine
import GitCore
import AuvGitLocalization

/// Phase 3: log window content, split from LogWindow.swift
/// (400-line file limit). Details/actions live in LogWindowContent+Details.
/// Phase 3 fine-grained subscription demo: this label observes
/// HistoryState alone, so operation/selection/workspace publications no
/// longer invalidate it; only a commits change does.
private struct HistoryCommitCountLabel: View {
    let historyState: HistoryState
    var body: some View {
        Text("\(historyState.commits.count)").monospacedDigit().fixedSize(horizontal: true, vertical: false).layoutPriority(1)
    }
}

struct LogWindowContent: View {
    @ObservedObject var store: RepositoryStore
    var historyFocus: WorkspaceFileFocus? = nil
    @ObservedObject var shortcuts = KeyboardShortcuts.shared
    @State var resetRequest: HistoryResetRequest?
    @SettingsValue(SettingsKeys.languagePreference) var language
    @State var refSearch = ""
    @State var highlightedReference: String?
    @State var referenceRange = ListSelectionState<String>()
    @StateObject var branchSelection = LogBranchSelection()
    @State var fileRange = ListSelectionState<String>()
    @State var tags: [ManagedTag] = []
    @State var showOperationLog = false
    @State var mutation: Mutation?
    @State var mutationError: String?
    @State var stashApplyRequest: GitStash?
    @State var stashApplyError: String?
    @State var jumpRequest = UUID()
    @State var tagsRequest = UUID()
    @State var tagsLoading = false
    @State var tagsReloadPending = false
    @State var lastTagsError: String?
    @State var rebaseCommit: GitCommit?
    @State var name = ""
    @State var switchAfterBranch = true
    @State var parent = 1
    @State var fileSortOrder: [KeyPathComparator<GitCommitFile>] = []
    @State var commitLineStats: GitCommitLineStats?
    struct Mutation: Identifiable {
        let id = UUID()
        let action: HistoryAction
        let commit: GitCommit
    }
    var commit: GitCommit? { store.commits.first { $0.hash == store.selectedCommit } }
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
                HistoryCommitCountLabel(historyState: store.historyState)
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
    var referenceSidebar: some View {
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
    var referenceSelection: String { store.historyStashRef ?? HistoryReference.canonical(store.historyRef, branches: store.branches, tags: tags.map(\.name)) ?? "" }
    var referenceListSelection: Binding<Set<String>> {
        let selection = ListSelectionState.binding($referenceRange, primary: $highlightedReference, orderedIDs: visibleReferenceIDs)
        return Binding(get: { selection.wrappedValue }, set: { references in
            selection.wrappedValue = references
            branchSelection.select(references, in: store)
        })
    }
    var visibleStashes: [GitStash] {
        store.stashes.filter { LogReferenceFilter.matches(title: $0.datedTitle, query: refSearch) }
    }
    var visibleReferenceIDs: [String] {
        (LogReferenceFilter.matches(title: "HEAD", query: refSearch) ? ["HEAD"] : [])
        + (LogReferenceFilter.matches(title: logText("Recyclable commits"), query: refSearch) ? [HistoryBranchScope.recyclable] : [])
        + [false, true].flatMap { remote in
            store.branches.filter { $0.isRemote == remote && LogReferenceFilter.matches(title: $0.name, query: refSearch) }.map(HistoryBranchScope.branchRef)
        }
        + tags.filter { LogReferenceFilter.matches(title: $0.name, query: refSearch) }.map { "refs/tags/" + $0.name }
        + visibleStashes.map(HistoryBranchScope.stashRef)
    }
    func copyReference() -> [NSItemProvider] {
        let selected = referenceRange.selected(primary: highlightedReference, orderedIDs: visibleReferenceIDs)
        let names = visibleReferenceIDs.filter(selected.contains).map { reference in
            LogReferenceCopy.name(reference: reference, branches: store.branches,
                                  stashes: store.stashes, recyclableTitle: logText("Recyclable commits"))
        }
        return names.isEmpty ? [] : [NSItemProvider(object: names.joined(separator: "\n") as NSString)]
    }
    func syncHighlightedReference() {
        // External navigation moves the highlight; an explicit multi-range
        // selection by the user is left alone.
        let selected = referenceRange.selected(primary: highlightedReference, orderedIDs: visibleReferenceIDs)
        guard selected.count <= 1 else { return }
        let target = referenceSelection
        if !target.isEmpty, highlightedReference != target { highlightedReference = target }
    }
    func referenceRows(remote: Bool) -> some View {
        ForEach(store.branches.filter { $0.isRemote == remote && (refSearch.isEmpty || $0.name.localizedCaseInsensitiveContains(refSearch)) }) { branch in
            let ref = HistoryBranchScope.branchRef(branch)
            scopeRow(ref, title: branch.name, symbol: branch.isCurrent ? "checkmark.circle.fill" : "arrow.triangle.branch")
        }
    }
    func scopeRow(_ ref: String, title: String, symbol: String, onDoubleClick: (() -> Void)? = nil) -> some View {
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
}
