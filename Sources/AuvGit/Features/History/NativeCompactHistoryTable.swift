import AppKit
import SwiftUI
import GitCore
import AuvGitLocalization

struct HistoryNativeReferenceBadge {
    let reference: String
    let label: String
    let state: String
    let color: HistoryGraphColorToken
    let labelWidth: CGFloat
    let stateWidth: CGFloat
    var width: CGFloat { labelWidth + stateWidth + 10 }
}

/// Merge fold toggling only responds over the graph actually drawn for the
/// row; the column may be far wider (many lanes elsewhere, or user-resized).
enum HistoryGraphClickHit {
    static func contains(x: CGFloat, rowLaneCount: Int) -> Bool {
        x < HistoryColumnLayout.leadingInset + HistoryColumnLayout.graphWidth(laneCount: rowLaneCount) + 4
    }
}

/// Compact history keeps native rows alive when repository commit identities change.
struct NativeCompactHistoryTable: NSViewRepresentable {
    let commits: [GitCommit]
    let graph: CommitGraph
    let styles: HistoryGraphStylePlan
    @Binding var selection: String?
    let navigationGeneration: UUID?
    /// Query identity (search/author); changing it re-arms pagination even
    /// when the first row and count happen to stay the same.
    var paginationContext: String = ""
    let graphWidth: CGFloat
    let nameWidth: CGFloat
    let dateWidth: CGFloat
    let showAvatars: Bool
    let showNames: Bool
    let showRemoteLabels: Bool
    let showTagLabels: Bool
    let isBusy: Bool
    let hasMore: Bool
    let isLoading: Bool
    let onLoadMore: () -> Void
    let onAction: (HistoryAction, GitCommit) -> Void

    var virtualRows: [HistoryVirtualRow] = []
    var selectedCommitIDs: Set<String> = []
    var onSelectCommits: ((Set<String>) -> Void)? = nil
    var identityMode: HistoryIdentityMode = .author
    var showEmails: Bool = false
    var showDate: Bool = true
    var showHash: Bool = true
    var showOverlap: Bool = false
    var overlapValues: [String: Int] = [:]
    var overlapIsLoading: Bool = false
    var collapsedCounts: [String: Int] = [:]
    var collapsedMerges: Set<String> = []
    var onToggleMerge: ((String) -> Void)? = nil
    var onGraphDrop: ((HistoryGraphDropRequest) -> Void)? = nil
    var currentBranch: GitBranch? = nil
    var branches: [GitBranch] = []
    var compact: Bool = true
    var messageWidth: CGFloat = 360
    var identityWidth: CGFloat = 110
    var hashWidth: CGFloat = 75
    var requiresSelectionActivation: Bool = false
    var terminalVisible = false
    var toolTipsEnabled = true
    var repositoryIdentity: UUID? = nil
    var horizontalContentWidth: CGFloat? = nil
    var rowIDs: [String] { virtualRows.map(\.id) + commits.map(\.hash) }
    func commit(at row: Int) -> GitCommit? {
        let index = row - virtualRows.count
        return commits.indices.contains(index) ? commits[index] : nil
    }
    func virtual(at row: Int) -> HistoryVirtualRow? { virtualRows.indices.contains(row) ? virtualRows[row] : nil }
    func mergeCount(_ commit: GitCommit) -> Int? { collapsedMerges.contains(commit.hash) ? collapsedCounts[commit.hash] ?? 0 : nil }

    func toolTip(at row: Int) -> String? {
        guard let commit = commit(at: row) else {
            return virtual(at: row).map { graphFeatureText($0 == .workingTree ? "Working Tree" : "Index") }
        }
        let signature = commit.signatureStatus == "signed" ? graphFeatureText("Signed (not verified)") : commit.signatureStatus
        return commit.subject + "\n" + identityMode.name(commit) + " <" + identityMode.email(commit) + ">\n"
            + HistoryCalendarDate.text(commit.committedDate) + "\n" + graphFeatureText("Signature") + ": " + signature
    }

    func referenceBadges(_ commit: GitCommit) -> [HistoryNativeReferenceBadge] {
        let visible = commit.refs.filter { styles.isVisibleReference($0) && (showRemoteLabels || !styles.isRemoteReference($0)) && (showTagLabels || !styles.isTagReference($0)) }
        let font = NSFont.systemFont(ofSize: 10, weight: .medium)
        return (compact ? Array(visible.prefix(1)) : visible).map { ref in
            let canonical = HistoryGraphStylePlan.canonicalReference(ref).replacingOccurrences(of: "HEAD -> ", with: "")
            let branch = branches.first { !$0.isRemote && "refs/heads/" + $0.name == canonical } ?? currentBranch.flatMap { canonical == "refs/heads/" + $0.name || canonical == $0.name ? $0 : nil }
            let state: String
            if let branch, branch.upstream != nil, let ahead = branch.ahead, let behind = branch.behind {
                state = (ahead > 0 ? " ↑\(ahead)" : "") + (behind > 0 ? " ↓\(behind)" : "")
            } else { state = "" }
            let label = styles.referenceLabel(ref)
            return HistoryNativeReferenceBadge(reference: ref, label: label, state: state,
                color: styles.referenceStyle(for: ref, commitHash: commit.hash, tracking: branch).color,
                labelWidth: min(80, (label as NSString).size(withAttributes: [.font: font]).width),
                stateWidth: (state as NSString).size(withAttributes: [.font: font]).width)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = horizontalContentWidth != nil
        scroll.autohidesScrollers = horizontalContentWidth != nil
        scroll.allowHorizontalRubberBand()
        scroll.drawsBackground = false
        let table = CompactHistoryTableView()
        table.usesWorkspaceAdvancedResetHotKey = compact
        table.toolTipsEnabled = toolTipsEnabled
        table.toolTipForRow = { [weak coordinator = context.coordinator] row in
            coordinator?.parent.toolTip(at: row)
        }
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = HistoryColumnLayout.rowHeight(compact: compact)
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .regular
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        let column = NSTableColumn(identifier: .init("history"))
        if let horizontalContentWidth { column.minWidth = horizontalContentWidth }
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.showCommit)
        table.menu = NSMenu()
        table.menu?.delegate = context.coordinator
        table.registerForDraggedTypes([HistoryGraphDragPayload.pasteboardType])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.graphClick = { [weak coordinator = context.coordinator] row, x in
            guard let coordinator, let commit = coordinator.parent.commit(at: row), commit.parents.count > 1 else { return false }
            // Hit-test against this row's drawn graph, not the whole column:
            // badges and subject text start right after the row's lanes.
            let graphIndex = row - coordinator.parent.virtualRows.count
            guard coordinator.parent.graph.rows.indices.contains(graphIndex),
                  HistoryGraphClickHit.contains(x: x, rowLaneCount: coordinator.parent.graph.rows[graphIndex].laneCount) else { return false }
            coordinator.parent.onToggleMerge?(commit.hash)
            return coordinator.parent.onToggleMerge != nil
        }
        table.didClickSelection = { [weak coordinator = context.coordinator] row in
            coordinator?.activateSelectionFromExplicitClick(row: row)
        }
        scroll.documentView = table
        context.coordinator.table = table
        scroll.contentView.postsBoundsChangedNotifications = true
        context.coordinator.observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak coordinator = context.coordinator] _ in
            MainActor.assumeIsolated { coordinator?.scheduleViewportUpdate() }
        }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let previous = coordinator.parent
        coordinator.parent = self
        if previous.navigationGeneration != navigationGeneration || (!previous.requiresSelectionActivation && requiresSelectionActivation) {
            coordinator.didDeliverSelectionActivation = false
        }
        guard let table = coordinator.table else { return }
        let historyTable = table as? CompactHistoryTableView
        historyTable?.toolTipsEnabled = toolTipsEnabled
        if previous.terminalVisible != terminalVisible || previous.navigationGeneration != navigationGeneration {
            historyTable?.invalidateHistoryToolTips()
        }
        table.rowHeight = HistoryColumnLayout.rowHeight(compact: compact)
        coordinator.updatingSelection = true
        if previous.navigationGeneration != navigationGeneration {
            coordinator.rangeSelection = .init()
            coordinator.gate.reset()
            coordinator.staleDeliveredSelection = nil
        }
        if let selection, coordinator.staleDeliveredSelection?.contains(selection) == true {
            // The binding caught up with the delivered selection; a later
            // click on that row is a fresh explicit activation again.
            coordinator.staleDeliveredSelection = nil
        }
        if previous.paginationContext != paginationContext { coordinator.gate.reset() }
        if let horizontalContentWidth, previous.horizontalContentWidth != horizontalContentWidth,
           let column = table.tableColumns.first {
            column.minWidth = horizontalContentWidth
            table.sizeLastColumnToFit()
        }
        let rowIDs = self.rowIDs
        if previous.isLoading, !isLoading {
            coordinator.gate.loadFinished(commitCount: rowIDs.count)
        }
        coordinator.rangeSelection.synchronize(primary: selection, orderedIDs: rowIDs)
        if !selectedCommitIDs.isEmpty {
            coordinator.rangeSelection.select(selectedCommitIDs, orderedIDs: rowIDs, preferred: selection)
        }
        let changed = previous.commits != commits || previous.virtualRows != virtualRows
        if changed {
            if previous.commits.first?.hash != commits.first?.hash { coordinator.gate.reset() }
            table.reloadData()
        } else {
            // Appearance and selection updates reuse the visible native cells too.
            let visibleRows = table.rows(in: table.visibleRect)
            for row in visibleRows.location..<NSMaxRange(visibleRows) where row < table.numberOfRows {
                if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? CompactHistoryCell {
                    cell.configure(parent: self, index: row)
                }
            }
        }
        let row = rowIDs.firstIndex { $0 == selection }
        let selectedRows = IndexSet(rowIDs.indices.filter { coordinator.rangeSelection.ids.contains(rowIDs[$0]) })
        if table.selectedRowIndexes != selectedRows {
            table.selectRowIndexes(selectedRows, byExtendingSelection: false)
        }
        coordinator.updatingSelection = false
        if previous.navigationGeneration != navigationGeneration { coordinator.pendingScroll = true }
        if coordinator.pendingScroll || coordinator.appliedSelection != selection, let row {
            coordinator.pendingScroll = false
            table.scrollRowToVisible(row)
        }
        coordinator.appliedSelection = selection
        historyTable?.refreshHistoryToolTips()
        coordinator.requestMore()
    }
    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) {
        if let observer = coordinator.observer { NotificationCenter.default.removeObserver(observer) }
        (coordinator.table as? CompactHistoryTableView)?.toolTipsEnabled = false
        coordinator.table = nil
    }

}
