import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

final class AlignedDiffStackView: NSStackView {
    var onResize: (() -> Void)?
    private var lastSize: NSSize = .zero
    override func layout() {
        super.layout()
        guard lastSize != bounds.size else { return }
        lastSize = bounds.size
        onResize?()
    }
}

extension NSAttributedString.Key {
    static let auvGitDiffRowBackground = NSAttributedString.Key("AuvGitDiffRowBackground")
    static let auvGitDiffDecoration = NSAttributedString.Key("AuvGitDiffDecoration")
    static let auvGitDiffMissingRowColor = NSAttributedString.Key("AuvGitDiffMissingRowColor")
}

/// The attributed preview contains visual gutters, but copying returns selected code.
final class ReadOnlyDiffTextView: NSTextView {
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); setAccessibilityHelp(NativeFocusNavigation.editorHelp) }
    override func keyDown(with event: NSEvent) {
        if NativeFocusNavigation.leaveEditor(event, from: self) { return }
        super.keyDown(with: event)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        ComparisonCaret.draw(in: self, dirtyRect: dirtyRect)
        drawMissingRows(in: dirtyRect)
    }
    override var shouldDrawInsertionPoint: Bool { ComparisonCaret.shouldDraw(in: self) }
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        updateInsertionPointStateAndRestartTimer(true)
        needsDisplay = true
        return accepted
    }
    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        needsDisplay = true
        return accepted
    }
    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        updateInsertionPointStateAndRestartTimer(true)
        needsDisplay = true
    }
    var searchMatches: [NSRange] = [] { didSet { needsDisplay = true } }
    var highlightedRow: Int?
    private func drawMissingRows(in rect: NSRect) {
        guard let storage = textStorage, let layout = layoutManager, let container = textContainer, storage.length > 0 else { return }
        let origin = textContainerOrigin
        let glyphs = layout.glyphRange(forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
        let visible = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        storage.enumerateAttribute(.auvGitDiffMissingRowColor, in: visible) { value, range, _ in
            guard let color = value as? NSColor else { return }
            var block = NSRange()
            _ = storage.attribute(.auvGitDiffMissingRowColor, at: range.location, longestEffectiveRange: &block, in: NSRange(location: 0, length: storage.length))
            let glyph = layout.glyphIndexForCharacter(at: block.location)
            let y = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + origin.y
            color.setFill()
            NSRect(x: 0, y: y, width: self.bounds.width, height: 1).intersection(rect).fill()
        }
    }
    override func drawBackground(in rect: NSRect) {
        defer { ComparisonSearchHighlight.draw(searchMatches, in: self, dirtyRect: rect) }
        super.drawBackground(in: rect)
        guard let storage = textStorage, let layout = layoutManager, let container = textContainer, storage.length > 0 else { return }
        let origin = textContainerOrigin
        let glyphs = layout.glyphRange(forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
        let visible = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let source = storage.string as NSString
        storage.enumerateAttribute(.auvGitDiffRowBackground, in: visible) { value, range, _ in
            guard let color = value as? NSColor else { return }
            var offset = range.location
            while offset < NSMaxRange(range) {
                let line = source.lineRange(for: NSRange(location: offset, length: 0))
                let lineGlyphs = layout.glyphRange(forCharacterRange: line, actualCharacterRange: nil)
                let bounds = layout.boundingRect(forGlyphRange: lineGlyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
                color.setFill()
                NSRect(x: 0, y: bounds.minY, width: self.bounds.width, height: bounds.height).intersection(rect).fill()
                offset = NSMaxRange(line)
            }
        }
        if let highlightedRow {
            var row = 0, offset = 0
            while offset < storage.length {
                let line = source.lineRange(for: NSRange(location: offset, length: 0))
                if row == highlightedRow {
                    if storage.attribute(.auvGitDiffMissingRowColor, at: offset, effectiveRange: nil) != nil { break }
                    let glyphs = layout.glyphRange(forCharacterRange: line, actualCharacterRange: nil)
                    let bounds = layout.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
                    NSColor.controlAccentColor.withAlphaComponent(0.10).setFill()
                    NSRect(x: 0, y: bounds.minY, width: self.bounds.width, height: bounds.height).intersection(rect).fill()
                    break
                }
                offset = NSMaxRange(line); row += 1
            }
        }
    }
    override func copy(_ sender: Any?) {
        guard let storage = textStorage else { super.copy(sender); return }
        let selection = selectedRange()
        guard selection.length > 0, NSMaxRange(selection) <= storage.length else { return }
        let source = storage.string as NSString
        var value = ""
        storage.enumerateAttribute(.auvGitDiffDecoration, in: selection) { decoration, range, _ in
            if decoration as? Bool != true { value += source.substring(with: range) }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

/// Parsing and signatures are independent of search/caret/display changes.
@MainActor final class ComparisonPatchCache: ObservableObject {
    private var source: String?
    private var pages: [ParsedDiff] = []
    @Published private(set) var index = 0
    var count: Int { pages.count }
    func select(_ page: Int) {
        if pages.indices.contains(page) { index = page }
    }
    func value(for text: String) -> ParsedDiff? {
        source == text ? pages[index] : nil
    }
    func load(_ text: String) async {
        guard source != text else { return }
        let task = Task.detached(priority: .userInitiated) {
            try DiffParser.parse(text).previewPages()
        }
        let result = await withTaskCancellationHandler {
            try? await task.value
        } onCancel: { task.cancel() }
        guard let result, !Task.isCancelled else { return }
        source = text
        pages = result
        index = 0
    }
}
