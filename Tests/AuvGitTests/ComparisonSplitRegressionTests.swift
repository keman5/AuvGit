import XCTest
import AppKit
@testable import AuvGit

@MainActor
final class ComparisonSplitRegressionTests: XCTestCase {
    /// A document whose second column never got a text view must not enter
    /// the detached-document cache: restoring it would index past the
    /// cached views when the next surface activates the same key.
    func testIncompleteDiffDocumentIsNotCachedForRestore() {
        _ = NSApplication.shared
        DiffTextSurface.Coordinator.clearDocumentCache()
        defer { DiffTextSurface.Coordinator.clearDocumentCache() }
        func key(_ identity: String) -> DiffTextSurface.Coordinator.DocumentKey {
            .init(source: identity, identity: identity, languagePath: "a.txt", style: "fixture",
                  split: true, dark: false, lineNumbers: true, fontSize: 12, wraps: false)
        }
        let incomplete = DiffTextSurface.Coordinator()
        let withView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        withView.documentView = NSTextView()
        incomplete.scrolls = [withView, NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))]
        XCTAssertFalse(incomplete.activateDocument(key("a")))
        XCTAssertFalse(incomplete.activateDocument(key("b")))

        let restored = DiffTextSurface.Coordinator()
        for _ in 0..<2 {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            scroll.documentView = NSTextView()
            restored.scrolls.append(scroll)
        }
        XCTAssertFalse(restored.activateDocument(key("a")),
                       "Incomplete documents must be rebuilt, not restored")
    }

    /// Reveal requests clamp to the document instead of indexing the
    /// gutter's line starts with a negative line.
    func testRevealLineClampsNegativeLine() {
        _ = NSApplication.shared
        let column = ComparisonEditorColumn(id: "worktree", title: "a.txt", text: "one\ntwo\n", isEditable: true, message: nil)
        let model = ComparisonEditor(columns: [column], wrapLines: false, showLineNumbers: true,
                                     synchronizeScroll: true, search: "", navigation: 0,
                                     changeNavigation: 0, onEdit: { _, _ in })
        let coordinator = ComparisonEditor.Coordinator(model)
        let pane = ComparisonPane(column: column)
        pane.text.string = column.text
        pane.gutter.setContent(column.text)
        coordinator.panes = [pane]
        coordinator.revealLine(pane, line: -5)
        XCTAssertEqual(pane.text.selectedRange().location, 0)
        coordinator.revealLine(pane, line: 99)
        XCTAssertEqual(pane.text.selectedRange().location, 8)
    }
}
