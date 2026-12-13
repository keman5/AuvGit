import XCTest
import AppKit
import SwiftUI
@testable import AuvGit
import GitCore

@MainActor
final class NativeCompactHistoryTableTests: XCTestCase {
    func testRetinaNodeRenderingSeparatesCurrentOtherLocalRemoteAndMerge() throws {
        func commit(_ hash: String, parents: [String] = [], refs: [String] = []) -> GitCommit {
            GitCommit(hash: hash, parents: parents, author: "Test", date: .distantPast,
                subject: hash, body: "", refs: refs)
        }
        let commits = [
            commit("incoming-current", parents: ["merge"], refs: ["origin/main"]),
            commit("incoming-other", parents: ["base"], refs: ["origin/review"]),
            commit("merge", parents: ["local", "side"], refs: ["HEAD -> main"]),
            commit("local", parents: ["base"]),
            commit("side", parents: ["base"], refs: ["feature/login"]),
            commit("base", refs: ["tag: v1.0"])
        ]
        let graph = CommitGraph(commits: commits)
        let styles = HistoryGraphStylePlan(commits: commits, remoteBranchNames: ["origin/main", "origin/review"],
            localUnpushedHashes: ["merge", "local", "side"])
        let view = NativeCompactHistoryTable(commits: commits, graph: graph, styles: styles,
            selection: .constant(nil), navigationGeneration: nil, graphWidth: 48, nameWidth: 70, dateWidth: 65,
            showAvatars: false, showNames: false, showRemoteLabels: true, showTagLabels: true,
            isBusy: false, hasMore: false, isLoading: false, onLoadMore: {}, onAction: { _, _ in })
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1300, pixelsHigh: 264,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
            context.cgContext.scaleBy(x: 2, y: -2)
            context.cgContext.translateBy(x: 0, y: -132)
            let effectiveAppearance = try XCTUnwrap(NSAppearance(named: appearance))
            effectiveAppearance.performAsCurrentDrawingAppearance {
                NSColor.textBackgroundColor.setFill()
                NSRect(x: 0, y: 0, width: 650, height: 132).fill()
                for index in commits.indices {
                    context.cgContext.saveGState()
                    context.cgContext.translateBy(x: 0, y: CGFloat(index) * 22)
                    let cell = CompactHistoryCell(frame: NSRect(x: 0, y: 0, width: 650, height: 22))
                    cell.configure(parent: view, index: index)
                    cell.draw(cell.bounds)
                    context.cgContext.restoreGState()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            for index in 0..<5 {
                let row = graph.rows[index]
                let x = Int((HistoryColumnLayout.leadingInset + HistoryColumnLayout.laneSpacing / 2 + CGFloat(row.nodeLane) * HistoryColumnLayout.laneSpacing) * 2)
                let y = index * 44 + 22
                let center = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                let background = try XCTUnwrap(bitmap.colorAt(x: 0, y: y)?.usingColorSpace(.deviceRGB))
                if index < 2 {
                    XCTAssertEqual(center.redComponent, background.redComponent, accuracy: 0.02, "Remote-only nodes must remain hollow")
                } else {
                    let contrast = max(abs(center.redComponent - background.redComponent),
                        abs(center.greenComponent - background.greenComponent), abs(center.blueComponent - background.blueComponent))
                    XCTAssertGreaterThan(contrast, 0.2, "Local nodes and merge inner dots must stay visible")
                }
                if index == 2 {
                    let gap = try XCTUnwrap(bitmap.colorAt(x: x + 4, y: y)?.usingColorSpace(.deviceRGB))
                    XCTAssertEqual(gap.redComponent, background.redComponent, accuracy: 0.1, "The merge dot must be separated from its ring")
                }
            }
            if let preview = ProcessInfo.processInfo.environment["AUVGIT_GRAPH_PREVIEW"] {
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: preview + (appearance == .aqua ? "-light.png" : "-dark.png")))
            }
        }
    }

    func testRetinaGraphDrawsRoundedReferenceDashesAndBecomesSolidAfterPush() throws {
        let commits = ["head", "base", "root"].enumerated().map { index, hash in
            GitCommit(hash: hash, parents: index < 2 ? [index == 0 ? "base" : "root"] : [],
                author: "Test", date: .distantPast, subject: hash, body: "", refs: index == 0 ? ["HEAD -> main"] : [])
        }
        var samples: [[Bool]] = []
        for unpushed: Set<String> in [["head", "base"], []] {
            let view = NativeCompactHistoryTable(commits: commits, graph: CommitGraph(commits: commits),
                styles: HistoryGraphStylePlan(commits: commits, remoteBranchNames: [], localUnpushedHashes: unpushed),
                selection: .constant(nil), navigationGeneration: nil, graphWidth: 24, nameWidth: 70, dateWidth: 65,
                showAvatars: false, showNames: false, showRemoteLabels: false, showTagLabels: false,
                isBusy: false, hasMore: false, isLoading: false, onLoadMore: {}, onAction: { _, _ in })
            let cell = CompactHistoryCell(frame: NSRect(x: 0, y: 0, width: 650, height: 22))
            cell.configure(parent: view, index: 1)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1300, pixelsHigh: 44,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.cgContext.scaleBy(x: 2, y: 2)
            cell.draw(cell.bounds)
            NSGraphicsContext.restoreGraphicsState()
            // Stop before the node's background-colored outer halo.
            samples.append(try (0..<12).map { y in
                let color = try XCTUnwrap(bitmap.colorAt(x: Int((HistoryColumnLayout.leadingInset + HistoryColumnLayout.laneSpacing / 2) * 2), y: y)?.usingColorSpace(.deviceRGB))
                return abs(color.blueComponent - color.redComponent) > 0.2
            })
        }
        let dashed = samples[0], solid = samples[1]
        let strokes = dashed.indices.filter { dashed[$0] && ($0 == 0 || !dashed[$0 - 1]) }.count
        XCTAssertTrue((1...2).contains(strokes), "The short visible segment must show distinct short strokes instead of dense ticks")
        XCTAssertTrue(dashed.contains(false), "Dashes must retain visible gaps")
        XCTAssertTrue(solid.allSatisfy { $0 }, "Pushing must render an uninterrupted solid line")
    }

    func testDoubleClickOpensLogForClickedCommitInsteadOfPreviousSelection() {
        final class ClickedHistoryTable: NSTableView {
            override var clickedRow: Int { 1 }
        }
        let commits = ["first", "second"].map {
            GitCommit(hash: $0, parents: [], author: "Test", date: .distantPast, subject: $0, body: "", refs: [])
        }
        var performed: (HistoryAction, String)?
        let view = NativeCompactHistoryTable(commits: commits, graph: CommitGraph(commits: commits),
            styles: HistoryGraphStylePlan(commits: commits, remoteBranchNames: []),
            selection: .constant("first"), navigationGeneration: nil, graphWidth: 24, nameWidth: 70, dateWidth: 65,
            showAvatars: false, showNames: true, showRemoteLabels: true, showTagLabels: true,
            isBusy: false, hasMore: false, isLoading: false, onLoadMore: {},
            onAction: { performed = ($0, $1.hash) })
        let coordinator = view.makeCoordinator()
        let table = ClickedHistoryTable()
        coordinator.table = table
        coordinator.showCommit()
        XCTAssertEqual(performed?.0, .viewLog)
        XCTAssertEqual(performed?.1, "second")
    }

    func pane(_ hash: String, selection: Binding<String?> = .constant(nil), action: @escaping (HistoryAction, GitCommit) -> Void = { _, _ in }) -> NativeCompactHistoryTable {
        let commits = [GitCommit(hash: hash, parents: [], author: "Test", date: .distantPast, subject: "Commit", body: "", refs: [])]
        return NativeCompactHistoryTable(commits: commits, graph: CommitGraph(commits: commits),
            styles: HistoryGraphStylePlan(commits: commits, remoteBranchNames: []),
            selection: selection, navigationGeneration: nil, graphWidth: 24, nameWidth: 70, dateWidth: 65,
            showAvatars: false, showNames: true, showRemoteLabels: true, showTagLabels: true,
            isBusy: false, hasMore: false, isLoading: false, onLoadMore: {}, onAction: action)
    }

    func testHistoryToolTipsRejectDelayedRequestsOverTerminal() async throws {
        final class PointerWindow: NSWindow {
            var pointer = NSPoint.zero
            override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
        }
        _ = NSApplication.shared
        var model = pane("hover")
        let frame = NSRect(x: 0, y: 0, width: 650, height: 200)
        let host = NSHostingView(rootView: model.frame(width: frame.width, height: frame.height))
        host.frame = frame
        let window = PointerWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: frame)
        window.contentView = root
        root.addSubview(host)
        defer { window.close() }

        func table(in view: NSView) -> CompactHistoryTableView? {
            if let table = view as? CompactHistoryTableView { return table }
            return view.subviews.lazy.compactMap { table(in: $0) }.first
        }
        func settle() async throws {
            for _ in 0..<5 {
                root.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        try await settle()
        let history = try XCTUnwrap(table(in: host))
        history.refreshHistoryToolTips()
        let original = try XCTUnwrap(history.historyToolTipOwner)
        let tag = try XCTUnwrap(history.historyToolTipRows.first(where: { $0.value == 0 })?.key)
        let rowPoint = NSPoint(x: 40, y: history.rect(ofRow: 0).midY)
        let stationaryPointer = history.convert(rowPoint, to: nil)
        window.pointer = stationaryPointer
        let text = original.view(history, stringForToolTip: tag, point: rowPoint, userData: nil)
        XCTAssertTrue(text.hasPrefix("Commit\n"))

        let session = TerminalSession(directory: FileManager.default.temporaryDirectory)
        let terminal = session.view
        terminal.frame = NSRect(x: 0, y: stationaryPointer.y - 24, width: frame.width, height: 48)
        root.addSubview(terminal, positioned: .above, relativeTo: host)
        XCTAssertTrue(try XCTUnwrap(root.hitTest(stationaryPointer)).isDescendant(of: terminal))
        // The same registered row and pointer coordinates are now under the command line.
        XCTAssertEqual(original.view(history, stringForToolTip: tag, point: rowPoint, userData: nil), "")

        model.terminalVisible = true
        host.rootView = model.frame(width: frame.width, height: frame.height)
        try await settle()
        XCTAssertTrue(table(in: host) === history)
        let current = try XCTUnwrap(history.historyToolTipOwner)
        let currentTag = try XCTUnwrap(history.historyToolTipRows.first(where: { $0.value == 0 })?.key)
        XCTAssertFalse(original === current)
        XCTAssertEqual(current.view(history, stringForToolTip: currentTag, point: rowPoint, userData: nil), "")

        terminal.frame.origin.y = 0
        window.pointer = NSPoint(x: 40, y: 24)
        XCTAssertTrue(try XCTUnwrap(root.hitTest(window.pointer)).isDescendant(of: terminal))
        XCTAssertEqual(current.view(history, stringForToolTip: currentTag, point: rowPoint, userData: nil), "")
        window.pointer = stationaryPointer
        XCTAssertEqual(current.view(history, stringForToolTip: currentTag, point: rowPoint, userData: nil), text)
        XCTAssertEqual(original.view(history, stringForToolTip: currentTag, point: rowPoint, userData: nil), "")

        model.toolTipsEnabled = false
        host.rootView = model.frame(width: frame.width, height: frame.height)
        try await settle()
        XCTAssertTrue(history.historyToolTipRows.isEmpty)
        XCTAssertEqual(current.view(history, stringForToolTip: currentTag, point: rowPoint, userData: nil), "")
        XCTAssertFalse(window.isVisible)
    }

    func testHistoryTableHorizontalScrollRubberBandsBack() throws {
        // No horizontal scroller + .automatic elasticity meant a horizontal
        // wheel gesture offset the clip view and stuck; elasticity must be
        // explicitly allowed so releasing rubber-bands back to the origin.
        let bare = NSScrollView()
        XCTAssertEqual(bare.horizontalScrollElasticity, .automatic)
        bare.allowHorizontalRubberBand()
        XCTAssertEqual(bare.horizontalScrollElasticity, .allowed)

        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 650, height: 200)
        let host = NSHostingView(rootView: pane("scroll").frame(width: frame.width, height: frame.height))
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        let scroll = try XCTUnwrap(scrollView(in: host))
        XCTAssertEqual(scroll.horizontalScrollElasticity, .allowed)
        XCTAssertFalse(scroll.hasHorizontalScroller)
        let table = try XCTUnwrap(scroll.documentView as? CompactHistoryTableView)
        XCTAssertTrue(table.autoresizingMask.contains(.width))
        // Content fits the viewport, so the only horizontal offset is
        // overscroll, which the elasticity above bounces back.
        XCTAssertEqual(table.frame.width, scroll.contentView.bounds.width, accuracy: 1)
        XCTAssertEqual(scroll.contentView.bounds.origin.x, 0, accuracy: 0.5)
    }
}
