import AppKit
import SwiftUI
import GitCore
import AuvGitLocalization

extension WorkspaceNativeFilesTable.Coordinator {
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { NativeSelectionRowView() }
        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row), let id = tableColumn?.identifier else { return nil }
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? WorkspaceNativeFilesTable.Cell ?? WorkspaceNativeFilesTable.Cell(frame: .zero)
            cell.identifier = id
            cell.nativeSelection = tableView.isRowSelected(row)
            let value = rows[row]
            cell.icon.isHidden = id.rawValue != "filename"
            cell.label.font = .systemFont(ofSize: id.rawValue == "status" ? 10 : 12)
            cell.foregroundColor = .labelColor
            cell.badgeColor = nil
            switch id.rawValue {
            case "filename":
                cell.label.stringValue = value.name
                let dark = tableView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let scale = tableView.window?.backingScaleFactor ?? 2
                let status = value.file.map { $0.indexStatus + "|" + $0.worktreeStatus } ?? "ignored"
                let key = "\(dark)|\(scale)|\(status)"
                if icons[key] == nil {
                    let renderer = ImageRenderer(content: WorkspaceStatusIcon(file: value.file).frame(width: 24, height: 23).environment(\.colorScheme, dark ? .dark : .light))
                    renderer.scale = scale
                    icons[key] = renderer.nsImage
                }
                cell.normalIcon = icons[key]
                let selectedKey = key + "|selected"
                if icons[selectedKey] == nil {
                    var selectedIcon = WorkspaceStatusIcon(file: value.file)
                    selectedIcon.selected = true
                    let renderer = ImageRenderer(content: selectedIcon.frame(width: 24, height: 23).environment(\.colorScheme, dark ? .dark : .light))
                    renderer.scale = scale; icons[selectedKey] = renderer.nsImage
                }
                cell.selectedIcon = icons[selectedKey]
            case "directory": cell.label.stringValue = value.directory.isEmpty ? "—" : value.directory; cell.foregroundColor = .secondaryLabelColor
            case "status":
                if let file = value.file {
                    let status = WorkspaceFileStatus(file)
                    cell.label.stringValue = status.keys.map { L10n.text($0, table: "Files") }.joined(separator: " · ")
                    cell.foregroundColor = color(status.kind)
                    cell.label.font = .systemFont(ofSize: 10, weight: .medium)
                    cell.badgeColor = cell.foregroundColor
                } else {
                    cell.label.stringValue = L10n.text("Ignored · read-only", table: "CompactWorkspace")
                    cell.foregroundColor = .secondaryLabelColor
                }
            default:
                let code = id.rawValue == "index" ? value.indexKey : value.worktreeKey
                let key = statusKey(code)
                cell.label.stringValue = key.map { L10n.text($0, table: "Files") } ?? code
                cell.foregroundColor = color(key ?? "none")
                if code != " " { cell.label.font = .systemFont(ofSize: 10, weight: .medium); cell.badgeColor = cell.foregroundColor }
            }
            return cell
        }
        func fileToolTip(row: Int, column: NSTableColumn) -> String? {
            guard parent.isEnabled, parent.isReady, !parent.isBusy, rows.indices.contains(row) else { return nil }
            let value = rows[row]
            // Prepared rows may still be visible after Git publishes a newer status.
            guard value.file == toolTipFilesByPath[value.path] else { return nil }
            switch column.identifier.rawValue {
            case "filename": return value.name
            case "directory": return value.path
            case "status":
                guard let file = value.file else { return L10n.text("Ignored · read-only", table: "CompactWorkspace") }
                return WorkspaceFileStatus(file).keys.map { L10n.text($0, table: "Files") }.joined(separator: " · ")
            case "index", "workspace":
                let code = column.identifier.rawValue == "index" ? value.indexKey : value.worktreeKey
                return statusKey(code).map { L10n.text($0, table: "Files") } ?? code
            default: return nil
            }
        }
        func statusKey(_ code: String) -> String? {
            [" ": "none", "?": "untracked", "M": "modified", "A": "added", "D": "deleted", "R": "renamed", "C": "copied", "U": "conflict", "T": "type"][code]
        }
        func color(_ key: String) -> NSColor {
            switch key {
            case "deleted": return .systemRed
            case "untracked": return .systemBlue
            case "added", "stagedStatus": return .systemGreen
            case "conflict", "modified", "renamed", "copied", "type": return .systemOrange
            default: return .secondaryLabelColor
            }
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, parent.isReady, let table else { return }
            parent.selection = paths(table.selectedRowIndexes)
        }
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !updating, table === tableView else { return }
            // AppKit retains earlier columns as secondary sort keys. Each header here
            // owns a single default → ascending → descending → default cycle.
            var descriptors = Array(tableView.sortDescriptors.prefix(1))
            if let next = descriptors.first, let previous = oldDescriptors.first,
               next.key == previous.key, !previous.ascending, next.ascending {
                descriptors = []
            }
            if tableView.sortDescriptors != descriptors {
                updating = true
                tableView.sortDescriptors = descriptors
                updating = false
            }
            let orders: [WorkspaceFilePreparation.Sort] = descriptors.compactMap { descriptor in
                guard let column = Self.columns.first(where: { $0.id == descriptor.key }) else { return nil }
                return .init(column: column.sort, ascending: descriptor.ascending)
            }
            if parent.sortOrder != orders { parent.sortOrder = orders }
        }
        func paths(_ indices: IndexSet) -> Set<String> { Set(indices.compactMap { rows.indices.contains($0) ? rows[$0].path : nil }) }
        func previewURLs() -> [URL] {
            guard parent.isReady, let root = parent.repository?.url, let table else { return [] }
            return table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? root.appendingPathComponent(rows[$0].path) : nil }
        }
        @objc func compare(_ sender: Any?) {
            if let table { activate(row: table.clickedRow) }
        }
        func activate(row: Int) {
            guard parent.isReady, !parent.isBusy, let table, rows.indices.contains(row) else { return }
            let path = rows[row].path
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            parent.selection = [path]
            parent.onCompare([path])
        }
        func columnMenu() -> NSMenu {
            let menu = NSMenu()
            menu.autoenablesItems = false
            for (index, column) in Self.columns.enumerated() {
                let item = NSMenuItem(title: title(column.id), action: #selector(toggleColumn(_:)), keyEquivalent: "")
                item.target = self; item.tag = index
                item.state = parent.visibleColumns.contains(column.id) || column.id == "filename" ? .on : .off
                item.isEnabled = column.id != "filename"
                menu.addItem(item)
            }
            return menu
        }
        @objc func toggleColumn(_ item: NSMenuItem) {
            guard Self.columns.indices.contains(item.tag) else { return }
            let id = Self.columns[item.tag].id
            guard id != "filename" else { return }
            var visible = parent.visibleColumns
            if visible.contains(id) { visible.remove(id) } else { visible.insert(id) }
            parent.onVisibleColumnsChange(visible)
        }
        func menu(at point: NSPoint) -> NSMenu? {
            guard parent.isReady, let table else { return nil }
            let row = table.row(at: point)
            guard rows.indices.contains(row) else { return nil }
            let paths = self.paths(table.selectedRowIndexes.rowsForAction(at: row))
            let readOnly = Set(paths.filter { path in
                pathIndices[path].map { rows[$0].isIgnored } ?? false
            })
            return WorkspaceContextMenu(paths: paths, files: parent.files, repository: parent.repository,
                isBusy: parent.isBusy, generation: generation, recreatableConflicts: parent.recreatableConflicts,
                readOnlyPaths: readOnly).make(target: self, selector: #selector(performMenu(_:)))
        }
        @objc func performMenu(_ item: NSMenuItem) {
            guard item.isEnabled, parent.isReady, !parent.isBusy,
                  let command = item.representedObject as? WorkspaceContextMenu.Command,
                  command.generation == generation else { return }
            parent.onAction(command.action, command.paths)
        }
}
