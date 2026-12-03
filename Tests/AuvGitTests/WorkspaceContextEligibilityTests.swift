import AppKit
import SwiftUI
import XCTest
import GitCore
@testable import AuvGit

final class WorkspaceContextEligibilityTests: XCTestCase {
    private let files = [GitFile(path: "tracked", indexStatus: " ", worktreeStatus: "M"), GitFile(path: "new", indexStatus: "?", worktreeStatus: "?")]
    func testIgnoreRequiresEveryClickedPathToBeUntrackedAndPresent() {
        XCTAssertTrue(WorkspaceContextEligibility(paths: ["new"], files: files, existing: ["new"]).canIgnore)
        XCTAssertFalse(WorkspaceContextEligibility(paths: ["tracked", "new"], files: files, existing: ["tracked", "new"]).canIgnore)
        XCTAssertFalse(WorkspaceContextEligibility(paths: ["new"], files: files, existing: []).canIgnore)
        XCTAssertFalse(WorkspaceContextEligibility(paths: ["ignored"], files: files, existing: ["ignored"]).canIgnore)
    }
    func testCleanTreeFileHistoryDoesNotRequireChangedStatusRow() {
        let clean = WorkspaceContextEligibility(paths: ["clean"], files: files, existing: ["clean"])
        XCTAssertTrue(clean.canHistory(allowCleanFile: true))
        XCTAssertFalse(clean.canHistory(allowCleanFile: false))
        XCTAssertFalse(WorkspaceContextEligibility(paths: ["new"], files: files, existing: ["new"]).canHistory(allowCleanFile: true))
        XCTAssertFalse(WorkspaceContextEligibility(paths: ["missing"], files: files, existing: []).canHistory(allowCleanFile: true))
        let added = [GitFile(path: "added", indexStatus: "A", worktreeStatus: " ")]
        XCTAssertFalse(WorkspaceContextEligibility(paths: ["added"], files: added, existing: ["added"]).canHistory(allowCleanFile: true))
    }
    func testEmptyOrMixedContextDoesNotBecomeGlobalGitAction() {
        XCTAssertFalse(WorkspaceContextEligibility(paths: [], files: files, existing: []).canGit(.stage))
        XCTAssertFalse(WorkspaceContextEligibility(paths: ["tracked", "ignored"], files: files, existing: ["tracked", "ignored"]).canGit(.stage))
        XCTAssertTrue(WorkspaceContextEligibility(paths: ["new"], files: files, existing: ["new"]).canGit(.stage))
        XCTAssertTrue(WorkspaceContextEligibility(paths: ["new"], files: files, existing: ["new"]).canGit(.discard))
        XCTAssertTrue(WorkspaceContextEligibility(paths: ["tracked", "new"], files: files, existing: ["tracked", "new"]).canGit(.discard))
        XCTAssertFalse(WorkspaceContextEligibility(paths: ["ignored"], files: files, existing: ["ignored"]).canGit(.discard))
    }
}

@MainActor
final class WorkspaceContextMenuTests: XCTestCase {
    func testFlatMenuRetainsTheSelectedPathsWhenAnotherMenuOpens() throws {
        let app = NSApplication.shared
        var staged: [Set<String>] = []
        let files = fixtureFiles()
        func view(repository: String) -> WorkspaceNativeFilesTable {
            WorkspaceNativeFilesTable(rows: files.map { .init(path: $0.path, file: $0) }, files: files,
                repository: GitRepository(url: URL(fileURLWithPath: repository)), selection: .constant(["a", "b"]),
                isBusy: false, sortOrder: .constant([]), onAction: { action, paths in
                    if action == .stage { staged.append(paths) }
                }, onCompare: { _ in })
        }
        let original = view(repository: "/tmp/menu-flat")
        let coordinator = original.makeCoordinator()
        let table = WorkspaceNativeFilesTable.FileTable(frame: NSRect(x: 0, y: 0, width: 400, height: 140))
        table.addTableColumn(NSTableColumn(identifier: .init("filename")))
        table.allowsMultipleSelection = true
        table.dataSource = coordinator; table.delegate = coordinator; coordinator.table = table
        coordinator.update(original)

        try verifyTargeting(app: app, table: table, menu: coordinator.menu, staged: { staged }) {
            coordinator.update(view(repository: "/tmp/menu-flat-second"))
        }
    }

    func testTreeMenuRetainsTheSelectedPathsWhenAnotherMenuOpens() throws {
        let app = NSApplication.shared
        var staged: [Set<String>] = []
        let files = fixtureFiles()
        func view(repository: String) -> WorkspaceTreeTable {
            WorkspaceTreeTable(rows: files.map { .init(path: $0.path, isDirectory: false, depth: 0) },
                expanded: .constant([]), selection: .constant(["a", "b"]),
                repository: GitRepository(url: URL(fileURLWithPath: repository)), files: files, isBusy: false,
                openFile: { _ in }, onAction: { action, paths in
                    if action == .stage { staged.append(paths) }
                })
        }
        let original = view(repository: "/tmp/menu-tree")
        let coordinator = original.makeCoordinator()
        let table = WorkspaceTreeTable.TreeTable(frame: NSRect(x: 0, y: 0, width: 400, height: 140))
        table.addTableColumn(NSTableColumn(identifier: .init("treeName")))
        table.allowsMultipleSelection = true
        table.dataSource = coordinator; table.delegate = coordinator; coordinator.table = table
        coordinator.update(original)

        try verifyTargeting(app: app, table: table, menu: coordinator.menu, staged: { staged }) {
            coordinator.update(view(repository: "/tmp/menu-tree-second"))
        }
    }

    private func fixtureFiles() -> [GitFile] {
        ["a", "b", "c"].map { GitFile(path: $0, indexStatus: " ", worktreeStatus: "M") }
    }

    private func verifyTargeting(app: NSApplication, table: NSTableView, menu: (NSPoint) -> NSMenu?,
                                 staged: () -> [Set<String>], switchRepository: () -> Void) throws {
        func stageItem(at row: Int) throws -> NSMenuItem {
            let menu = try XCTUnwrap(menu(NSPoint(x: 10, y: table.rect(ofRow: row).midY)))
            let item = try XCTUnwrap(menu.item(withTitle: fileContextText("stage")))
            XCTAssertTrue(item.isEnabled)
            return item
        }
        func invoke(_ item: NSMenuItem) throws {
            XCTAssertTrue(app.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }

        XCTAssertEqual(table.selectedRowIndexes, IndexSet([0, 1]))
        let selected = try stageItem(at: 1)
        let separate = try stageItem(at: 2)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet([0, 1]))
        try invoke(selected)
        try invoke(separate)
        XCTAssertEqual(staged(), [["a", "b"], ["c"]])
        switchRepository()
        _ = try stageItem(at: 2)
        try invoke(selected)
        XCTAssertEqual(staged(), [["a", "b"], ["c"]])
    }
}
