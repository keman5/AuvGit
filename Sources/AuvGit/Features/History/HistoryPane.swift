import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

    func historyText(_ key: String, _ arguments: CVarArg...) -> String {
    L10n.text(key, table: "Detail", arguments: arguments)
}

enum HistoryAction: String, CaseIterable {
    case viewLog, show, copyHash, copyMessage, createBranch, createTag, checkout, cherryPick, revert, reset, resetAdvanced, rebase, useCommitMessage
    var isMutation: Bool { ![Self.viewLog, .show, .copyHash, .copyMessage, .useCommitMessage].contains(self) }
}

func historyActionText(_ key: String) -> String { L10n.text(key, table: "HistoryActions") }

struct HistoryPaginationGate {
    let prefetchDistance: Int
    /// A page that failed or added no new commits may be retried by scrolling
    /// again, but not in a tight loop while the error keeps recurring.
    static let retryInterval: TimeInterval = 2
    private var lastRequestedCount: Int?
    private var retryNotBefore: Date?

    init(prefetchDistance: Int) {
        self.prefetchDistance = max(1, prefetchDistance)
    }

    mutating func shouldRequestMore(visibleIndex: Int, commitCount: Int, hasMore: Bool, isLoading: Bool, now: Date = Date()) -> Bool {
        guard hasMore, !isLoading, commitCount > 0,
              visibleIndex >= max(0, commitCount - prefetchDistance) else { return false }
        if lastRequestedCount == commitCount {
            guard let retryNotBefore, now >= retryNotBefore else { return false }
        }
        lastRequestedCount = commitCount
        retryNotBefore = nil
        return true
    }

    /// Call when a page load finishes. If the count did not grow (the request
    /// failed, or every row was a duplicate), arm a delayed retry instead of
    /// treating the request as permanently satisfied.
    mutating func loadFinished(commitCount: Int, now: Date = Date()) {
        guard lastRequestedCount == commitCount else { return }
        retryNotBefore = now.addingTimeInterval(Self.retryInterval)
    }

    mutating func reset() { lastRequestedCount = nil; retryNotBefore = nil }
}

/// Batch copy text shared by the context menu and keyboard shortcuts so both
/// entrances copy the same content for a multi-selection.
enum HistoryBatchCopy {
    static func text(action: HistoryAction, commits: [GitCommit]) -> String? {
        switch action {
        case .copyHash: commits.map(\.hash).joined(separator: "\n")
        case .copyMessage: commits.map(\.subject).joined(separator: "\n")
        default: nil
        }
    }
    /// Only copy actions may run on a multi-selection, matching the menu.
    static func allowsKeyboardAction(_ action: HistoryAction, selectedCount: Int) -> Bool {
        selectedCount <= 1 || action == .copyHash || action == .copyMessage
    }
}

struct HistoryPane: View {
    let commits: [GitCommit]
    @Binding var selection: String?
    @State private var collapsedMerges = Set<String>()
    @State private var pendingGraphDrop: HistoryGraphDropRequest?
    @StateObject private var overlapCache = HistoryOverlapCache()
    @Binding var search: String
    let isLoading: Bool
    let hasMore: Bool
    let onLoadMore: () -> Void

    var isBusy: Bool = false
    var onAction: (HistoryAction, GitCommit) -> Void = { _, _ in }
    var onShowChanges: () -> Void = {}
    var compact: Bool = false
    var showsSearch: Bool = true
    var showsDetails: Bool = true
    var remoteBranchNames: Set<String> = []
    var visibleRemoteBranchNames: Set<String>? = nil
    var currentBranch: GitBranch? = nil
    var localUnpushedCommitHashes: Set<String>? = nil
    var navigationGeneration: UUID? = nil
    /// Scroll-only navigation (e.g. sidebar branch jump). Unlike
    /// `navigationGeneration` it must not clear collapsed merges.
    var scrollGeneration: UUID? = nil
    var onJump: (String) -> Void = { _ in }
    var firstParentGraph: Bool = false
    var onFind: () -> Void = {}
    @State private var searchFocusRequest: UUID?

    @Binding var authorFilter: String
    var selectedCommitIDs: Set<String> = []
    var onSelectCommits: ((Set<String>) -> Void)? = nil
    var virtualRows: [HistoryVirtualRow] = []
    /// Returns whether the drop operation actually started; false keeps the
    /// preview sheet open so the user can retry instead of a silent no-op.
    var onGraphDrop: ((HistoryGraphDropRequest) -> Bool)? = nil
    var overlapLoader: ((String, [String]) async throws -> [String: Int])? = nil
    var graphRepositoryIdentity: UUID? = nil
    var branches: [GitBranch] = []
    var graphHeadCommitID: String? = nil
    var requiresSelectionActivation: Bool = false
    var terminalVisible = false
    var toolTipsEnabled = true
    var isActive = true
    var onResetFallback: ((Bool) -> Void)? = nil
    @SettingsValue(SettingsKeys.historyShowAuthorAvatars) private var showAvatars
    @SettingsValue(SettingsKeys.historyShowAuthorNames) private var showNames
    @SettingsValue(SettingsKeys.historyShowRemoteLabels) private var showRemoteLabels
    @SettingsValue(SettingsKeys.historyShowTagLabels) private var showTagLabels
    @SettingsValue(SettingsKeys.historyIdentityMode) private var identityModeValue
    @SettingsValue(SettingsKeys.historyShowIdentityEmails) private var showEmails
    @SettingsValue(SettingsKeys.historyShowDateColumn) private var showDate
    @SettingsValue(SettingsKeys.historyShowHashColumn) private var showHash
    @SettingsValue(SettingsKeys.historyShowOverlapColumn) private var showOverlap
    private var identityMode: HistoryIdentityMode { HistoryIdentityMode(rawValue: identityModeValue) ?? .author }
    @StateObject private var graphCache = HistoryGraphCache()
    @State private var jumpHash = ""
    @State private var authorWidth: CGFloat = 110
    @State private var graphColumnWidth: CGFloat = HistoryColumn.graph.minimumWidth
    @State private var messageWidth: CGFloat = 360
    @State private var hashWidth: CGFloat = 75
    @State private var dateWidth: CGFloat = 150

    var body: some View {
        GeometryReader { geometry in
            let preserved = selectedCommitIDs.union(selection.map { [$0] } ?? [])
            let projection = HistoryMergeCollapse.project(commits, collapsed: collapsedMerges, preserving: preserved)
            let visible = projection.commits
            let graph = graphCache.graph(commits: visible, firstParent: firstParentGraph)
            let styles = graphCache.styles(commits: visible, remoteBranchNames: remoteBranchNames, localUnpushedHashes: localUnpushedCommitHashes, currentBranch: currentBranch, visibleRemoteBranchNames: visibleRemoteBranchNames)
            let nameWidth = compact ? graphCache.compactNameWidth(commits: visible, showsAvatar: showAvatars, mode: identityMode, names: showNames, emails: showEmails) : authorWidth
            let calendarWidth = compact ? graphCache.compactDateWidth(commits: visible) : dateWidth
            let identityWidth = (showAvatars || showNames || showEmails) ? (compact ? min(100, (showAvatars ? 18 : 0) + nameWidth + (showAvatars ? 4 : 0)) : authorWidth) : 0
            let contentWidth = graphWidth(graph) + (compact ? 220 : messageWidth) + identityWidth + (showDate ? calendarWidth + 4 : 0) + (showHash ? hashWidth + 4 : 0) + (showOverlap ? 69 : 0) + 24
            VStack(spacing: 0) {
                if showsSearch {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            if compact { Label(designWorkspaceText("Commit history"), systemImage: "clock.arrow.circlepath").font(.system(size: 12, weight: .semibold)) }
                            searchControl
                            if !compact { filterControls }
                            HistoryDisplayMenu()
                        }
                        VStack(spacing: 8) { HStack { searchControl; HistoryDisplayMenu() }; if !compact { filterControls } }
                    }.controlSize(.small).padding(.horizontal, AuvGitStyle.horizontalInset).padding(.vertical, 8).auvGitChrome()
                    Divider()
                }
                ScrollView(.horizontal) {
                    VStack(spacing: 0) {
                        if !compact {
                            HStack(spacing: 4) {
                                columnHeader(historyText("history.graph"), column: .graph, width: $graphColumnWidth, minimumWidth: HistoryColumnLayout.graphWidth(laneCount: graph.laneCount))
                                columnHeader(historyText("history.message"), column: .message, width: $messageWidth)
                                if identityWidth > 0 { columnHeader(graphFeatureText(identityMode == .author ? "Author" : "Committer"), column: .author, width: $authorWidth) }
                                if showDate { columnHeader(historyText("history.date"), column: .date, width: $dateWidth) }
                                if showHash { columnHeader(historyText("history.hash"), column: .hash, width: $hashWidth) }
                                if showOverlap { Text(graphFeatureText("Overlap")).frame(width: 65, alignment: .leading) }
                            }.font(AuvGitStyle.captionMediumFont).foregroundStyle(.secondary).padding(.leading, HistoryColumnLayout.leadingInset).frame(height: 28).frame(maxWidth: .infinity, alignment: .leading).auvGitChrome()
                            Divider()
                        }
                        NativeCompactHistoryTable(commits: visible, graph: graph, styles: styles,
                            selection: $selection, navigationGeneration: scrollGeneration ?? navigationGeneration,
                            paginationContext: search + "\0" + authorFilter,
                            graphWidth: graphWidth(graph), nameWidth: nameWidth, dateWidth: calendarWidth,
                            showAvatars: showAvatars, showNames: showNames,
                            showRemoteLabels: showRemoteLabels, showTagLabels: showTagLabels,
                            isBusy: isBusy, hasMore: hasMore, isLoading: isLoading, onLoadMore: onLoadMore, onAction: onAction,
                            virtualRows: virtualRows, selectedCommitIDs: selectedCommitIDs, onSelectCommits: onSelectCommits,
                            identityMode: identityMode, showEmails: showEmails, showDate: showDate, showHash: showHash,
                            showOverlap: showOverlap, overlapValues: overlapCache.values, overlapIsLoading: overlapCache.isLoading,
                            collapsedCounts: projection.hiddenCounts, collapsedMerges: collapsedMerges,
                            onToggleMerge: { hash in if !collapsedMerges.insert(hash).inserted { collapsedMerges.remove(hash) } },
                            onGraphDrop: onGraphDrop == nil ? nil : { pendingGraphDrop = preparedDrop($0) }, currentBranch: currentBranch, branches: branches,
                            compact: compact, messageWidth: messageWidth, identityWidth: authorWidth, hashWidth: hashWidth,
                            requiresSelectionActivation: requiresSelectionActivation, terminalVisible: terminalVisible,
                            toolTipsEnabled: toolTipsEnabled, repositoryIdentity: graphRepositoryIdentity)
                            .overlay { if visible.isEmpty && virtualRows.isEmpty { emptyHistory.allowsHitTesting(false) } }
                    }.frame(width: max(geometry.size.width, contentWidth), alignment: .leading)
                }
                .scrollIndicators(compact ? .hidden : .automatic, axes: .horizontal)
                if showOverlap {
                    HStack(spacing: 6) {
                        if overlapCache.isLoading { ProgressView().controlSize(.mini) }
                        Text(overlapCache.error ?? graphFeatureText("Overlap explanation")).font(.system(size: 10)).foregroundStyle(.secondary)
                        Spacer()
                    }.padding(.horizontal, AuvGitStyle.horizontalInset).padding(.vertical, 4)
                }
                if !compact, showsDetails, let commit = commits.first(where: { $0.hash == selection }) {
                    Divider()
                    VStack(alignment: .leading, spacing: 5) {
                        Text(commit.hash).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        CommitIdentityDetails(commit: commit)
                        ScrollView { Text(commit.body.isEmpty ? commit.subject : commit.body).font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }.frame(minHeight: 45, maxHeight: 115)
                    }.padding(.horizontal, AuvGitStyle.horizontalInset).padding(.vertical, 10).auvGitChrome().accessibilityLabel(historyText("history.details"))
                }
            }.background(AuvGitStyle.canvas)
                .background(HistoryKeyboardRegion(paneScoped: compact, isActive: isActive, canPerform: { action in
                    if action.isMutation && isBusy { return true }
                    if commits.contains(where: { $0.hash == selection }) { return true }
                    if (action == .reset || action == .resetAdvanced), onResetFallback != nil { return true }
                    return false
                }, action: { action in
                    if action.isMutation && isBusy { return }
                    // Multi-selection: only batch copy runs, exactly like the
                    // context menu. Other actions are swallowed (same policy
                    // as busy) instead of acting on the primary commit alone.
                    let batch = commits.filter { selectedCommitIDs.contains($0.hash) }
                    if batch.count > 1 {
                        if HistoryBatchCopy.allowsKeyboardAction(action, selectedCount: batch.count),
                           let text = HistoryBatchCopy.text(action: action, commits: batch) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                        }
                        return
                    }
                    if let commit = commits.first(where: { $0.hash == selection }) {
                        onAction(action, commit)
                    } else if action == .reset || action == .resetAdvanced {
                        onResetFallback?(action == .resetAdvanced)
                    }
                }, find: { if showsSearch { searchFocusRequest = UUID() } else { onFind() } }, navigate: { child in
                    guard let target = HistoryCommitNavigation.target(commits: commits, selection: selection, child: child) else { return }
                    selection = target
                    onSelectCommits?([target])
                }, showChanges: onShowChanges))
                .task(id: overlapTaskKey) {
                    await overlapCache.load(selected: selection, commits: commits, generation: navigationGeneration, enabled: showOverlap, loader: overlapLoader)
                }
                .onChange(of: navigationGeneration) { _, _ in collapsedMerges.removeAll(); pendingGraphDrop = nil }
                .sheet(isPresented: Binding(get: { pendingGraphDrop != nil }, set: { if !$0 { pendingGraphDrop = nil } })) {
                    if let request = pendingGraphDrop {
                        HistoryGraphDropPreview(request: request, confirm: { confirmed in
                            guard !isBusy, commits.contains(where: { $0.hash == confirmed.targetCommitID }),
                                  onGraphDrop?(confirmed) == true else { return }
                            pendingGraphDrop = nil
                        }, cancel: { pendingGraphDrop = nil })
                    }
                }
        }
    }
    private func preparedDrop(_ request: HistoryGraphDropRequest) -> HistoryGraphDropRequest {
        var request = request
        request.repositoryIdentity = graphRepositoryIdentity
        request.expectedHeadCommitID = graphHeadCommitID ?? commits.first { commit in commit.refs.contains { HistoryGraphStylePlan.canonicalReference($0) == "HEAD" || $0.hasPrefix("HEAD -> ") && !$0.hasSuffix("~") } }?.hash
        switch request.source {
        case .head: request.expectedSourceCommitID = request.expectedHeadCommitID
        case .localBranch(let name):
            request.sourceIsCurrentBranch = currentBranch.map { "refs/heads/" + $0.name == name } ?? false
            request.expectedSourceCommitID = commits.first { commit in commit.refs.contains { HistoryGraphStylePlan.canonicalReference($0).replacingOccurrences(of: "HEAD -> ", with: "") == name && !$0.hasSuffix("~") } }?.hash
        case .commits(let ids):
            request.expectedSourceCommitID = ids.first
            let selected = Set(ids)
            let byHash = Dictionary(uniqueKeysWithValues: commits.map { ($0.hash, $0) })
            var cursor = request.expectedHeadCommitID
            var chain: [String] = []
            while let hash = cursor, chain.count < ids.count, let commit = byHash[hash], commit.parents.count == 1 {
                chain.append(hash); cursor = commit.parents.first
            }
            request.isContiguousHeadRange = chain.count == ids.count && Set(chain) == selected
        }
        return request
    }
    private var overlapTaskKey: String {
        (navigationGeneration?.uuidString ?? "") + "|" + (selection ?? "") + "|" + String(showOverlap) + "|" + commits.map(\.hash).joined(separator: ",")
    }
    private var emptyHistory: some View {
        ContentUnavailableView {
            Label(isLoading ? historyText("history.loading") : historyText("history.empty"), systemImage: "clock.arrow.circlepath")
        } description: {
            Text(search.isEmpty ? historyText("history.emptyDescription") : historyText("history.noResults"))
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var searchControl: some View { HistorySearchControl(search: $search, focusRequest: searchFocusRequest) }
    private var filterControls: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) { Image(systemName: "person").foregroundStyle(.secondary); StableTextField(workflowText("Author"), text: $authorFilter, rounded: false) }.padding(.horizontal, 8).frame(height: 24).auvGitInputSurface().frame(width: 140)
            HStack(spacing: 6) { Image(systemName: "number").foregroundStyle(.secondary); StableTextField(workflowText("Commit hash"), text: $jumpHash, onSubmit: { onJump(jumpHash) }, rounded: false) }.padding(.horizontal, 8).frame(height: 24).auvGitInputSurface().frame(width: 110)
        }
    }
    private func graphWidth(_ graph: CommitGraph) -> CGFloat {
        max(compact ? HistoryColumnLayout.laneSpacing : graphColumnWidth,
            HistoryColumnLayout.graphWidth(laneCount: graph.laneCount))
    }
    private func columnHeader(_ title: String, column: HistoryColumn, width: Binding<CGFloat>, minimumWidth: CGFloat = 0) -> some View {
        HistoryColumnHeader(title: title, column: column, width: Binding(
            get: { max(minimumWidth, width.wrappedValue) },
            set: { width.wrappedValue = max(minimumWidth, $0) }
        ))
    }
}
