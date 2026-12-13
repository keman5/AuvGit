import AppKit
import SwiftUI
import XCTest
import Vision
import Combine
@testable import GitCore
import AuvGitLocalization
@testable import AuvGit

@MainActor
final class MainWindowSwitchPerformanceTests: XCTestCase {
    func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    func tables(in view: NSView) -> [NSTableView] {
        guard !view.isHiddenOrHasHiddenAncestor else { return [] }
        if let table = view as? NSTableView { return [table] }
        return view.subviews.flatMap { self.tables(in: $0) }
    }

    func containsRetainedTable(in view: NSView) -> Bool {
        view is NSTableView || view.subviews.contains { containsRetainedTable(in: $0) }
    }

    func rowImage(_ table: NSTableView, row: Int = 0, branchContent: Bool = false, host: NSView? = nil) -> CGImage? {
        var rect = table.numberOfRows > row ? table.rect(ofRow: row) : NSRect(x: 0, y: 0, width: table.bounds.width, height: 22)
        if branchContent {
            // Sidebar density adjusts row height asynchronously; compare its centered
            // label and icon at a fixed size rather than unrelated row spacing.
            rect.origin.y += (rect.height - 18) / 2
            rect.size = NSSize(width: 200, height: 18)
        }
        let capture = host ?? table
        if host != nil { rect = table.convert(rect, to: capture) }
        guard let bitmap = capture.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        capture.cacheDisplay(in: rect, to: bitmap)
        return bitmap.cgImage
    }

    func pixels(_ image: CGImage) -> Data? {
        guard let raw = image.dataProvider?.data as Data? else { return nil }
        let bytes = image.width * image.bitsPerPixel / 8
        var packed = Data(capacity: bytes * image.height)
        for row in 0..<image.height {
            let start = row * image.bytesPerRow
            packed.append(raw[start..<(start + bytes)])
        }
        return packed
    }

    /// The filename cell must carry the expected name, fit it without
    /// truncation, and actually draw contrasting glyphs. Vision OCR on the
    /// full-width selected row (white 12pt text on the accent background,
    /// status badge pill beside it) reliably reads only the badge, so OCR
    /// alone cannot distinguish a rendering bug from an OCR miss; the
    /// label, its geometry, and label-rect pixels can. The timed switches
    /// still compare the whole row against this validated reference.
    func assertFilenameRendered(in table: NSTableView, expected: String, tree: Bool) throws {
        let columnID = tree ? "treeName" : "filename"
        let index = try XCTUnwrap(table.tableColumns.firstIndex { $0.identifier.rawValue == columnID })
        let column = table.tableColumns[index]
        XCTAssertFalse(column.isHidden, "Filename column must not be hidden")
        let cell = try XCTUnwrap(table.view(atColumn: index, row: 0, makeIfNecessary: true))
        let label: NSTextField
        if let cell = cell as? WorkspaceNativeFilesTable.Cell { label = cell.label }
        else if let cell = cell as? WorkspaceTreeTable.Cell { label = cell.label }
        else { XCTFail("Unexpected filename cell type \(type(of: cell))"); return }
        print("MAIN_WINDOW_FILENAME expected=\(expected) label=\(label.stringValue) columnWidth=\(column.width) labelFrame=\(label.frame) selectedRows=\(table.selectedRowIndexes) tableWidth=\(table.frame.width) clipOrigin=\(table.enclosingScrollView?.contentView.bounds.origin ?? .zero) textColor=\(String(describing: label.textColor))")
        XCTAssertEqual(label.stringValue, expected)
        XCTAssertFalse(label.isHiddenOrHasHiddenAncestor)
        let textWidth = ceil(try XCTUnwrap(label.cell).cellSize.width)
        XCTAssertGreaterThanOrEqual(label.frame.width + 0.01, textWidth, "Filename must render without truncation")
        // Glyph pixels inside the label rect must contrast with its
        // background corner (white-on-accent when selected, dark-on-light
        // otherwise); white-on-white or an undrawn label yields ~none.
        var rect = label.convert(label.bounds, to: table)
        rect.size.width = min(rect.width, textWidth + 8)
        let bitmap = try XCTUnwrap(table.bitmapImageRepForCachingDisplay(in: rect))
        table.cacheDisplay(in: rect, to: bitmap)
        let image = try XCTUnwrap(bitmap.cgImage)
        let raw = try XCTUnwrap(image.dataProvider?.data as Data?)
        let channels = max(1, image.bitsPerPixel / 8)
        func channel(_ offset: Int, _ component: Int) -> Int { Int(raw[offset + component]) }
        var contrasting = 0
        for y in 0..<image.height {
            for x in 0..<image.width {
                let offset = y * image.bytesPerRow + x * channels
                guard offset + 2 < raw.count else { continue }
                if abs(channel(offset, 0) - channel(0, 0)) > 40
                    || abs(channel(offset, 1) - channel(0, 1)) > 40
                    || abs(channel(offset, 2) - channel(0, 2)) > 40 { contrasting += 1 }
            }
        }
        print("MAIN_WINDOW_FILENAME_PIXELS expected=\(expected) contrasting=\(contrasting) image=\(image.width)x\(image.height)")
        XCTAssertGreaterThan(contrasting, 20, "Filename glyphs must be drawn with contrasting pixels")
    }

    func recognizedText(_ image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
    }

    func targetImages(in host: NSView, fileCount: Int = 6_001, commitCount: Int = 12) -> (files: CGImage, history: CGImage, branches: CGImage)? {
        let tables = tables(in: host)
        guard let files = tables.first(where: { $0.numberOfRows == fileCount }),
              let history = tables.first(where: { $0.numberOfRows == commitCount }),
              let branches = tables.first(where: { $0 is NativeBranchTable.Table }),
              let fileImage = rowImage(files), let historyImage = rowImage(history),
              let branchImage = rowImage(branches, row: 2, branchContent: true, host: host) else { return nil }
        return (fileImage, historyImage, branchImage)
    }

    func testCompleteMainWindowCachedSwitchFirstTargetLayout() async throws {
        try await measureCachedSwitch(borderless: false)
    }

    func testProductionBorderlessMainWindowCachedSwitchFirstTargetLayout() async throws {
        try await measureCachedSwitch(borderless: true)
    }

    func testProductionBorderlessEmptyToSixThousandFilesFirstTargetLayout() async throws {
        try await measureCachedSwitch(borderless: true, emptySource: true)
    }

    func testProductionBorderlessTwoHundredCommitsAndSixThousandFilesFirstTargetLayout() async throws {
        try await measureCachedSwitch(borderless: true, commitCount: 200)
    }

    func testProductionBootstrapToShellTwoLayoutsWithLargeTrackedChanges() async throws {
        try await measureCachedSwitch(borderless: true, commitCount: 200, productionBootstrap: true)
    }

    final class TestShellWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    func testProductionBorderlessTreeCachedSwitchFirstTargetLayout() async throws {
        try await measureCachedSwitch(borderless: true, tree: true)
    }

    func testProductionBorderlessDiskCachedFirstSwitchTargetLayout() async throws {
        try await measureCachedSwitch(borderless: true, diskFirst: true)
    }

    func testProductionBorderlessDiskCachedColdPreparationFirstSwitchTargetLayout() async throws {
        try await measureCachedSwitch(borderless: true, diskFirst: true, coldPreparation: true)
    }

    func testProductionBorderlessDiskCachedFirstTreeSwitchTargetLayout() async throws {
        try await measureCachedSwitch(borderless: true, tree: true, diskFirst: true, coldPreparation: true)
    }
}
