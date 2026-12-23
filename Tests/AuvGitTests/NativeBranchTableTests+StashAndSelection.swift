import XCTest
import AppKit
import SwiftUI
import GitCore
@testable import AuvGit

/// Stash rows, selection and branch creation.
extension NativeBranchTableTests {
    func testSelectedStashKeepsItsTintWhenAppKitRemovesEmphasis() throws {
        let parent = pane()
        let coordinator = parent.makeCoordinator()
        let stash = try XCTUnwrap(parent.rows.first { $0.id.hasPrefix("stash:") })
        let cell = NativeBranchTable.Cell(frame: .zero)
        cell.configure(stash, coordinator: coordinator)
        let row = NativeBranchTable.RowView()
        row.addSubview(cell)
        row.isSelected = true
        row.isEmphasized = false
        cell.backgroundStyle = .normal
        let selectedTint = NSColor(AuvGitStyle.selectionInk)
        XCTAssertEqual(cell.label.textColor, selectedTint)
        XCTAssertEqual(cell.icon.contentTintColor, selectedTint)
        cell.configure(stash, coordinator: coordinator)
        XCTAssertEqual(cell.label.textColor, selectedTint, "Refreshing an inactive selected stash must keep its contrast")
        row.isSelected = false
        XCTAssertEqual(cell.label.textColor, .labelColor)
    }

    func testRightClickedStashRetainsDropInMultipleSelection() throws {
        var received: [(SidebarAction, String)] = []
        let value = pane(action: { received.append(($0, $1)) })
        let coordinator = value.makeCoordinator()
        let table = NSTableView()
        table.allowsMultipleSelection = true
        table.addTableColumn(NSTableColumn(identifier: .init("branch")))
        table.dataSource = coordinator; coordinator.table = table
        coordinator.update(value)
        let stashIndex = try XCTUnwrap(coordinator.rows.firstIndex { $0.id.hasPrefix("stash:") })
        let branchIndex = try XCTUnwrap(coordinator.rows.firstIndex { $0.id.hasPrefix("branch:") })
        let selection = IndexSet([branchIndex, stashIndex])
        table.selectRowIndexes(selection, byExtendingSelection: false)
        let menu = try XCTUnwrap(coordinator.menu(row: stashIndex))
        let drop = try XCTUnwrap(menu.items.first {
            ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .stashDrop
        })
        XCTAssertTrue(drop.isEnabled)
        coordinator.performMenuAction(drop)
        XCTAssertEqual(received.first?.0, .stashDrop)
        XCTAssertEqual(received.first?.1, "stash@{0}", "Only the right-clicked stash enters confirmation")
        XCTAssertEqual(table.selectedRowIndexes, selection)
        coordinator.update(pane(busy: true))
        let busyDrop = try XCTUnwrap(coordinator.menu(row: stashIndex)?.items.first {
            ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .stashDrop
        })
        XCTAssertFalse(busyDrop.isEnabled)
        coordinator.performMenuAction(drop)
        XCTAssertEqual(received.count, 1, "A stale menu cannot drop a stash while another operation runs")
    }

    func testSelectionImmediatelyTintsAllBranchIconsAndSurvivesReuse() throws {
        let parent = pane()
        let coordinator = parent.makeCoordinator()
        let value = try XCTUnwrap(parent.rows.first { $0.current })
        let cell = NativeBranchTable.Cell(frame: .zero)
        cell.configure(value, coordinator: coordinator)
        let row = NativeBranchTable.RowView()
        row.addSubview(cell)
        row.isSelected = true
        let selectedTint = NSColor(AuvGitStyle.selectionInk)
        for icon in [cell.icon, cell.tracking, cell.check] {
            XCTAssertEqual(icon.contentTintColor, selectedTint)
        }
        cell.configure(value, coordinator: coordinator)
        XCTAssertEqual(cell.check.contentTintColor, selectedTint)
        row.isSelected = false
        XCTAssertEqual(cell.label.textColor, selectedTint)
        XCTAssertEqual(cell.check.contentTintColor, .controlAccentColor)
        XCTAssertEqual(cell.tracking.contentTintColor, .secondaryLabelColor)
    }

    func testCurrentBranchOmitsMergeButOtherBranchesKeepIt() throws {
        let coordinator = pane().makeCoordinator()
        coordinator.rows = coordinator.parent.rows
        for (index, row) in coordinator.rows.enumerated() where row.id.hasPrefix("branch:") || row.id.hasPrefix("remote:") {
            let menu = try XCTUnwrap(coordinator.menu(row: index))
            let hasMerge = menu.items.contains { ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .merge }
            XCTAssertEqual(hasMerge, !row.current)
        }
    }

    func testDoubleClickAppliesClickedStashImmediatelyAndDoesNothingWhileBusy() throws {
        var received: [(GitStash, Bool)] = []
        var view = pane()
        view.onApplyStash = { received.append(($0, $1)) }
        let coordinator = view.makeCoordinator(); coordinator.update(view)
        let index = try XCTUnwrap(coordinator.rows.firstIndex { $0.id == "stash:stash@{0}" })
        coordinator.activate(row: index)
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.0, view.stashes.first)
        XCTAssertEqual(received.first?.1, false)
        var busy = pane(busy: true)
        busy.onApplyStash = view.onApplyStash
        coordinator.update(busy)
        coordinator.activate(row: index)
        XCTAssertEqual(received.count, 1)
    }

    func testStashMenuRejectsAnotherObjectAtTheCapturedReference() throws {
        let original = GitStash(ref: "stash@{0}", subject: "Original", hash: "first")
        let replacement = GitStash(ref: original.ref, subject: "Replacement", hash: "second")
        var applied: [(GitStash, Bool)] = []
        var renamed: [GitStash] = []
        func view(_ stash: GitStash) -> NativeBranchTable {
            NativeBranchTable(branches: [], stashes: [stash], repositoryPath: "/fixture",
                currentBranch: "main", isBusy: false, localExpanded: .constant(true),
                stashesExpanded: .constant(true), selection: .constant(nil), onAction: { _, _ in },
                onRenameStash: { renamed.append($0) }, onShortcut: { _ in false },
                onApplyStash: { applied.append(($0, $1)) })
        }
        let coordinator = view(original).makeCoordinator()
        coordinator.update(view(original))
        let row = try XCTUnwrap(coordinator.rows.firstIndex { $0.id == "stash:stash@{0}" })
        let items = try XCTUnwrap(coordinator.menu(row: row)).items
        let apply = try XCTUnwrap(items.first {
            ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .stashApply
        })
        let rename = try XCTUnwrap(items.first {
            ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.renameStash == true
        })
        coordinator.performMenuAction(apply)
        coordinator.performMenuAction(rename)
        XCTAssertEqual(applied.map { $0.0 }, [original])
        XCTAssertEqual(applied.first?.1, true)
        XCTAssertEqual(renamed, [original])

        coordinator.update(view(replacement))
        coordinator.performMenuAction(apply)
        coordinator.performMenuAction(rename)
        XCTAssertEqual(applied.count, 1)
        XCTAssertEqual(renamed.count, 1)
    }

    func testLocalBranchCreationTargetsClickedBranchAndIsDisabledWhileBusy() throws {
        var received: String?
        var view = pane()
        view = NativeBranchTable(branches: view.branches, stashes: [], repositoryPath: view.repositoryPath,
            currentBranch: view.currentBranch, isBusy: false, localExpanded: .constant(true),
            stashesExpanded: .constant(true), selection: .constant(nil),
            onAction: { action, value in if action == .createBranchFromLocal { received = value } },
            onRenameStash: { _ in }, onShortcut: { _ in false })
        let coordinator = view.makeCoordinator(); coordinator.update(view)
        for (index, row) in coordinator.rows.enumerated() where row.id.hasPrefix("branch:") {
            let menu = try XCTUnwrap(coordinator.menu(row: index))
            let item = try XCTUnwrap(menu.items.first {
                ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .createBranchFromLocal
            })
            XCTAssertTrue(item.isEnabled)
            coordinator.performMenuAction(item)
            XCTAssertEqual(received, row.target)
        }
        coordinator.update(pane(busy: true))
        let index = try XCTUnwrap(coordinator.rows.firstIndex { $0.id.hasPrefix("branch:") })
        let item = try XCTUnwrap(coordinator.menu(row: index)?.items.first {
            ($0.representedObject as? NativeBranchTable.Coordinator.MenuAction)?.action == .createBranchFromLocal
        })
        XCTAssertFalse(item.isEnabled)
    }

    func testDisclosureUsesFixedSlotAndNoScrollTopInset() {
        let parent = pane()
        let coordinator = parent.makeCoordinator()
        let cell = NativeBranchTable.Cell(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        for row in parent.rows.filter({ $0.isGroup }) {
            var row = row
            cell.configure(row, coordinator: coordinator); cell.layoutSubtreeIfNeeded()
            let icon = cell.icon.frame, label = cell.label.frame
            row.expanded = false
            cell.configure(row, coordinator: coordinator); cell.layoutSubtreeIfNeeded()
            XCTAssertEqual(cell.icon.frame, icon); XCTAssertEqual(cell.label.frame, label)
            XCTAssertEqual(cell.icon.frame.width, 10)
            XCTAssertEqual(cell.icon.frame.minX, 10 + CGFloat(row.depth) * 14)
            XCTAssertEqual(cell.icon.frame.midY, cell.bounds.midY)
            XCTAssertEqual(cell.label.frame.minX, 22 + CGFloat(row.depth) * 14)
            XCTAssertEqual(cell.label.frame.minX - cell.icon.frame.maxX, 2)
            XCTAssertEqual(cell.disclosure.title, "")
            XCTAssertEqual(cell.label.stringValue, row.title)
            XCTAssertTrue(cell.hitTest(NSPoint(x: cell.label.frame.midX, y: cell.label.frame.midY)) === cell.disclosure)
        }
        cell.configure(parent.rows.first(where: { $0.id == "branch:main" })!, coordinator: coordinator)
        cell.layoutSubtreeIfNeeded()
        XCTAssertEqual(cell.icon.frame.width, 14)
        XCTAssertEqual(cell.icon.frame.minX, 22)
        XCTAssertEqual(cell.label.frame.minX - cell.icon.frame.maxX, 2)
    }

    func testTrackingMarkerKeepsCurrentMarkerAndClearsOnReuse() throws {
        var parent = pane()
        parent = NativeBranchTable(branches: [GitBranch(name: "main", isCurrent: true, isRemote: false, upstream: "origin/main"), GitBranch(name: "origin/main", isCurrent: false, isRemote: true)],
            stashes: [], repositoryPath: parent.repositoryPath, currentBranch: "main", isBusy: false,
            localExpanded: .constant(true), stashesExpanded: .constant(true), selection: .constant(nil),
            onAction: { _, _ in }, onRenameStash: { _ in }, onShortcut: { _ in false })
        let coordinator = parent.makeCoordinator()
        let cell = NativeBranchTable.Cell(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        for row in parent.rows {
            cell.configure(row, coordinator: coordinator); cell.layoutSubtreeIfNeeded()
            XCTAssertEqual(cell.label.frame.minX - cell.icon.frame.maxX, 2)
            XCTAssertEqual(cell.tracking.isHidden, row.upstream == nil)
            if row.upstream != nil {
                XCTAssertFalse(cell.check.isHidden)
                XCTAssertGreaterThanOrEqual(cell.label.frame.width, (row.title as NSString).size(withAttributes: [.font: cell.label.font!]).width)
                XCTAssertEqual(cell.tracking.frame.minX - cell.label.frame.maxX, 4)
                XCTAssertLessThan(cell.tracking.frame.maxX, cell.check.frame.minX)
                XCTAssertEqual(cell.tracking.frame.midY, cell.bounds.midY)
                XCTAssertTrue(try XCTUnwrap(cell.accessibilityHelp()).contains("origin/main"))
            } else { XCTAssertNil(cell.accessibilityHelp()) }
        }
    }

    func testBranchTextIconAndCurrentMarkerShareRowCenter() {
        let cell = NativeBranchTable.Cell(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        cell.label.font = .systemFont(ofSize: 12, weight: .semibold)
        cell.label.stringValue = "feature/分支"
        cell.needsLayout = true
        cell.layoutSubtreeIfNeeded()
        for view in [cell.disclosure, cell.icon, cell.label, cell.check] {
            XCTAssertEqual(view.frame.midY, cell.bounds.midY, accuracy: 0.01)
        }
        XCTAssertGreaterThanOrEqual(cell.label.frame.height, cell.label.cell!.cellSize.height)
    }

    func testSelectedLocalBranchRendersTintedNonWhiteIconsInLightTable() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 220),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        defer { window.close() }

        let view = NativeBranchTable(
            branches: [
                GitBranch(name: "main", isCurrent: true, isRemote: false, upstream: "origin/main"),
                GitBranch(name: "feature/login", isCurrent: false, isRemote: false)
            ],
            stashes: [], repositoryPath: "/fixture", currentBranch: "main", isBusy: false,
            localExpanded: .constant(true), stashesExpanded: .constant(true),
            selection: .constant("branch:main"),
            onAction: { _, _ in }, onRenameStash: { _ in }, onShortcut: { _ in false }
        )
        let host = NSHostingView(rootView: ZStack {
            AuvGitNavigationSurface(sidebar: true)
            view
        }.frame(width: 240, height: 180))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        func findBranchTable(_ root: NSView) -> NativeBranchTable.Table? {
            if let table = root as? NativeBranchTable.Table { return table }
            return root.subviews.lazy.compactMap(findBranchTable).first
        }
        let table = try XCTUnwrap(findBranchTable(host))
        let coordinator = try XCTUnwrap(table.coordinator)
        let mainIndex = try XCTUnwrap(coordinator.rows.firstIndex { $0.id == "branch:main" })
        let featureIndex = try XCTUnwrap(coordinator.rows.firstIndex { $0.id == "branch:feature/login" })

        func iconPixelStats(_ imageView: NSImageView) throws -> (white: Int, blue: Int) {
            let rep = try XCTUnwrap(imageView.bitmapImageRepForCachingDisplay(in: imageView.bounds))
            imageView.cacheDisplay(in: imageView.bounds, to: rep)
            var white = 0, blue = 0
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.35 else { continue }
                    if c.redComponent > 0.9 && c.greenComponent > 0.9 && c.blueComponent > 0.9 {
                        white += 1
                    } else if c.blueComponent > c.redComponent + 0.25 {
                        blue += 1
                    }
                }
            }
            return (white, blue)
        }

        for index in [mainIndex, featureIndex] {
            _ = window.makeFirstResponder(window)
            table.deselectAll(nil)
            host.layoutSubtreeIfNeeded()
            _ = try XCTUnwrap(table.rowView(atRow: index, makeIfNecessary: true))
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: index, makeIfNecessary: true) as? NativeBranchTable.Cell)

            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            _ = window.makeFirstResponder(table)
            host.layoutSubtreeIfNeeded()

            let rowView = try XCTUnwrap(table.rowView(atRow: index, makeIfNecessary: false) as? NativeBranchTable.RowView)
            // Simulate AppKit's active key-window emphasis propagation onto cells:
            cell.backgroundStyle = rowView.interiorBackgroundStyle
            cell.backgroundStyle = .emphasized
            window.displayIfNeeded()

            XCTAssertEqual(rowView.interiorBackgroundStyle, .normal)
            XCTAssertEqual(cell.backgroundStyle, .normal)

            let visibleIcons = [cell.icon, cell.tracking, cell.check].filter { !$0.isHidden }
            XCTAssertFalse(visibleIcons.isEmpty)
            for iconView in visibleIcons {
                XCTAssertEqual((iconView.cell as? NSImageCell)?.backgroundStyle, .normal)
                let stats = try iconPixelStats(iconView)
                XCTAssertEqual(stats.white, 0, "Selected local branch icon at row \(index) must not render white pixels")
                XCTAssertGreaterThan(stats.blue, 0, "Selected local branch icon at row \(index) must render selectionInk blue pixels")
            }
        }
    }
}
