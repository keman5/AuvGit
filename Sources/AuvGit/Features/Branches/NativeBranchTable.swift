import AppKit
import SwiftUI
import GitCore

struct NativeBranchTable: NSViewRepresentable {
    let branches: [GitBranch]
    var remoteNames: [String] = []
    let stashes: [GitStash]
    let repositoryPath: String?
    var repositoryIdentity: ObjectIdentifier? = nil
    let currentBranch: String
    let isBusy: Bool
    @Binding var localExpanded: Bool
    @Binding var stashesExpanded: Bool
    @Binding var selection: String?
    let onAction: (SidebarAction, String) -> Void
    let onRenameStash: (GitStash) -> Void
    let onShortcut: (NSEvent) -> Bool
    var onApplyStash: (GitStash, Bool) -> Void = { _, _ in }
    var onDropStashes: (([GitStash]) -> Void)? = nil

    struct Row: Equatable {
        let id: String
        let title: String
        let symbol: String
        var depth = 0
        var parentFolders: [String] = []
        var current = false
        var upstream: String? = nil
        var expanded: Bool? = nil
        var isGroup: Bool { expanded != nil }
        var remoteRoot: String? {
            id.hasPrefix("folder:remote:") && parentFolders.isEmpty ? String(id.dropFirst("folder:remote:".count)) : nil
        }
        var target: String { String(id.dropFirst(id.firstIndex(of: ":").map { id.distance(from: id.startIndex, to: $0) + 1 } ?? 0)) }
    }
    var rows: [Row] { visibleRows(treeRows(), collapsed: []) }
    func treeRows() -> [Row] {
        var result: [Row] = []
        for remote in [false, true] {
            let group = remote ? "remote" : "local"
            if !remote { result.append(Row(id: "group:local", title: interactionText("Local Branches"), symbol: "", expanded: localExpanded)) }
            let selected = branches.filter { $0.isRemote == remote }.sorted { $0.name < $1.name }
            let roots = remote ? Set(remoteNames + selected.compactMap { $0.name.split(separator: "/").first.map(String.init) }).sorted() : []
            let groups: [(String?, [GitBranch])] = remote
                ? roots.map { name in (name, selected.filter { $0.name.hasPrefix(name + "/") }) }
                : [(nil, selected)]
            for (root, groupBranches) in groups {
                var folders = Set<String>()
                if let root {
                    let id = "folder:remote:" + root
                    folders.insert(id)
                    result.append(Row(id: id, title: root, symbol: "folder", expanded: true))
                }
                for branch in groupBranches {
                    let parts = branch.name.split(separator: "/").map(String.init)
                    var parents: [String] = []
                    for index in 0..<max(0, parts.count - 1) {
                        let id = "folder:" + group + ":" + parts.prefix(index + 1).joined(separator: "/")
                        if folders.insert(id).inserted {
                            result.append(Row(id: id, title: parts[index], symbol: "folder", depth: index + (remote ? 0 : 1), parentFolders: parents, expanded: true))
                        }
                        parents.append(id)
                    }
                    result.append(Row(id: (remote ? "remote:" : "branch:") + branch.name, title: parts.last ?? branch.name,
                        symbol: remote ? "network" : "arrow.triangle.branch", depth: parts.count - (remote ? 1 : 0), parentFolders: parents, current: branch.isCurrent, upstream: remote ? nil : branch.upstream))
                }
            }
        }
        if !stashes.isEmpty {
            result.append(Row(id: "group:stash", title: interactionText("Stashes"), symbol: "", expanded: stashesExpanded))
            result += stashes.map { Row(id: "stash:" + $0.ref, title: $0.datedTitle, symbol: "archivebox", depth: 1) }
        }
        return result
    }
    func visibleRows(_ tree: [Row], collapsed: Set<String>) -> [Row] {
        var groupExpanded = true
        return tree.compactMap { row in
            if row.id.hasPrefix("group:") { groupExpanded = row.expanded == true; return row }
            if row.id.hasPrefix("folder:remote:"), row.parentFolders.isEmpty { groupExpanded = true }
            guard groupExpanded, row.parentFolders.allSatisfy({ !collapsed.contains($0) }) else { return nil }
            var value = row
            if row.isGroup { value.expanded = !collapsed.contains(row.id) }
            return value
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = BranchScrollView()
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = .init()
        scroll.hasVerticalScroller = true; scroll.allowHorizontalRubberBand(); scroll.autohidesScrollers = true; scroll.drawsBackground = false
        // Reserve scrollbar space instead of letting an overlay hide row status.
        scroll.scrollerStyle = .legacy
        let table = Table()
        table.style = .plain
        table.coordinator = context.coordinator
        table.headerView = nil; table.backgroundColor = .clear
        table.rowHeight = 27; table.usesAutomaticRowHeights = false; table.intercellSpacing = .zero
        table.allowsEmptySelection = true; table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle; table.autoresizingMask = [.width]
        let column = NSTableColumn(identifier: .init("branch")); column.width = 250; table.addTableColumn(column)
        table.delegate = context.coordinator; table.dataSource = context.coordinator
        table.target = context.coordinator; table.doubleAction = #selector(Coordinator.open)
        table.setAccessibilityLabel(interactionText("Branches"))
        scroll.documentView = table; context.coordinator.table = table
        context.coordinator.update(self)
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.update(self) }

}
extension NativeBranchTable {
    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: NativeBranchTable
        var rows: [Row] = []
        var treeRows: [Row] = []
        var collapsedFolders: Set<String> = []
        private var displayedCollapsedFolders: Set<String> = []
        weak var table: NSTableView?
        var updating = false
        var rangeSelection = ListSelectionState<String>()
        lazy var pasteboard = NSPasteboard.general
        init(_ parent: NativeBranchTable) { self.parent = parent }
        func update(_ value: NativeBranchTable) {
            let repositoryChanged = parent.repositoryPath != value.repositoryPath || parent.repositoryIdentity != value.repositoryIdentity
            let rebuild = treeRows.isEmpty || repositoryChanged || parent.branches != value.branches || parent.remoteNames != value.remoteNames || parent.stashes != value.stashes
                || treeRows.first(where: { $0.id == "group:local" })?.expanded != value.localExpanded
                || (!value.stashes.isEmpty && treeRows.first(where: { $0.id == "group:stash" })?.expanded != value.stashesExpanded)
            let currentChanged = repositoryChanged || parent.currentBranch != value.currentBranch
            parent = value
            if repositoryChanged {
                collapsedFolders = []; rangeSelection = .init()
                rangeSelection.synchronizePrimaryForDetails(parent.selection)
            }
            if rebuild { treeRows = value.treeRows() }
            if currentChanged, let current = treeRows.first(where: { $0.current }) { collapsedFolders.subtract(current.parentFolders) }
            let newRows = rebuild || displayedCollapsedFolders != collapsedFolders ? value.visibleRows(treeRows, collapsed: collapsedFolders) : rows
            displayedCollapsedFolders = collapsedFolders
            guard let table else { rows = newRows; return }
            updating = true; defer { updating = false }
            rangeSelection.synchronize(primary: parent.selection, orderedIDs: newRows.map(\.id))
            if rows != newRows { rows = newRows; table.reloadData() }
            let selected = IndexSet(rows.indices.filter { rangeSelection.ids.contains(rows[$0].id) })
            if table.selectedRowIndexes != selected { table.selectRowIndexes(selected, byExtendingSelection: false) }
        }
        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { rows.indices.contains(row) && !rows[row].id.hasPrefix("group:") }
        func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposedSelectionIndexes: IndexSet) -> IndexSet {
            IndexSet(proposedSelectionIndexes.filter { rows.indices.contains($0) && !rows[$0].id.hasPrefix("group:") })
        }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row) else { return nil }
            let id = NSUserInterfaceItemIdentifier("branchCell")
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? Cell ?? Cell(frame: .zero)
            cell.identifier = id; cell.configure(rows[row], coordinator: self); return cell
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = RowView()
            view.current = rows[row].current
            view.usesSoftSelection = true
            return view
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table else { return }
            let ids = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
            let clicked = rows.indices.contains(table.clickedRow) ? rows[table.clickedRow].id : nil
            let primary = rangeSelection.select(ids, orderedIDs: rows.map(\.id), preferred: clicked)
            parent.selection = ids.count == 1 && rows.first(where: { $0.id == primary })?.isGroup == false ? primary : nil
            rangeSelection.synchronizePrimaryForDetails(parent.selection)
        }
        @objc func toggle(_ button: NSButton) {
            switch button.identifier?.rawValue {
            case "group:local": parent.localExpanded.toggle()
            case "group:stash": parent.stashesExpanded.toggle()
            case let id? where id.hasPrefix("folder:"):
                if !collapsedFolders.insert(id).inserted { collapsedFolders.remove(id) }
                update(parent)
            default: return
            }
        }
        @discardableResult
        func setExpanded(row: Int, expanded: Bool) -> Bool {
            guard rows.indices.contains(row), let current = rows[row].expanded else { return false }
            if current != expanded {
                let button = NSButton(); button.identifier = .init(rows[row].id); toggle(button)
            }
            return true
        }
        @objc func open() { if let table { activate(row: table.clickedRow) } }
        func activate(row: Int) {
            guard rows.indices.contains(row) else { return }
            if let expanded = rows[row].expanded { setExpanded(row: row, expanded: !expanded); return }
            guard !parent.isBusy else { return }
            let value = rows[row]
            if value.id.hasPrefix("branch:") { parent.onAction(.checkout, value.target) }
            else if value.id.hasPrefix("remote:") { parent.onAction(.checkoutRemote, value.target) }
            else if value.id.hasPrefix("stash:"), let stash = parent.stashes.first(where: { $0.ref == value.target }) {
                parent.onApplyStash(stash, false)
            }
        }
    }
}
