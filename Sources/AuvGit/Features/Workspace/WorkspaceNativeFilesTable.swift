import AppKit
import SwiftUI
import GitCore
import AuvGitLocalization

/// Arrays sharing a buffer cannot have diverged: the retained copy forces
/// copy-on-write before any mutation elsewhere. Lets table coordinators
/// skip an O(n) equality scan on every SwiftUI body pass.
func sameArrayBuffer<T>(_ lhs: [T], _ rhs: [T]) -> Bool {
    lhs.count == rhs.count
        && (lhs.isEmpty || lhs.withUnsafeBufferPointer { $0.baseAddress } == rhs.withUnsafeBufferPointer { $0.baseAddress })
}

/// Native row reuse avoids SwiftUI building an identity graph for every workspace file.
struct WorkspaceNativeFilesTable: NSViewRepresentable {
    let rows: [WorkspaceFileRow]
    let files: [GitFile]
    let repository: GitRepository?
    @Binding var selection: Set<String>
    let isBusy: Bool
    @Binding var sortOrder: [WorkspaceFilePreparation.Sort]
    var visibleColumns: Set<String> = ["filename", "status", "directory"]
    var onVisibleColumnsChange: (Set<String>) -> Void = { _ in }
    let onAction: (FileAction, Set<String>) -> Void
    let onCompare: (Set<String>) -> Void
    var fileFocus: WorkspaceFileFocus?
    var isReady = true
    var recreatableConflicts: Set<String> = []
    @Environment(\.isEnabled) var isEnabled

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = FileScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.allowHorizontalRubberBand()
        scroll.autohidesScrollers = true
        let table = FileTable()
        table.coordinator = context.coordinator
        table.previewURLs = { [weak coordinator = context.coordinator] in coordinator?.previewURLs() ?? [] }
        table.previewRepositoryURL = { [weak coordinator = context.coordinator] in coordinator?.parent.repository?.url }
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.usesAutomaticRowHeights = false
        table.rowHeight = 28
        table.backgroundColor = AuvGitStyle.canvasColor
        scroll.drawsBackground = false
        table.usesAlternatingRowBackgroundColors = false
        table.intercellSpacing = NSSize(width: 3, height: 0)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.autosaveName = "AuvGit.Workspace.NativeFiles.v1"
        table.autosaveTableColumns = true
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.compare(_:))
        for definition in Coordinator.columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(definition.id))
            column.title = context.coordinator.title(definition.id)
            column.width = definition.width
            column.minWidth = definition.minimum
            column.resizingMask = [.autoresizingMask, .userResizingMask]
            if definition.id == "status" {
                column.width = context.coordinator.statusWidth
                column.resizingMask = .userResizingMask
            }
            column.sortDescriptorPrototype = NSSortDescriptor(key: definition.id, ascending: true)
            table.addTableColumn(column)
        }
        table.headerView?.frame.size.height = 23
        table.headerView?.menu = context.coordinator.columnMenu()
        scroll.documentView = table
        context.coordinator.table = table
        context.coordinator.update(self)
        if let fileFocus { fileFocus.register(scroll, toolbar: false) }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(self)
        if let fileFocus { fileFocus.register(scroll, toolbar: false) }
    }

}
extension WorkspaceNativeFilesTable {
    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        struct Column {
            let id: String
            let sort: WorkspaceFilePreparation.Sort.Column
            let width: CGFloat
            let minimum: CGFloat
        }
        static let columns: [Column] = [
            .init(id: "filename", sort: .name, width: 220, minimum: 120),
            .init(id: "status", sort: .status, width: 150, minimum: 60),
            .init(id: "workspace", sort: .worktree, width: 85, minimum: 65),
            .init(id: "index", sort: .index, width: 85, minimum: 65),
            .init(id: "directory", sort: .directory, width: 180, minimum: 80)
        ]
        var parent: WorkspaceNativeFilesTable
        weak var table: FileTable?
        var rows: [WorkspaceFileRow] = []
        var toolTipFilesByPath: [String: GitFile]
        var pathIndices: [String: Int] = [:]
        var updating = false
        var generation = UUID()
        var mouseGeneration: UUID { generation }
        var icons: [String: NSImage] = [:]
        var statusWidths: [String: CGFloat] = [:]
        var columnLanguage = L10n.language
        init(_ parent: WorkspaceNativeFilesTable) {
            self.parent = parent
            toolTipFilesByPath = Dictionary(parent.files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        }
        var statusWidth: CGFloat {
            let language = L10n.language
            if let width = statusWidths[language.rawValue] { return width }
            let font = NSFont.systemFont(ofSize: 10, weight: .medium)
            let text = { L10n.text($0, table: "Files", language: language) }
            let titles = ["modified", "added", "deleted", "renamed", "copied", "type"].map { text("stagedStatus") + " · " + text($0) }
                + [text("conflict"), text("untracked"), L10n.text("Ignored · read-only", table: "CompactWorkspace", language: language)]
            let width = ceil(titles.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 70) + 32
            statusWidths[language.rawValue] = width
            return width
        }
        func title(_ id: String) -> String {
            switch id {
            case "filename": return L10n.text("name", table: "Files")
            case "status": return designWorkspaceText("Status")
            case "workspace": return L10n.text("workspace", table: "Files")
            case "index": return L10n.text("index", table: "Files")
            default: return L10n.text("directory", table: "Files")
            }
        }
        func update(_ value: WorkspaceNativeFilesTable, restoresPresentation: Bool = false) {
            guard let table else { return }
            let sourceFilesChanged = !sameArrayBuffer(parent.files, value.files) && parent.files != value.files
            // A repository switch retains the previous rows until the new
            // preparation lands; identical rows need no index rebuild or
            // reload, only a new mouse-tracking generation.
            let rowsChanged = !sameArrayBuffer(rows, value.rows) && !rows.elementsEqual(value.rows, by: { $0.path == $1.path && $0.file == $1.file })
            let changed = parent.repository?.url != value.repository?.url || rowsChanged
            let languageChanged = columnLanguage != L10n.language
            columnLanguage = L10n.language
            parent = value
            if sourceFilesChanged {
                toolTipFilesByPath = Dictionary(value.files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            }
            // Inactive projects retain their tables with opacity zero. AppKit's
            // tooltip regions must follow SwiftUI's disabled state explicitly.
            table.fileToolTipsEnabled = value.isEnabled && value.isReady && !value.isBusy
            updating = true
            defer { updating = false }
            if changed { generation = UUID() }
            if rowsChanged {
                rows = value.rows
                pathIndices = Dictionary(rows.enumerated().map { ($0.element.path, $0.offset) }, uniquingKeysWith: { first, _ in first })
            }
            if rowsChanged || restoresPresentation || table.numberOfRows != rows.count {
                table.reloadData()
            }
            for column in table.tableColumns {
                let id = column.identifier.rawValue
                let name = title(id)
                if column.title != name { column.title = name }
                if id == "status", languageChanged, column.width < statusWidth { column.width = statusWidth }
                let hidden = id != "filename" && !value.visibleColumns.contains(id)
                if column.isHidden != hidden { column.isHidden = hidden }
            }
            if table.headerView?.menu == nil { table.headerView?.menu = columnMenu() }
            for item in table.headerView?.menu?.items ?? [] where Self.columns.indices.contains(item.tag) {
                let id = Self.columns[item.tag].id
                let name = title(id)
                let state: NSControl.StateValue = value.visibleColumns.contains(id) || id == "filename" ? .on : .off
                if item.title != name { item.title = name }
                if item.state != state { item.state = state }
            }
            let descriptors = value.sortOrder.compactMap { order -> NSSortDescriptor? in
                guard let column = Self.columns.first(where: { $0.sort == order.column }) else { return nil }
                return NSSortDescriptor(key: column.id, ascending: order.ascending)
            }
            if table.sortDescriptors != descriptors { table.sortDescriptors = descriptors }
            if languageChanged || (sourceFilesChanged && !changed) { table.refreshFileToolTips() }
            // While retained rows from the previous repository are showing,
            // the new selection cannot map onto them; syncing would only
            // deselect everything and redo the work when the rows land.
            if value.isReady || restoresPresentation {
                let indices = IndexSet(value.selection.compactMap { pathIndices[$0] }.sorted())
                // Focus invalidation can reach SwiftUI while AppKit is still tracking the click.
                if (!table.isTrackingMouse || changed), table.selectedRowIndexes != indices { table.selectRowIndexes(indices, byExtendingSelection: false) }
            }
            if restoresPresentation, let scroll = table.enclosingScrollView {
                scroll.tile()
                let clip = scroll.contentView
                clip.scroll(to: clip.constrainBoundsRect(clip.bounds).origin)
                scroll.reflectScrolledClipView(clip)
                table.needsDisplay = true
            }
        }
        func finishMouseTracking(generation expected: UUID) {
            guard let table else { return }
            let selected = paths(table.selectedRowIndexes)
            if generation == expected, parent.isReady, parent.selection != selected { parent.selection = selected }
            update(parent)
        }
    }
}
