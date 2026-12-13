import XCTest
import AppKit
import SwiftUI
@testable import AuvGit
import GitCore

/// Expanded rendering and native selection.
extension NativeCompactHistoryTableTests {
    func testExpandedGraphRetainsPixelsAcrossUnchangedUpdatesAndUnrelatedSelections() throws {
        _ = NSApplication.shared
        let commit = GitCommit(hash: "retained", parents: [], author: "Test", date: .distantPast, subject: "Retained", body: "", refs: [])
        let row = CommitGraph(commits: [commit]).rows[0]
        let styles = HistoryGraphStylePlan(commits: [commit], remoteBranchNames: [])
        let graph = CommitGraphView(frame: NSRect(x: 0, y: 0, width: 48, height: 24))
        graph.configure(row: row, rowIndex: 0, styles: styles, selected: false)
        XCTAssertTrue(graph.wantsLayer)
        let bitmap = try XCTUnwrap(graph.bitmapImageRepForCachingDisplay(in: graph.bounds))
        graph.cacheDisplay(in: graph.bounds, to: bitmap)
        graph.needsDisplay = false
        graph.layer?.displayIfNeeded()
        graph.configure(row: row, rowIndex: 0, styles: styles, selected: false)
        XCTAssertFalse(graph.layer?.needsDisplay() ?? true, "Detail loading must not invalidate unchanged graph pixels")
        for name in [NSTableView.selectionIsChangingNotification, NSTableView.selectionDidChangeNotification] {
            NotificationCenter.default.post(name: name, object: NSTableView())
            XCTAssertFalse(graph.layer?.needsDisplay() ?? true, "Changed-file selection must not redraw the history graph")
        }
        graph.configure(row: row, rowIndex: 0, styles: styles, selected: true)
        XCTAssertTrue(graph.layer?.needsDisplay() ?? false, "The selected graph must still update its contrast")
    }

    func testExpandedHistoryUsesNativeSelectedTextColorDuringTracking() async throws {
        _ = NSApplication.shared
        let commit = GitCommit(hash: "123456789abcdef", parents: [], author: "Test", date: .distantPast,
            subject: "WWWWWWWWWWWWWWWWWWWW", body: "", refs: ["HEAD -> main"])
        let second = GitCommit(hash: "second", parents: [], author: "Test", date: .distantPast,
            subject: commit.subject, body: "", refs: ["other"])
        let host = NSHostingView(rootView: HistoryPane(commits: [commit, second], selection: .constant(commit.hash),
            search: .constant(""), isLoading: false, hasMore: false, onLoadMore: {},
            showsDetails: false, authorFilter: .constant("")).frame(width: 900, height: 200))
        host.appearance = NSAppearance(named: .aqua)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 200),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { table(in: $0) }.first
        }
        let native = try XCTUnwrap(table(in: host))
        let previous = try XCTUnwrap(native.rowView(atRow: 0, makeIfNecessary: true))
        let row = try XCTUnwrap(native.rowView(atRow: 1, makeIfNecessary: true))
        // Expanded rows are one native cell that draws graph, badge and text
        // itself; its drawnSelection is the tracking-time selection state.
        func cells(in view: NSView) -> [CompactHistoryCell] {
            if let view = view as? CompactHistoryCell { return [view] }
            return view.subviews.flatMap { cells(in: $0) }
        }
        window.orderFront(nil)
        window.display()
        let previousViews = cells(in: previous)
        let selectedViews = cells(in: row)
        XCTAssertEqual(previousViews.count, 1, "The real row is a single native cell")
        XCTAssertEqual(selectedViews.count, 1)
        XCTAssertTrue(previousViews.allSatisfy { $0.drawnSelection == true })
        XCTAssertTrue(selectedViews.allSatisfy { $0.drawnSelection == false })
        native.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertTrue(previousViews.allSatisfy { $0.drawnSelection == false }, "Old cell must finish drawing synchronously")
        XCTAssertTrue(selectedViews.allSatisfy { $0.drawnSelection == true }, "New cell must finish drawing synchronously")
        XCTAssertFalse(previous.isSelected)
        XCTAssertTrue(row.isSelected)
        row.isEmphasized = true
        previous.needsDisplay = true
        let oldBitmap = try XCTUnwrap(previous.bitmapImageRepForCachingDisplay(in: previous.bounds))
        previous.cacheDisplay(in: previous.bounds, to: oldBitmap)
        let oldScale = CGFloat(oldBitmap.pixelsWide) / previous.bounds.width
        let oldBackground = try XCTUnwrap(oldBitmap.colorAt(x: Int(80 * oldScale), y: Int(2 * oldScale))?.usingColorSpace(.deviceRGB))
        XCTAssertLessThan(abs(oldBackground.blueComponent - oldBackground.redComponent), 0.05,
            "The old row must stop showing blue even when the SwiftUI binding still points to it")
        row.needsDisplay = true
        let bitmap = try XCTUnwrap(row.bitmapImageRepForCachingDisplay(in: row.bounds))
        row.cacheDisplay(in: row.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / row.bounds.width
        let background = try XCTUnwrap(bitmap.colorAt(x: Int(80 * scale), y: Int(2 * scale))?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(background.blueComponent - background.redComponent, 0.1, "Verify a selected background, not white canvas")
        let selectedCell = try XCTUnwrap(selectedViews.first)
        let cellFrame = row.convert(selectedCell.bounds, from: selectedCell)
        // Just outside the 3pt node radius: the painter's erasing halo must
        // match the actual native selection, including its emphasis state.
        let halo = try XCTUnwrap(bitmap.colorAt(x: Int((cellFrame.minX + HistoryColumnLayout.leadingInset + HistoryColumnLayout.laneSpacing / 2 + 4) * scale),
                                               y: Int(cellFrame.midY * scale))?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(halo.redComponent, background.redComponent, accuracy: 0.025)
        XCTAssertEqual(halo.greenComponent, background.greenComponent, accuracy: 0.025)
        XCTAssertEqual(halo.blueComponent, background.blueComponent, accuracy: 0.025)
        let whiteText = (Int(80 * scale)..<Int(230 * scale)).contains { x in
            (0..<bitmap.pixelsHigh).contains { y in
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                return color.redComponent > 0.9 && color.greenComponent > 0.9 && color.blueComponent > 0.9
            }
        }
        XCTAssertTrue(whiteText, "Native selection must color the message before SwiftUI's binding changes")
        // Native row changes must draw even before AppKit posts a tracking notification.
        previous.isSelected = true
        row.isSelected = false
        XCTAssertTrue(previousViews.allSatisfy { $0.drawnSelection == true })
        XCTAssertTrue(selectedViews.allSatisfy { $0.drawnSelection == false })

    }

    func testGraphHalosPreserveTheActualRowBackgroundForBothSelectionStates() throws {
        let commit = GitCommit(hash: "halo", parents: [], author: "Test", date: .distantPast, subject: "Halo", body: "", refs: [])
        let row = CommitGraph(commits: [commit]).rows[0]
        let styles = HistoryGraphStylePlan(commits: [commit], remoteBranchNames: [])
        let background = NSColor(deviceRed: 0.85, green: 0.15, blue: 0.55, alpha: 1)
        for selected in [false, true] {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 48,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.cgContext.scaleBy(x: 2, y: 2)
            background.setFill(); NSRect(x: 0, y: 0, width: 24, height: 24).fill()
            HistoryGraphPainter.draw(row: row, styles: styles, rowIndex: 0, height: 24, selected: selected)
            NSGraphicsContext.restoreGraphicsState()
            let halo = try XCTUnwrap(bitmap.colorAt(x: 20, y: 24)?.usingColorSpace(.deviceRGB))
            XCTAssertEqual(halo.redComponent, background.redComponent, accuracy: 0.02)
            XCTAssertEqual(halo.greenComponent, background.greenComponent, accuracy: 0.02)
            XCTAssertEqual(halo.blueComponent, background.blueComponent, accuracy: 0.02)
        }
    }

    func testNativeSelectionPaintsWhiteTextBeforeSwiftUISelectionUpdates() throws {
        let cell = CompactHistoryCell(frame: NSRect(x: 0, y: 0, width: 650, height: 24))
        cell.configure(parent: pane("123456789abcdef"), index: 0)
        cell.appearance = NSAppearance(named: .aqua)
        let row = CompactHistoryRowView(frame: cell.frame)
        row.addSubview(cell)
        let window = NSWindow(contentRect: row.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = row
        defer { window.close() }
        window.orderFront(nil)
        window.display()
        cell.needsDisplay = false
        row.isSelected = true
        XCTAssertEqual(cell.drawnSelection, true, "Selection must finish drawing synchronously")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 650, pixelsHigh: 24,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.clear(cell.bounds)
        cell.draw(cell.bounds)
        let glyphs = (420..<485).flatMap { x in (0..<24).compactMap { y in bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) } }
            .filter { $0.alphaComponent > 0.95 }
        XCTAssertFalse(glyphs.isEmpty)
        XCTAssertTrue(glyphs.allSatisfy { $0.redComponent > 0.9 && $0.greenComponent > 0.9 && $0.blueComponent > 0.9 })
        cell.needsDisplay = false
        row.needsDisplay = false
        row.isSelected = false
        XCTAssertEqual(cell.drawnSelection, false, "The old row must finish drawing synchronously")
    }

    func testCellFirstBitmapDrawIncludesSystemAndMonospacedText() throws {
        // Run this test alone to cover cold font resolution, without an AppKit warmup.
        let commit = GitCommit(hash: "123456789abcdef", parents: [], author: "Author", date: .distantPast,
            subject: "A commit with text", body: "", refs: ["HEAD -> main"])
        let view = NativeCompactHistoryTable(commits: [commit], graph: CommitGraph(commits: [commit]),
            styles: HistoryGraphStylePlan(commits: [commit], remoteBranchNames: []),
            selection: .constant(nil), navigationGeneration: nil, graphWidth: 18, nameWidth: 50, dateWidth: 80,
            showAvatars: false, showNames: true, showRemoteLabels: true, showTagLabels: true,
            isBusy: false, hasMore: false, isLoading: false, onLoadMore: {}, onAction: { _, _ in })
        let cell = CompactHistoryCell(frame: NSRect(x: 0, y: 0, width: 650, height: 24))
        cell.configure(parent: view, index: 0)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 650, pixelsHigh: 24,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.clear(cell.bounds)
        cell.draw(cell.bounds)
        XCTAssertEqual(cell.displayedCommitHash, commit.hash)
        // The hash is the last column; alpha there proves the monospace glyphs rendered.
        let hasHashGlyph = (420..<485).contains { x in
            (0..<24).contains { y in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0 }
        }
        XCTAssertTrue(hasHashGlyph)
    }
}
