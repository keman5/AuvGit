import XCTest
import AppKit
import SwiftUI
import GitCore
@testable import AuvGit

@MainActor
final class NativeBranchTableTests: XCTestCase {
    func testDoubleClickRemoteChecksOutLocalBranchAndBusyStateBlocksIt() throws {
        var actions: [String] = []
        let view = pane(action: { action, target in actions.append("\(action):\(target)") })
        let coordinator = view.makeCoordinator(); coordinator.update(view)
        let remote = try XCTUnwrap(coordinator.rows.firstIndex { $0.id == "remote:origin/main" })
        coordinator.activate(row: remote)
        XCTAssertEqual(actions, ["checkoutRemote:origin/main"])
        coordinator.update(pane(busy: true, action: view.onAction))
        coordinator.activate(row: remote)
        XCTAssertEqual(actions.count, 1)
    }

    func testConfiguredRemoteWithoutTrackingRefsStillOffersFetch() throws {
        var actions: [String] = []
        var view = pane(action: { action, target in actions.append("\(action):\(target)") })
        view = NativeBranchTable(branches: view.branches.filter { !$0.isRemote }, remoteNames: ["origin", "upstream"],
            stashes: [], repositoryPath: view.repositoryPath, currentBranch: view.currentBranch, isBusy: false,
            localExpanded: .constant(false), stashesExpanded: .constant(true), selection: .constant(nil),
            onAction: view.onAction, onRenameStash: { _ in }, onShortcut: { _ in false })
        let coordinator = view.makeCoordinator(); coordinator.update(view)
        XCTAssertEqual(coordinator.rows.compactMap(\.remoteRoot), ["origin", "upstream"])
        XCTAssertFalse(coordinator.rows.contains { $0.id.hasPrefix("remote:") })
        let index = try XCTUnwrap(coordinator.rows.firstIndex { $0.remoteRoot == "origin" })
        let fetch = try XCTUnwrap(coordinator.menu(row: index)?.items.first {
            ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .fetchRemoteBranches
        })
        XCTAssertTrue(fetch.isEnabled)
        coordinator.performMenuAction(fetch)
        XCTAssertEqual(actions, ["fetchRemoteBranches:origin"])
        view.remoteNames = ["upstream"]
        coordinator.update(view)
        XCTAssertEqual(coordinator.rows.compactMap(\.remoteRoot), ["upstream"])
        coordinator.performMenuAction(fetch)
        XCTAssertEqual(actions.count, 1, "A removed remote cannot be fetched through a stale menu")
    }

    func testConfiguredRemoteAndTrackingRefsShareOneRoot() {
        var view = pane()
        view.remoteNames = ["origin", "upstream", "origin"]
        XCTAssertEqual(view.rows.compactMap(\.remoteRoot), ["origin", "upstream"])
        XCTAssertTrue(view.rows.contains { $0.id == "remote:origin/main" })
        let coordinator = view.makeCoordinator(); coordinator.update(view)
        view.remoteNames.append("backup")
        coordinator.update(view)
        XCTAssertEqual(coordinator.rows.compactMap(\.remoteRoot), ["backup", "origin", "upstream"])
    }

    func testRemoteRootFetchesAllBranchesAndRejectsBusyOrRetargetedActions() throws {
        var actions: [String] = []
        let view = pane(action: { action, target in actions.append("\(action):\(target)") })
        let coordinator = view.makeCoordinator(); coordinator.update(view)
        let index = try XCTUnwrap(coordinator.rows.firstIndex { $0.id == "folder:remote:origin" })
        let menu = try XCTUnwrap(coordinator.menu(row: index))
        let item = try XCTUnwrap(menu.items.first {
            ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .fetchRemoteBranches
        })
        XCTAssertTrue(item.isEnabled)
        coordinator.performMenuAction(item)
        XCTAssertEqual(actions, ["fetchRemoteBranches:origin"])
        coordinator.parent = pane(busy: true, action: view.onAction)
        coordinator.performMenuAction(item)
        XCTAssertEqual(actions.count, 1)
        XCTAssertFalse(try XCTUnwrap(coordinator.menu(row: index)?.items.first).isEnabled)
        coordinator.parent = pane(path: "/other", action: view.onAction)
        coordinator.performMenuAction(item)
        XCTAssertEqual(actions.count, 1)
    }

    func testRemoteRootPullUsesSelectedRemoteAndRevalidatesTracking() throws {
        var actions: [String] = []
        let base = pane()
        func view(upstream: String?, busy: Bool = false) -> NativeBranchTable {
            NativeBranchTable(branches: [
                GitBranch(name: "main", isCurrent: true, isRemote: false, upstream: upstream),
                GitBranch(name: "origin/main", isCurrent: false, isRemote: true),
                GitBranch(name: "upstream/main", isCurrent: false, isRemote: true)
            ], stashes: [], repositoryPath: base.repositoryPath, currentBranch: "main", isBusy: busy,
                localExpanded: .constant(true), stashesExpanded: .constant(true), selection: .constant(nil),
                onAction: { action, remote in actions.append("\(action):\(remote)") }, onRenameStash: { _ in }, onShortcut: { _ in false })
        }
        let coordinator = view(upstream: "origin/main").makeCoordinator()
        coordinator.update(view(upstream: "origin/main"))
        func item(_ action: SidebarAction, remote: String) throws -> NSMenuItem {
            let row = try XCTUnwrap(coordinator.rows.firstIndex { $0.remoteRoot == remote })
            return try XCTUnwrap(coordinator.menu(row: row)?.items.first {
                ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == action
            })
        }
        let pull = try item(.pullRemote, remote: "origin")
        XCTAssertTrue(pull.isEnabled)
        XCTAssertFalse(try item(.pullRemote, remote: "upstream").isEnabled)
        coordinator.performMenuAction(pull)
        XCTAssertEqual(actions, ["pullRemote:origin"])
        coordinator.update(view(upstream: "refs/remotes/origin/main"))
        XCTAssertTrue(try item(.pullRemote, remote: "origin").isEnabled)
        coordinator.update(view(upstream: "origin-other/main"))
        XCTAssertFalse(try item(.pullRemote, remote: "origin").isEnabled)
        coordinator.update(view(upstream: "upstream/main"))
        coordinator.performMenuAction(pull)
        XCTAssertEqual(actions.count, 1, "A menu cannot pull after tracking changes")
        XCTAssertTrue(try item(.pullRemote, remote: "upstream").isEnabled)
        coordinator.update(view(upstream: nil))
        XCTAssertFalse(try item(.pullRemote, remote: "origin").isEnabled)
        coordinator.update(view(upstream: "origin/main", busy: true))
        XCTAssertFalse(try item(.pullRemote, remote: "origin").isEnabled)
        let copy = try item(.copy, remote: "origin")
        XCTAssertTrue(copy.isEnabled)
        coordinator.performMenuAction(copy)
        XCTAssertEqual(actions.last, "copy:origin")
    }

    func testDropCapturesAllSelectedStashesAndRejectsRetargetedMenus() throws {
        let stashes = (0..<3).map { GitStash(ref: "stash@{\($0)}", subject: "Saved \($0)", hash: "hash\($0)") }
        var received: [[GitStash]] = []
        let base = pane()
        let view = NativeBranchTable(branches: base.branches, stashes: stashes, repositoryPath: base.repositoryPath,
            currentBranch: base.currentBranch, isBusy: false, localExpanded: .constant(true),
            stashesExpanded: .constant(true), selection: .constant(nil), onAction: { _, _ in XCTFail("Drop must use the captured selection") },
            onRenameStash: { _ in }, onShortcut: { _ in false }, onDropStashes: { received.append($0) })
        let coordinator = view.makeCoordinator()
        let table = NSTableView()
        table.allowsMultipleSelection = true
        table.addTableColumn(NSTableColumn(identifier: .init("branch")))
        table.dataSource = coordinator; coordinator.table = table; coordinator.update(view)
        let indices = coordinator.rows.indices.filter { coordinator.rows[$0].id.hasPrefix("stash:") }
        table.selectRowIndexes(IndexSet([indices[0], indices[2]]), byExtendingSelection: false)
        func drop(_ row: Int) throws -> NSMenuItem {
            try XCTUnwrap(coordinator.menu(row: row)?.items.first {
                ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .stashDrop
            })
        }
        let batch = try drop(indices[0])
        XCTAssertTrue(batch.title.contains("2"))
        table.selectRowIndexes(IndexSet(integer: indices[1]), byExtendingSelection: false)
        coordinator.performMenuAction(batch)
        XCTAssertEqual(received, [[stashes[0], stashes[2]]], "Menu captures the confirmed targets, not a later selection")
        let single = try drop(indices[0])
        coordinator.performMenuAction(single)
        XCTAssertEqual(received.last, [stashes[0]], "Right-click outside selection targets only the clicked stash")
        coordinator.parent = NativeBranchTable(branches: base.branches,
            stashes: [GitStash(ref: stashes[0].ref, subject: "Replacement", hash: "new")], repositoryPath: base.repositoryPath,
            currentBranch: base.currentBranch, isBusy: false, localExpanded: .constant(true), stashesExpanded: .constant(true),
            selection: .constant(nil), onAction: { _, _ in }, onRenameStash: { _ in }, onShortcut: { _ in false },
            onDropStashes: { received.append($0) })
        coordinator.performMenuAction(batch)
        XCTAssertEqual(received.count, 2)
    }

    func testBranchMenuCopyKeepsCapturedNamesAndRejectsAnotherRepository() throws {
        let app = NSApplication.shared
        let view = pane()
        let coordinator = view.makeCoordinator()
        let board = NSPasteboard.withUniqueName()
        coordinator.pasteboard = board
        let table = NSTableView()
        table.allowsMultipleSelection = true
        table.addTableColumn(NSTableColumn(identifier: .init("branch")))
        table.dataSource = coordinator
        coordinator.table = table
        coordinator.update(view)
        let branch = try XCTUnwrap(coordinator.rows.firstIndex { $0.id == "branch:main" })
        let stash = try XCTUnwrap(coordinator.rows.firstIndex { $0.id.hasPrefix("stash:") })
        let expected = [branch, stash].sorted().map { index in
            index == branch ? "main" : coordinator.rows[index].title
        }.joined(separator: "\n")
        table.selectRowIndexes(IndexSet([branch, stash]), byExtendingSelection: false)
        let menu = try XCTUnwrap(coordinator.menu(row: branch))
        let copy = try XCTUnwrap(menu.item(withTitle: interactionText("Copy Name")))
        let action = try XCTUnwrap(copy.action)
        table.selectRowIndexes(IndexSet(integer: branch), byExtendingSelection: false)
        XCTAssertTrue(app.sendAction(action, to: copy.target, from: copy))
        XCTAssertEqual(board.string(forType: .string), expected)

        board.clearContents()
        coordinator.update(pane(path: "/another"))
        table.selectRowIndexes(IndexSet([branch, stash]), byExtendingSelection: false)
        XCTAssertTrue(app.sendAction(action, to: copy.target, from: copy))
        XCTAssertNil(board.string(forType: .string))
    }

    func pane(path: String = "/first", busy: Bool = false, action: @escaping (SidebarAction, String) -> Void = { _, _ in }) -> NativeBranchTable {
        NativeBranchTable(branches: [GitBranch(name: "main", isCurrent: true, isRemote: false), GitBranch(name: "origin/main", isCurrent: false, isRemote: true)],
            stashes: [GitStash(ref: "stash@{0}", subject: "Saved work")], repositoryPath: path, currentBranch: "main", isBusy: busy,
            localExpanded: .constant(true), stashesExpanded: .constant(true),
            selection: .constant(nil), onAction: action, onRenameStash: { _ in }, onShortcut: { _ in false })
    }
}
