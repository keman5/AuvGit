import AppKit
import SwiftUI
import XCTest
import GitCore
import AuvGitLocalization
@testable import AuvGit

@MainActor
final class WorkspaceNativeFilesTableTests: XCTestCase {
    func testReturningFromComparisonRestoresDiscardedNativeRowsWithoutGitChanges() throws {
        _ = NSApplication.shared
        let parent = WorkspaceNativeFilesTable(rows: ["a.swift", "b.swift"].map { WorkspaceFileRow(path: $0, file: nil) },
            files: [], repository: nil, selection: .constant(["b.swift"]), isBusy: false,
            sortOrder: .constant([]), onAction: { _, _ in }, onCompare: { _ in })
        let coordinator = parent.makeCoordinator()
        let table = WorkspaceNativeFilesTable.FileTable()
        table.coordinator = coordinator
        table.addTableColumn(NSTableColumn(identifier: .init("filename")))
        table.dataSource = coordinator; table.delegate = coordinator
        coordinator.table = table; coordinator.update(parent)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 250))
        scroll.documentView = table
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = scroll
        defer { window.close() }
        // Model AppKit discarding its cached row count while the hosting tree
        // and coordinator still retain the same prepared file snapshot.
        table.dataSource = nil; table.reloadData()
        XCTAssertEqual(table.numberOfRows, 0)
        table.dataSource = coordinator
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertEqual(table.numberOfRows, 2)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 1))
        XCTAssertGreaterThanOrEqual(table.frame.height, table.rect(ofRow: 1).maxY)
        XCTAssertFalse(window.isVisible)
    }

    func testRecreatedTableLoadsUnchangedSnapshotAndRestoresSelection() {
        let parent = WorkspaceNativeFilesTable(rows: ["a.swift", "b.swift"].map { WorkspaceFileRow(path: $0, file: nil) },
            files: [], repository: nil, selection: .constant(["b.swift"]), isBusy: false,
            sortOrder: .constant([]), onAction: { _, _ in }, onCompare: { _ in })
        let coordinator = parent.makeCoordinator()
        func table() -> WorkspaceNativeFilesTable.FileTable {
            let table = WorkspaceNativeFilesTable.FileTable()
            table.addTableColumn(NSTableColumn(identifier: .init("filename")))
            table.dataSource = coordinator; table.delegate = coordinator
            return table
        }
        let original = table()
        coordinator.table = original; coordinator.update(parent)
        XCTAssertEqual(original.numberOfRows, 2)
        let replacement = table()
        coordinator.table = replacement; coordinator.update(parent)
        XCTAssertEqual(replacement.numberOfRows, 2)
        XCTAssertEqual(replacement.selectedRowIndexes, IndexSet(integer: 1))
    }

    func testFileNameTooltipOmitsDirectoriesAndPathTooltipIsRepositoryRelative() throws {
        let root = URL(fileURLWithPath: "/tmp/Tooltip Repository")
        let path = "Deep Folder/完整的文件名.swift"
        let parent = WorkspaceNativeFilesTable(rows: [.init(path: path, file: nil)], files: [], repository: GitRepository(url: root),
            selection: .constant([]), isBusy: false, sortOrder: .constant([]), onAction: { _, _ in }, onCompare: { _ in })
        let coordinator = parent.makeCoordinator()
        let table = WorkspaceNativeFilesTable.FileTable()
        table.coordinator = coordinator
        coordinator.table = table; coordinator.update(parent)
        for id in ["filename", "directory"] {
            let column = NSTableColumn(identifier: .init(id))
            let cell = try XCTUnwrap(coordinator.tableView(table, viewFor: column, row: 0) as? WorkspaceNativeFilesTable.Cell)
            XCTAssertEqual(table.fileToolTip(row: 0, column: column), id == "filename" ? "完整的文件名.swift" : path)
            XCTAssertNil(cell.toolTip)
            XCTAssertNil(cell.label.toolTip)
            XCTAssertFalse(cell.label.allowsExpansionToolTips)
        }
    }

    func testStationaryFileTooltipCannotSurviveClearedRowsOrRepositorySwitch() throws {
        _ = NSApplication.shared
        func parent(_ path: String, _ names: [String]) -> WorkspaceNativeFilesTable {
            WorkspaceNativeFilesTable(rows: names.map { .init(path: $0, file: nil) }, files: [],
                repository: GitRepository(url: URL(fileURLWithPath: path)), selection: .constant([]), isBusy: false,
                sortOrder: .constant([]), onAction: { _, _ in }, onCompare: { _ in })
        }
        let original = parent("/tmp/tooltip-original", ["src/committed.swift", "src/another.swift"])
        let coordinator = original.makeCoordinator()
        let table = WorkspaceNativeFilesTable.FileTable()
        table.coordinator = coordinator
        let column = NSTableColumn(identifier: .init("filename")); column.width = 400
        table.addTableColumn(column)
        let directory = NSTableColumn(identifier: .init("directory")); directory.width = 100
        table.addTableColumn(directory)
        table.dataSource = coordinator; table.delegate = coordinator; coordinator.table = table
        coordinator.update(original)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 240)); scroll.documentView = table
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = scroll
        defer { window.close() }
        scroll.layoutSubtreeIfNeeded(); table.updateTrackingAreas()
        let point = NSPoint(x: 20, y: table.rect(ofRow: 0).midY)
        let originalTag = try XCTUnwrap(table.fileToolTipTags.first)
        let originalOwner = try XCTUnwrap(table.fileToolTipOwner)
        XCTAssertEqual(table.fileToolTipTags.count, 4, "Each visible cell needs its own region so moving between files changes the hint")
        XCTAssertEqual(table.view(table, stringForToolTip: originalTag, point: point, userData: nil), "committed.swift")
        XCTAssertEqual(table.fileToolTip(at: NSPoint(x: 20, y: table.rect(ofRow: 1).midY)), "another.swift")
        XCTAssertEqual(table.fileToolTip(at: NSPoint(x: table.rect(ofColumn: 1).midX, y: point.y)), "src/committed.swift")

        // Keep the mouse coordinates unchanged while the commit removes all rows.
        coordinator.update(parent("/tmp/tooltip-original", []))
        XCTAssertTrue(table.fileToolTipTags.isEmpty)
        XCTAssertNil(table.fileToolTip(at: point))
        XCTAssertEqual(table.view(table, stringForToolTip: originalTag, point: point, userData: nil), "")

        coordinator.update(parent("/tmp/tooltip-next", ["current.swift"]))
        table.updateTrackingAreas()
        let nextTag = try XCTUnwrap(table.fileToolTipTags.first)
        XCTAssertFalse(try XCTUnwrap(table.fileToolTipOwner) === originalOwner)
        XCTAssertEqual(originalOwner.view(table, stringForToolTip: nextTag, point: point, userData: nil), "")
        XCTAssertEqual(table.view(table, stringForToolTip: nextTag, point: point, userData: nil), "current.swift")
        XCTAssertNil(table.fileToolTip(at: NSPoint(x: 20, y: table.rect(ofRow: 0).maxY + 30)))
        XCTAssertFalse(window.isVisible)
    }

    func testHeaderSortCyclesToDefaultAndDropsPreviousColumnsWithoutChangingSelection() {
        let state = State()
        state.selection = ["b"]
        let parent = WorkspaceNativeFilesTable(rows: ["a", "b"].map { WorkspaceFileRow(path: $0, file: nil) }, files: [], repository: nil,
            selection: Binding(get: { state.selection }, set: { state.selection = $0 }), isBusy: false,
            sortOrder: Binding(get: { state.sort }, set: { state.sort = $0 }), onAction: { _, _ in }, onCompare: { _ in })
        let coordinator = parent.makeCoordinator()
        let table = WorkspaceNativeFilesTable.FileTable()
        table.addTableColumn(NSTableColumn(identifier: .init("filename")))
        table.dataSource = coordinator; table.delegate = coordinator; coordinator.table = table
        coordinator.update(parent)
        for _ in 0..<2 {
            table.sortDescriptors = [NSSortDescriptor(key: "filename", ascending: true)]
            XCTAssertEqual(state.sort, [.init(column: .name, ascending: true)])
            table.sortDescriptors = [NSSortDescriptor(key: "filename", ascending: false)]
            XCTAssertEqual(state.sort, [.init(column: .name, ascending: false)])
            table.sortDescriptors = [NSSortDescriptor(key: "filename", ascending: true)]
            XCTAssertEqual(state.sort, [])
            XCTAssertEqual(table.sortDescriptors, [])
        }
        table.sortDescriptors = [NSSortDescriptor(key: "filename", ascending: true)]
        table.sortDescriptors = [NSSortDescriptor(key: "status", ascending: true), NSSortDescriptor(key: "filename", ascending: true)]
        XCTAssertEqual(state.sort, [.init(column: .status, ascending: true)])
        XCTAssertEqual(table.sortDescriptors.count, 1)
        table.sortDescriptors = []
        XCTAssertEqual(state.sort, [])
        XCTAssertEqual(state.selection, ["b"])
    }

    func testDoubleClickCollapsesMultiSelectionBeforeRunningDefaultAction() {
        let state = State()
        state.selection = ["a", "b"]
        let rows = ["a", "b", "c"].map { WorkspaceFileRow(path: $0, file: nil) }
        var actions: [Set<String>] = []
        var parent = WorkspaceNativeFilesTable(rows: rows, files: [], repository: nil,
            selection: Binding(get: { state.selection }, set: { state.selection = $0 }), isBusy: false,
            sortOrder: .constant([]), onAction: { _, _ in }, onCompare: { paths in
                XCTAssertEqual(state.selection, paths)
                actions.append(paths)
            })
        let coordinator = parent.makeCoordinator()
        let table = WorkspaceNativeFilesTable.FileTable()
        table.addTableColumn(NSTableColumn(identifier: .init("filename")))
        table.allowsMultipleSelection = true
        table.dataSource = coordinator; table.delegate = coordinator; coordinator.table = table
        coordinator.update(parent)
        coordinator.activate(row: 1)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 1))
        XCTAssertEqual(actions, [["b"]])
        coordinator.activate(row: 2)
        XCTAssertEqual(state.selection, ["c"])
        XCTAssertEqual(actions, [["b"], ["c"]])
        coordinator.activate(row: -1)
        parent.isReady = false; coordinator.update(parent)
        coordinator.activate(row: 0)
        XCTAssertEqual(actions.count, 2)
        XCTAssertEqual(state.selection, ["c"])
    }

    func testNativeSelectionImmediatelyUpdatesExistingAndReusedCells() {
        let row = NativeSelectionRowView()
        let cell = WorkspaceNativeFilesTable.Cell(frame: NSRect(x: 0, y: 0, width: 80, height: 22))
        let normal = NSImage(size: NSSize(width: 16, height: 16))
        let selected = NSImage(size: NSSize(width: 16, height: 16))
        cell.normalIcon = normal; cell.selectedIcon = selected
        cell.foregroundColor = .systemOrange; cell.badgeColor = .systemOrange
        row.addSubview(cell)
        row.isSelected = true
        XCTAssertEqual(cell.label.textColor, .white)
        XCTAssertTrue(cell.icon.image === selected)
        cell.backgroundStyle = .normal
        XCTAssertEqual(cell.label.textColor, .white, "The custom blue selection must keep a contrasting foreground")
        cell.backgroundStyle = .emphasized
        let tree = WorkspaceTreeTable.Cell(frame: NSRect(x: 0, y: 0, width: 80, height: 22))
        tree.normalIcon = normal; tree.selectedIcon = selected
        row.addSubview(tree)
        XCTAssertEqual(tree.label.textColor, .white)
        XCTAssertTrue(tree.icon.image === selected)
        row.isSelected = false
        XCTAssertEqual(cell.label.textColor, .systemOrange)
        XCTAssertTrue(cell.icon.image === normal)
        XCTAssertEqual(tree.label.textColor, .labelColor)
        XCTAssertTrue(tree.icon.image === normal)
    }

    func testTextAndIconsShareRowCenterForDifferentFontSizes() {
        let cell = WorkspaceNativeFilesTable.Cell(frame: NSRect(x: 0, y: 0, width: 180, height: 23))
        for size: CGFloat in [10, 12] {
            cell.label.font = .systemFont(ofSize: size)
            cell.label.stringValue = "修改 · 新增"
            cell.needsLayout = true
            cell.layoutSubtreeIfNeeded()
            XCTAssertEqual(cell.label.frame.midY, cell.bounds.midY, accuracy: 0.01)
            XCTAssertEqual(cell.icon.frame.midY, cell.bounds.midY, accuracy: 0.01)
            XCTAssertGreaterThanOrEqual(cell.label.frame.height, cell.label.cell!.cellSize.height)
        }
    }

    final class State: ObservableObject {
        @Published var selection: Set<String> = []
        @Published var sort: [WorkspaceFilePreparation.Sort] = []
        @Published var rows: [WorkspaceFileRow] = []
    }

    struct Fixture: View {
        @ObservedObject var state: State
        var body: some View {
            WorkspaceNativeFilesTable(rows: state.rows, files: [], repository: nil, selection: $state.selection, isBusy: false, sortOrder: $state.sort, onAction: { _, _ in }, onCompare: { _ in })
        }
    }

    func table(in view: NSView) -> NSTableView? {
        if let value = view as? NSTableView { return value }
        for child in view.subviews { if let found = table(in: child) { return found } }
        return nil
    }
}
