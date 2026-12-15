import AppKit
import SwiftUI
import GitCore
import AuvGitLocalization

extension NativeCompactHistoryTable {
    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: NativeCompactHistoryTable
        weak var table: NSTableView?
        var observer: NSObjectProtocol?
        private var viewportUpdatePending = false
        var updatingSelection = false
        var didDeliverSelectionActivation = false
        /// Selection delivered by tableViewSelectionDidChange whose binding
        /// did not reflect the new primary afterwards (stale/constant
        /// binding). Only that delivery must not be repeated by the click
        /// handler; a live binding that was later cleared to nil must still
        /// resynchronize on an explicit click.
        var staleDeliveredSelection: Set<String>?
        var pendingScroll = true
        var appliedSelection: String?
        var rangeSelection = ListSelectionState<String>()
        var gate = HistoryPaginationGate(prefetchDistance: 10)
        lazy var pasteboard = NSPasteboard.general
        struct MenuScope: Equatable {
            let repository: UUID?
            let navigation: UUID?
        }
        struct MenuCommand {
            let action: HistoryAction
            let commit: GitCommit
            let scope: MenuScope
            let batchText: String?
        }
        init(_ parent: NativeCompactHistoryTable) { self.parent = parent }
        func numberOfRows(in tableView: NSTableView) -> Int { parent.virtualRows.count + parent.commits.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let identifier = NSUserInterfaceItemIdentifier("commit")
            let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? CompactHistoryCell ?? CompactHistoryCell()
            cell.identifier = identifier
            cell.configure(parent: parent, index: row)
            return cell
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { CompactHistoryRowView(frame: .zero) }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updatingSelection, let table else { return }
            let orderedIDs = parent.rowIDs
            let ids = Set(table.selectedRowIndexes.compactMap { orderedIDs.indices.contains($0) ? orderedIDs[$0] : nil })
            let clicked = orderedIDs.indices.contains(table.clickedRow) ? orderedIDs[table.clickedRow] : nil
            guard ids != rangeSelection.ids else { return }
            let primary = rangeSelection.select(ids, orderedIDs: orderedIDs, preferred: clicked)
            parent.selection = primary
            staleDeliveredSelection = parent.selection == primary ? nil : ids
            didDeliverSelectionActivation = true
            parent.onSelectCommits?(ids)
        }
        /// Clicking the initially auto-selected HEAD is an explicit request to
        /// open its journal files, even though the native selection is unchanged.
        /// When the click already changed the selection, tableViewSelectionDidChange
        /// delivered the callback; if the binding never reflected that delivery
        /// it must not make this path deliver it a second time. A live binding
        /// that was cleared afterwards (selection == nil while the row stays
        /// highlighted) is not stale: the click resynchronizes it.
        func activateSelectionFromExplicitClick(row: Int) {
            let orderedIDs = parent.rowIDs
            guard !updatingSelection, let table, orderedIDs.indices.contains(row) else { return }
            let id = orderedIDs[row]
            if table.selectedRowIndexes == IndexSet(integer: row), parent.selection != id, staleDeliveredSelection != [id] {
                parent.selection = rangeSelection.select([id], orderedIDs: orderedIDs, preferred: id)
                didDeliverSelectionActivation = true
                parent.onSelectCommits?([id])
                return
            }
            guard parent.requiresSelectionActivation, !didDeliverSelectionActivation,
                  table.selectedRowIndexes.contains(row) else { return }
            let ids = Set(table.selectedRowIndexes.compactMap { orderedIDs.indices.contains($0) ? orderedIDs[$0] : nil })
            guard !ids.isEmpty, ids == rangeSelection.ids else { return }
            didDeliverSelectionActivation = true
            parent.onSelectCommits?(ids)
        }
        @objc func showCommit() {
            guard let table, let commit = parent.commit(at: table.clickedRow) else { return }
            parent.onAction(.viewLog, commit)
        }
        func scheduleViewportUpdate() {
            guard !viewportUpdatePending else { return }
            viewportUpdatePending = true
            // Bounds notifications can arrive inside AppKit's table tiling.
            // Read visible rows after it has finished updating its geometry.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                viewportUpdatePending = false
                (table as? CompactHistoryTableView)?.refreshHistoryToolTips()
                requestMore()
            }
        }
        func requestMore() {
            guard let table else { return }
            let rows = table.rows(in: table.visibleRect)
            guard rows.length > 0, gate.shouldRequestMore(visibleIndex: NSMaxRange(rows) - 1, commitCount: parent.virtualRows.count + parent.commits.count, hasMore: parent.hasMore, isLoading: parent.isLoading) else { return }
            let generation = parent.navigationGeneration
            let query = parent.paginationContext
            DispatchQueue.main.async { [weak self] in
                guard let self, self.table != nil, parent.navigationGeneration == generation,
                      parent.paginationContext == query else { return }
                parent.onLoadMore()
            }
        }
    }
}
