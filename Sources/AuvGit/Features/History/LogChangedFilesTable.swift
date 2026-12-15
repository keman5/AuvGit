import AppKit
import SwiftUI
import GitCore
import AuvGitLocalization

/// Keep the table mounted while a commit's asynchronously loaded file list is replaced.
struct LogChangedFilesTable: NSViewRepresentable {
    let files: [GitCommitFile]
    let primary: String?
    @Binding var sortOrder: [KeyPathComparator<GitCommitFile>]
    @Binding var selection: Set<String>
    let source: HistoryFileSource?
    let repositoryURL: URL?
    let shortcut: ShortcutBinding
    let isCurrent: () -> Bool
    let showChanges: (String) -> Void

    enum Column: String, CaseIterable {
        case name, status, path

        var title: String {
            switch self {
            case .name: L10n.text("name", table: "Files")
            case .status: designWorkspaceText("Status")
            case .path: workflowText("File path")
            }
        }

        var keyPath: KeyPath<GitCommitFile, String> & Sendable {
            switch self {
            case .name: \.logFileName
            case .status: \.status
            case .path: \.path
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        let table = FileTable()
        table.coordinator = context.coordinator
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClick(_:))
        table.backgroundColor = .clear
        table.rowHeight = 24
        table.style = .inset
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]
        for kind in Column.allCases {
            let column = NSTableColumn(identifier: .init(kind.rawValue))
            column.title = kind.title
            column.minWidth = kind == .status ? 36 : 70
            column.width = kind == .name ? 150 : kind == .status ? 36 : 190
            if kind == .status { column.maxWidth = 36 }
            column.sortDescriptorPrototype = NSSortDescriptor(key: kind.rawValue, ascending: true)
            table.addTableColumn(column)
        }
        scroll.documentView = table
        context.coordinator.update(self, in: table)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if let table = scroll.documentView as? FileTable { context.coordinator.update(self, in: table) }
    }

    final class FileTable: NSTableView {
        weak var coordinator: Coordinator?

        override func menu(for event: NSEvent) -> NSMenu? {
            coordinator?.menu(for: self, row: row(at: convert(event.locationInWindow, from: nil)))
        }

        override func keyDown(with event: NSEvent) {
            if let coordinator, coordinator.model.shortcut.matches(event), coordinator.openSelection() { return }
            super.keyDown(with: event)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var model: LogChangedFilesTable
        private var updating = false
        private var selectionRequest: UUID?
        private var revision = UUID()
        private var displayedFiles: [GitCommitFile] = []

        init(_ model: LogChangedFilesTable) { self.model = model }

        func update(_ next: LogChangedFilesTable, in table: FileTable) {
            let changed = displayedFiles != next.files
            if changed || model.source != next.source || model.repositoryURL != next.repositoryURL {
                revision = UUID()
                selectionRequest = nil
            }
            model = next
            updating = true
            defer { updating = false }
            if changed {
                displayedFiles = next.files
                table.reloadData()
            }
            table.headerView?.isHidden = next.files.isEmpty
            let target = next.selection
            let indexes = IndexSet(next.files.indices.filter { target.contains(next.files[$0].path) })
            if table.selectedRowIndexes != indexes {
                table.selectRowIndexes(indexes, byExtendingSelection: false)
            }
            for column in table.tableColumns {
                guard let kind = Column(rawValue: column.identifier.rawValue) else { continue }
                if column.title != kind.title { column.title = kind.title }
            }
            let descriptors: [NSSortDescriptor]
            if let sort = next.sortOrder.first, let kind = Column.allCases.first(where: { $0.keyPath == sort.keyPath }) {
                descriptors = [NSSortDescriptor(key: kind.rawValue, ascending: sort.order == .forward)]
            } else {
                descriptors = []
            }
            if table.sortDescriptors != descriptors { table.sortDescriptors = descriptors }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { displayedFiles.count }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = NativeSelectionRowView()
            view.usesSoftSelection = true
            return view
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let kind = Column(rawValue: tableColumn.identifier.rawValue),
                  displayedFiles.indices.contains(row) else { return nil }
            let file = displayedFiles[row]
            let identifier = NSUserInterfaceItemIdentifier("log-" + kind.rawValue)
            let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? WorkspaceNativeFilesTable.Cell
                ?? WorkspaceNativeFilesTable.Cell(frame: .zero)
            cell.identifier = identifier
            cell.icon.isHidden = kind != .name
            switch kind {
            case .name:
                cell.label.stringValue = file.logFileName
                cell.icon.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
                cell.toolTip = file.logFileName
            case .path:
                cell.label.stringValue = file.path
                cell.label.textColor = .secondaryLabelColor
                cell.toolTip = file.logPathHelp
            case .status:
                let code = String(file.status.prefix(1))
                let key = ["M": "modified", "A": "added", "D": "deleted", "R": "renamed", "C": "copied", "T": "type", "U": "conflict"][code]
                let tint: NSColor = code == "D" ? .systemRed : code == "A" ? .systemGreen : .systemOrange
                cell.label.stringValue = code
                cell.label.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
                cell.label.textColor = tint
                cell.badgeColor = tint
                cell.toolTip = key.map { L10n.text($0, table: "Files") } ?? file.status
            }
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? FileTable else { return }
            let ids = paths(at: table.selectedRowIndexes)
            let request = UUID()
            let previousPrimary = model.primary
            selectionRequest = request
            // Loading the next diff can replace these rows. Leave AppKit's
            // selection callback before writing through to SwiftUI.
            DispatchQueue.main.async { [weak self] in
                guard let self, selectionRequest == request, model.isCurrent(), model.primary == previousPrimary else { return }
                selectionRequest = nil
                if model.selection != ids { model.selection = ids }
            }
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !updating, let sort = tableView.sortDescriptors.first,
                  let key = sort.key, let kind = Column(rawValue: key) else { return }
            let order: SortOrder = sort.ascending ? .forward : .reverse
            let proposed = [KeyPathComparator(kind.keyPath, comparator: .localizedStandard, order: order)]
            DispatchQueue.main.async { [weak self] in
                guard let self, model.isCurrent() else { return }
                let next = LogFileSorting.cycle(proposed, after: model.sortOrder)
                if model.sortOrder != next { model.sortOrder = next }
            }
        }

        private func paths(at indexes: IndexSet) -> Set<String> {
            Set(indexes.compactMap { displayedFiles.indices.contains($0) ? displayedFiles[$0].path : nil })
        }

        @discardableResult func openSelection() -> Bool {
            guard let path = HistoryContextTarget.resolve(selected: model.selection, primary: model.primary),
                  model.isCurrent() else { return false }
            model.showChanges(path)
            return true
        }

        @objc func doubleClick(_ table: FileTable) {
            guard displayedFiles.indices.contains(table.clickedRow), model.isCurrent() else { return }
            let selected = paths(at: table.selectedRowIndexes.rowsForAction(at: table.clickedRow))
            if let path = HistoryContextTarget.resolve(selected: selected, primary: model.primary) {
                model.showChanges(path)
            }
        }

        func menu(for table: FileTable, row: Int) -> NSMenu? {
            guard displayedFiles.indices.contains(row) else { return nil }
            let paths = paths(at: table.selectedRowIndexes.rowsForAction(at: row))
            guard let path = HistoryContextTarget.resolve(selected: paths, primary: model.primary) else { return nil }
            let menu = NSMenu()
            menu.autoenablesItems = false
            let currentRevision = revision
            func add(_ title: String, enabled: Bool = true, action: @escaping @MainActor () -> Void) -> NSMenuItem {
                let item = NSMenuItem(title: title, action: #selector(runMenuAction(_:)), keyEquivalent: "")
                item.target = self
                item.isEnabled = enabled
                item.representedObject = { [weak self] in
                    guard let self, revision == currentRevision, model.isCurrent() else { return }
                    action()
                } as @MainActor () -> Void
                menu.addItem(item)
                return item
            }
            let compare = add(interactionText("Show Changes")) { [weak self] in self?.model.showChanges(path) }
            if model.shortcut.isAssigned {
                compare.keyEquivalent = String(model.shortcut.character)
                compare.keyEquivalentModifierMask = model.shortcut.eventModifiers
            }
            if let root = model.repositoryURL {
                let url = root.appendingPathComponent(path)
                let exists = FileManager.default.fileExists(atPath: url.path)
                menu.addItem(.separator())
                _ = add(L10n.text("copyPath", table: "Files")) {
                    let text = paths.sorted().map { root.appendingPathComponent($0).path }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                menu.addItem(.separator())
                _ = add(L10n.text("open", table: "Files"), enabled: exists) { NSWorkspace.shared.open(url) }
                _ = add(L10n.text("reveal", table: "Files"), enabled: exists) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            return menu
        }

        @objc private func runMenuAction(_ item: NSMenuItem) {
            (item.representedObject as? @MainActor () -> Void)?()
        }
    }

}
