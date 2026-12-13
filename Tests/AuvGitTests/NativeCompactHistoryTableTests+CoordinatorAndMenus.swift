import XCTest
import AppKit
import SwiftUI
@testable import AuvGit
import GitCore

/// Coordinator identity, menus and hosting.
extension NativeCompactHistoryTableTests {
    func testCoordinatorUsesCurrentRepositoryForSelectionAndContextActions() {
        var selected: String?
        var performed: String?
        let binding = Binding<String?>(get: { selected }, set: { selected = $0 })
        let coordinator = pane("first", selection: binding).makeCoordinator()
        coordinator.parent = pane("second", selection: binding, action: { _, commit in performed = commit.hash })
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: .init("history")))
        table.dataSource = coordinator
        table.delegate = coordinator
        coordinator.table = table
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        coordinator.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: table))
        XCTAssertEqual(selected, "second")
        let menu = NSMenu()
        coordinator.menuNeedsUpdate(menu)
        let copy = menu.items.first { ($0.representedObject as? NativeCompactHistoryTable.Coordinator.MenuCommand)?.action == .copyHash }
        XCTAssertNotNil(copy)
        if let copy { coordinator.performAction(copy) }
        XCTAssertEqual(performed, "second")
        performed = nil
        coordinator.parent = pane("third", selection: binding, action: { _, commit in performed = commit.hash })
        if let copy { coordinator.performAction(copy) }
        XCTAssertNil(performed, "A menu retained across repository changes cannot target the new repository")
    }

    func testHistoryMenuCopyKeepsCapturedCommitsAndRejectsAnotherRepository() throws {
        _ = NSApplication.shared
        let commits = ["a", "b", "c"].map {
            GitCommit(hash: $0, parents: [], author: "Test", date: .distantPast, subject: "Commit " + $0, body: "", refs: [])
        }
        func view(_ identity: UUID) -> NativeCompactHistoryTable {
            NativeCompactHistoryTable(commits: commits, graph: CommitGraph(commits: commits),
                styles: HistoryGraphStylePlan(commits: commits, remoteBranchNames: []),
                selection: .constant(nil), navigationGeneration: nil, graphWidth: 24, nameWidth: 70, dateWidth: 65,
                showAvatars: false, showNames: true, showRemoteLabels: true, showTagLabels: true,
                isBusy: false, hasMore: false, isLoading: false, onLoadMore: {}, onAction: { _, _ in
                    XCTFail("Batch copy should use the captured selection")
                }, repositoryIdentity: identity)
        }
        let coordinator = view(UUID()).makeCoordinator()
        let board = NSPasteboard.withUniqueName()
        coordinator.pasteboard = board
        let table = NSTableView()
        table.allowsMultipleSelection = true
        table.addTableColumn(NSTableColumn(identifier: .init("history")))
        table.dataSource = coordinator
        coordinator.table = table
        table.reloadData()
        table.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        let menu = NSMenu()
        coordinator.menuNeedsUpdate(menu)
        let copy = try XCTUnwrap(menu.item(withTitle: historyActionText("copyHash")))
        XCTAssertTrue(copy.isEnabled)
        table.selectRowIndexes(IndexSet([1, 2]), byExtendingSelection: false)
        coordinator.performAction(copy)
        XCTAssertEqual(board.string(forType: .string), "a\nb")

        board.clearContents()
        coordinator.parent = view(UUID())
        coordinator.performAction(copy)
        XCTAssertNil(board.string(forType: .string))
    }

    func testBusyMenuDisablesMutationsAndKeepsCopyAvailable() {
        var view = pane("first")
        // Supply the busy state via the memberwise initializer's existing immutable input.
        view = NativeCompactHistoryTable(commits: view.commits, graph: view.graph, styles: view.styles,
            selection: .constant(nil), navigationGeneration: nil, graphWidth: 24, nameWidth: 70, dateWidth: 65,
            showAvatars: false, showNames: true, showRemoteLabels: true, showTagLabels: true,
            isBusy: true, hasMore: false, isLoading: false, onLoadMore: {}, onAction: { _, _ in })
        let coordinator = view.makeCoordinator()
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: .init("history")))
        table.dataSource = coordinator
        coordinator.table = table
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let menu = NSMenu()
        coordinator.menuNeedsUpdate(menu)
        for item in menu.items {
            guard let command = item.representedObject as? NativeCompactHistoryTable.Coordinator.MenuCommand else { continue }
            XCTAssertEqual(item.isEnabled, !command.action.isMutation)
        }
    }

    func testHostedCompactHistoryRetainsTableThroughEmptyRepositoryAndSelectionReload() async throws {
        _ = NSApplication.shared
        var selected: String? = "first"
        let binding = Binding<String?>(get: { selected }, set: { selected = $0 })
        func history(_ hash: String?) -> some View {
            HistoryPane(commits: hash.map { pane($0).commits } ?? [], selection: binding,
                search: .constant(""), isLoading: false, hasMore: false, onLoadMore: {},
                compact: true, showsSearch: false, authorFilter: .constant(""))
                .frame(width: 650, height: 150)
        }
        let host = NSHostingView(rootView: history("first"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 150),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func settle() async throws {
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { table(in: $0) }.first
        }
        try await settle()
        let original = try XCTUnwrap(table(in: host))
        XCTAssertEqual(original.selectedRow, 0)
        XCTAssertEqual((original.view(atColumn: 0, row: 0, makeIfNecessary: true) as? CompactHistoryCell)?.displayedCommitHash, "first")

        selected = nil
        host.rootView = history(nil)
        try await settle()
        XCTAssertTrue(table(in: host) === original)
        XCTAssertEqual(original.numberOfRows, 0)

        selected = "second"
        host.rootView = history("second")
        try await settle()
        XCTAssertTrue(table(in: host) === original)
        XCTAssertEqual(selected, "second")
        XCTAssertEqual(original.selectedRow, 0)
        let cell = try XCTUnwrap(original.view(atColumn: 0, row: 0, makeIfNecessary: true) as? CompactHistoryCell)
        XCTAssertEqual(cell.displayedCommitHash, "second")
        XCTAssertTrue(cell.accessibilityLabel()?.contains("second") == true)

        // Reload populated history too: NSTableView clears its selection during reloadData.
        selected = "third"
        host.rootView = history("third")
        try await settle()
        XCTAssertEqual(selected, "third")
        XCTAssertEqual(original.selectedRow, 0)
        XCTAssertEqual((original.view(atColumn: 0, row: 0, makeIfNecessary: true) as? CompactHistoryCell)?.displayedCommitHash, "third")
    }
}
