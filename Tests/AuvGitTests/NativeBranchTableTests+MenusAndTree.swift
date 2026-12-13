import XCTest
import AppKit
import SwiftUI
import GitCore
@testable import AuvGit

/// Menus, tree structure and busy state.
extension NativeBranchTableTests {
    func testCollapsedGroupsKeepHeadersAndStableSelectionTags() {
        var view = pane()
        XCTAssertEqual(view.rows.map(\.id), ["group:local", "branch:main", "folder:remote:origin", "remote:origin/main", "group:stash", "stash:stash@{0}"])
        var expanded = true
        view = NativeBranchTable(branches: view.branches, stashes: view.stashes, repositoryPath: view.repositoryPath,
            currentBranch: view.currentBranch, isBusy: false, localExpanded: Binding(get: { expanded }, set: { expanded = $0 }),
            stashesExpanded: .constant(false), selection: .constant(nil),
            onAction: { _, _ in }, onRenameStash: { _ in }, onShortcut: { _ in false })
        let coordinator = view.makeCoordinator()
        let button = NSButton(); button.identifier = .init("group:local")
        coordinator.toggle(button)
        XCTAssertFalse(expanded)
        let remote = NSButton(); remote.identifier = .init("folder:remote:origin")
        coordinator.toggle(remote)
        XCTAssertEqual(coordinator.rows.map(\.id), ["group:local", "folder:remote:origin", "group:stash"])
        let cell = NativeBranchTable.Cell(frame: .zero)
        cell.configure(view.rows[0], coordinator: coordinator)
        XCTAssertEqual(cell.disclosure.accessibilityValue() as? String, sidebarRefinementText("Collapsed"))
        XCTAssertEqual(cell.disclosure.accessibilityLabel(), interactionText("Local Branches"))
    }

    func testCurrentBranchAndBusyMenuRetainCorrectPermissions() throws {
        let coordinator = pane().makeCoordinator(); coordinator.rows = coordinator.parent.rows
        let menu = try XCTUnwrap(coordinator.menu(row: 1))
        XCTAssertFalse(menu.items.contains { ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .history })
        XCTAssertFalse(try XCTUnwrap(menu.items.first { ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .delete }).isEnabled)
        coordinator.parent = pane(busy: true)
        let busy = try XCTUnwrap(coordinator.menu(row: 1))
        for item in busy.items where !item.isSeparatorItem {
            XCTAssertEqual(item.isEnabled, (item.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .copy)
        }
    }

    func testMenusFollowTrackingCurrentAndWorktreeStateAtExecution() throws {
        var actions: [SidebarAction] = []
        var view = pane(action: { action, _ in actions.append(action) })
        view = NativeBranchTable(branches: [
            GitBranch(name: "main", isCurrent: true, isRemote: false, upstream: "origin/main"),
            GitBranch(name: "topic", isCurrent: false, isRemote: false, worktreePath: "/other"),
            GitBranch(name: "origin/main", isCurrent: false, isRemote: true)
        ], stashes: [], repositoryPath: "/first", currentBranch: "main", isBusy: false,
            localExpanded: .constant(true), stashesExpanded: .constant(true), selection: .constant(nil),
            onAction: view.onAction, onRenameStash: { _ in }, onShortcut: { _ in false })
        let coordinator = view.makeCoordinator(); coordinator.update(view)
        func item(_ action: SidebarAction, id: String) throws -> NSMenuItem? {
            let row = try XCTUnwrap(coordinator.rows.firstIndex { $0.id == id })
            return coordinator.menu(row: row)?.items.first { ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == action }
        }
        XCTAssertFalse(try XCTUnwrap(item(.checkout, id: "branch:main")).isEnabled)
        XCTAssertTrue(try XCTUnwrap(item(.delete, id: "branch:topic")).isEnabled)
        XCTAssertTrue(try XCTUnwrap(item(.checkout, id: "branch:topic")).isEnabled, "A linked worktree can be opened")
        XCTAssertNil(try item(.stopTracking, id: "branch:topic"))
        XCTAssertTrue(try XCTUnwrap(item(.deleteRemote, id: "remote:origin/main")).isEnabled)
        let staleTracking = try XCTUnwrap(item(.stopTracking, id: "branch:main"))
        coordinator.parent = pane(action: view.onAction)
        coordinator.performMenuAction(staleTracking)
        XCTAssertTrue(actions.isEmpty)
        coordinator.update(coordinator.parent)
        XCTAssertNil(try item(.stopTracking, id: "branch:main"))
        XCTAssertNil(try item(.stopTracking, id: "remote:origin/main"))
    }

    func testBranchScrollerReservesSpaceForStatusMarkers() throws {
        var view = pane()
        view = NativeBranchTable(branches: (0..<80).map { GitBranch(name: "branch\($0)", isCurrent: $0 == 0, isRemote: false, upstream: "origin/branch\($0)") },
            stashes: [], repositoryPath: "/first", currentBranch: "branch0", isBusy: false,
            localExpanded: .constant(true), stashesExpanded: .constant(true), selection: .constant(nil),
            onAction: { _, _ in }, onRenameStash: { _ in }, onShortcut: { _ in false })
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 250, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> NativeBranchTable.Table? {
            if let table = view as? NativeBranchTable.Table { return table }
            return view.subviews.lazy.compactMap { find($0) }.first
        }
        let table = try XCTUnwrap(find(host)), scroll = try XCTUnwrap(table.enclosingScrollView)
        scroll.tile(); table.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.scrollerStyle, .legacy)
        XCTAssertFalse(try XCTUnwrap(scroll.verticalScroller).isHidden)
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? NativeBranchTable.Cell)
        cell.layoutSubtreeIfNeeded()
        let check = cell.convert(cell.check.frame, to: scroll)
        XCTAssertLessThanOrEqual(check.maxX, try XCTUnwrap(scroll.verticalScroller).frame.minX)
    }

    func testOldContextMenuCannotActOnNewRepositoryAndRemoteCheckoutUsesBranchName() throws {
        var actions: [String] = []
        let coordinator = pane(action: { _, target in actions.append(target) }).makeCoordinator()
        coordinator.rows = coordinator.parent.rows
        let menu = try XCTUnwrap(coordinator.menu(row: 3))
        XCTAssertFalse(menu.items.contains { ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .history })
        let merge = try XCTUnwrap(menu.items.first { ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .merge })
        coordinator.performMenuAction(merge)
        XCTAssertEqual(actions, ["refs/remotes/origin/main"])
        coordinator.parent = pane(path: "/second", action: { _, target in actions.append(target) })
        coordinator.performMenuAction(merge)
        XCTAssertEqual(actions.count, 1)
        coordinator.activate(row: 3)
        XCTAssertEqual(actions.last, "origin/main")
        let firstRepository = GitRepository(url: URL(fileURLWithPath: "/second"))
        let replacement = GitRepository(url: URL(fileURLWithPath: "/second"))
        coordinator.parent.repositoryIdentity = ObjectIdentifier(firstRepository)
        let samePathMenu = try XCTUnwrap(coordinator.menu(row: 3))
        let staleMerge = try XCTUnwrap(samePathMenu.items.first { ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .merge })
        coordinator.parent.repositoryIdentity = ObjectIdentifier(replacement)
        let count = actions.count
        coordinator.performMenuAction(staleMerge)
        XCTAssertEqual(actions.count, count)
    }

    func testSelectionUpdatesUseCurrentRowsAndHeadersCannotBeSelected() {
        var selection: String?
        let value = pane()
        let view = NativeBranchTable(branches: value.branches, stashes: value.stashes, repositoryPath: value.repositoryPath,
            currentBranch: value.currentBranch, isBusy: false, localExpanded: .constant(true),
            stashesExpanded: .constant(true), selection: Binding(get: { selection }, set: { selection = $0 }),
            onAction: { _, _ in }, onRenameStash: { _ in }, onShortcut: { _ in false })
        let coordinator = view.makeCoordinator()
        let table = NativeBranchTable.Table(); table.addTableColumn(NSTableColumn(identifier: .init("branch")))
        table.dataSource = coordinator; table.delegate = coordinator; coordinator.table = table; coordinator.update(view)
        XCTAssertFalse(coordinator.tableView(table, shouldSelectRow: 0))
        table.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
        coordinator.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: table))
        XCTAssertEqual(selection, "remote:origin/main")
    }

    func testNestedBranchesKeepFullTargetsAndFoldersOnlyExpand() throws {
        var actions: [String] = []
        let value = pane(action: { _, target in actions.append(target) })
        let branches = [GitBranch(name: "feature/foo", isCurrent: true, isRemote: false),
            GitBranch(name: "feature/team/bar", isCurrent: false, isRemote: false),
            GitBranch(name: "origin/foo/bar", isCurrent: false, isRemote: true)]
        var view = NativeBranchTable(branches: branches, stashes: [], repositoryPath: "/first", currentBranch: "feature/foo", isBusy: false,
            localExpanded: .constant(true), stashesExpanded: .constant(true), selection: .constant(nil),
            onAction: value.onAction, onRenameStash: { _ in }, onShortcut: { _ in false })
        let coordinator = view.makeCoordinator(); coordinator.update(view)
        XCTAssertEqual(coordinator.rows.map(\.id), ["group:local", "folder:local:feature", "branch:feature/foo", "folder:local:feature/team",
            "branch:feature/team/bar", "folder:remote:origin", "folder:remote:origin/foo", "remote:origin/foo/bar"])
        let leaf = try XCTUnwrap(coordinator.rows.first { $0.id == "remote:origin/foo/bar" })
        XCTAssertEqual(leaf.title, "bar"); XCTAssertEqual(leaf.depth, 2); XCTAssertEqual(leaf.target, "origin/foo/bar")
        XCTAssertNil(coordinator.menu(row: 1))
        coordinator.activate(row: 1)
        XCTAssertTrue(actions.isEmpty)
        XCTAssertFalse(coordinator.rows.contains { $0.id == "branch:feature/foo" })
        XCTAssertTrue(coordinator.setExpanded(row: 1, expanded: true))
        XCTAssertTrue(coordinator.rows.contains { $0.current })
        let team = NSButton(); team.identifier = .init("folder:local:feature/team")
        coordinator.toggle(team)
        XCTAssertFalse(coordinator.rows.contains { $0.id == "branch:feature/team/bar" })
        let changedBranches = branches.map { GitBranch(name: $0.name, isCurrent: $0.name == "feature/team/bar", isRemote: $0.isRemote) }
        let changed = NativeBranchTable(branches: changedBranches, stashes: [], repositoryPath: "/first", currentBranch: "feature/team/bar", isBusy: false,
            localExpanded: .constant(true), stashesExpanded: .constant(true), selection: .constant(nil),
            onAction: value.onAction, onRenameStash: { _ in }, onShortcut: { _ in false })
        coordinator.update(changed)
        XCTAssertTrue(coordinator.rows.contains { $0.id == "branch:feature/team/bar" && $0.current }, "A changed current branch must reveal its ancestors")
        let remoteIndex = try XCTUnwrap(coordinator.rows.firstIndex { $0.id == leaf.id })
        coordinator.activate(row: remoteIndex)
        XCTAssertEqual(actions.last, "origin/foo/bar")
        let menu = try XCTUnwrap(coordinator.menu(row: remoteIndex))
        XCTAssertEqual((menu.items.first?.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action, .createLocalBranch)
        coordinator.performMenuAction(try XCTUnwrap(menu.items.first))
        XCTAssertEqual(actions.last, "origin/foo/bar")
        let copy = try XCTUnwrap(menu.items.first { ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .copy })
        coordinator.performMenuAction(copy)
        XCTAssertEqual(actions.last, "origin/foo/bar")
        let button = NSButton(); button.identifier = .init("folder:remote:origin")
        coordinator.toggle(button)
        XCTAssertFalse(coordinator.rows.contains { $0.id == leaf.id })
        view = NativeBranchTable(branches: branches, stashes: [], repositoryPath: "/second", currentBranch: "feature/foo", isBusy: true,
            localExpanded: .constant(true), stashesExpanded: .constant(true), selection: .constant(nil),
            onAction: value.onAction, onRenameStash: { _ in }, onShortcut: { _ in false })
        coordinator.update(view)
        XCTAssertTrue(coordinator.rows.contains { $0.id == leaf.id }, "Folder collapse must not leak across projects")
    }

    func testBusyUpdatesReuseTreeAndAllowFolderNavigation() {
        var view = pane()
        let coordinator = view.makeCoordinator(); coordinator.update(view)
        let button = NSButton(); button.identifier = .init("folder:remote:origin")
        coordinator.toggle(button)
        coordinator.treeRows[1] = .init(id: "branch:main", title: "Cached topology", symbol: "arrow.triangle.branch", depth: 1, current: true)
        view = pane(busy: true)
        coordinator.update(view)
        XCTAssertEqual(coordinator.treeRows[1].title, "Cached topology", "Busy-only updates must not reconstruct the branch tree")
        XCTAssertFalse(coordinator.rows.contains { $0.id == "remote:origin/main" })
        XCTAssertTrue(coordinator.setExpanded(row: 2, expanded: true), "Navigation remains available while busy")
        XCTAssertTrue(coordinator.rows.contains { $0.id == "remote:origin/main" })
    }
}
