import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

/// Paints behind text using TextKit geometry, including wrapped and empty lines.
@MainActor
enum ConflictVisualStyle {
    static func fill(_ color: NSColor, emphasis: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            color.withAlphaComponent(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? emphasis + 0.08 : emphasis)
        }
    }
    static func rect(_ range: NSRange, in text: NSTextView, layout: NSLayoutManager) -> NSRect? {
        guard range.length > 0, range.location < text.string.utf16.count, layout.numberOfGlyphs > 0 else { return nil }
        let first = layout.glyphIndexForCharacter(at: range.location)
        let last = layout.glyphIndexForCharacter(at: min(NSMaxRange(range) - 1, text.string.utf16.count - 1))
        let top = layout.lineFragmentUsedRect(forGlyphAt: first, effectiveRange: nil).minY
        let bottom = layout.lineFragmentUsedRect(forGlyphAt: last, effectiveRange: nil).maxY
        return NSRect(x: 0, y: top + text.textContainerInset.height, width: text.bounds.width, height: bottom - top)
    }
    static func sections(_ block: ConflictDraft.Block, in string: String) -> [(NSRange, NSColor)] {
        let source = string as NSString
        let opening = source.lineRange(for: NSRange(location: block.range.location, length: 0))
        let oursStart = NSMaxRange(opening)
        var dividerStart = oursStart + block.ours.utf16.count
        if let base = block.base {
            let baseMarker = source.lineRange(for: NSRange(location: dividerStart, length: 0))
            dividerStart = NSMaxRange(baseMarker) + base.utf16.count
        }
        guard dividerStart < source.length else { return [] }
        let divider = source.lineRange(for: NSRange(location: dividerStart, length: 0))
        return [(NSRange(location: oursStart, length: block.ours.utf16.count), .systemBlue),
                (NSRange(location: NSMaxRange(divider), length: block.theirs.utf16.count), .systemPurple)]
    }
}

@MainActor
final class ComparisonTextView: UndoableComparisonTextView {
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); setAccessibilityHelp(NativeFocusNavigation.editorHelp) }
    override func keyDown(with event: NSEvent) {
        if NativeFocusNavigation.leaveEditor(event, from: self) { return }
        super.keyDown(with: event)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        ComparisonCaret.draw(in: self, dirtyRect: dirtyRect)
    }
    override var shouldDrawInsertionPoint: Bool {
        isEditable ? super.shouldDrawInsertionPoint : ComparisonCaret.shouldDraw(in: self)
    }
    var navigationHighlightRect: NSRect? { didSet { needsDisplay = true } }
    var highlightCurrentLine = true
    var focusChanged: (() -> Void)?
    var currentLineFocused: Bool { window?.isKeyWindow == true && window?.firstResponder === self }
    override func becomeFirstResponder() -> Bool { let accepted = super.becomeFirstResponder(); updateInsertionPointStateAndRestartTimer(true); needsDisplay = true; focusChanged?(); return accepted }
    override func resignFirstResponder() -> Bool { let accepted = super.resignFirstResponder(); needsDisplay = true; DispatchQueue.main.async { [weak self] in self?.focusChanged?() }; return accepted }
    var conflictBlocks: [ConflictDraft.Block] = []
    var selectedConflict = 0
    var missingLineAnchors: [Int: NSColor] = [:]
    var searchMatches: [NSRange] = [] { didSet { needsDisplay = true } }
    var lineBackgrounds: [Int: NSColor] = [:] { didSet { needsDisplay = true } }
    func missingChangeY(at line: Int) -> CGFloat {
        guard line > 0, let layout = layoutManager, let container = textContainer else { return ComparisonEditorMetrics.textInset.height }
        let source = string as NSString
        var offset = 0
        for _ in 0..<(line - 1) where offset < source.length { offset = NSMaxRange(source.lineRange(for: NSRange(location: offset, length: 0))) }
        guard offset < source.length else { return layout.usedRect(for: container).maxY + textContainerInset.height }
        let range = source.lineRange(for: NSRange(location: offset, length: 0))
        var end = NSMaxRange(range) - 1
        while end > offset, source.character(at: end) == 10 || source.character(at: end) == 13 { end -= 1 }
        let glyph = layout.glyphIndexForCharacter(at: end)
        return layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).maxY + textContainerInset.height
    }
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        drawChangeBackgrounds(in: rect, width: bounds.width)
        ComparisonSearchHighlight.draw(searchMatches, in: self, dirtyRect: rect)
        drawInteractionBackgrounds(in: rect)
    }
    func drawChangeBackgrounds(in rect: NSRect, width: CGFloat) {
        if let layoutManager, let textContainer, !lineBackgrounds.isEmpty {
            let content = string as NSString
            let glyphs = layoutManager.glyphRange(forBoundingRect: rect.offsetBy(dx: -textContainerInset.width, dy: -textContainerInset.height), in: textContainer)
            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { fragment, used, _, range, _ in
                let start = content.lineRange(for: NSRange(location: layoutManager.characterIndexForGlyph(at: range.location), length: 0)).location
                guard let color = self.lineBackgrounds[start] else { return }
                color.setFill()
                NSRect(x: 0, y: fragment.minY + self.textContainerInset.height, width: width, height: used.height).intersection(rect).fill()
            }
        }
        for (line, color) in missingLineAnchors {
            color.setFill()
            NSRect(x: 0, y: missingChangeY(at: line), width: width, height: 1).intersection(rect).fill()
        }
        if let layoutManager {
            for (index, block) in conflictBlocks.enumerated() {
                guard var blockRect = ConflictVisualStyle.rect(block.range, in: self, layout: layoutManager), blockRect.intersects(rect) else { continue }
                blockRect.size.width = width
                let selected = index == selectedConflict
                ConflictVisualStyle.fill(.systemOrange, emphasis: selected ? 0.20 : 0.11).setFill()
                blockRect.intersection(rect).fill()
                // The marker and content offsets are real UTF-16 positions; drawing never changes the draft.
                for section in ConflictVisualStyle.sections(block, in: string) {
                    guard var sectionRect = ConflictVisualStyle.rect(section.0, in: self, layout: layoutManager) else { continue }
                    sectionRect.size.width = width
                    ConflictVisualStyle.fill(section.1, emphasis: selected ? 0.22 : 0.15).setFill()
                    sectionRect.intersection(rect).fill()
                }
            }
        }
    }
    private func drawInteractionBackgrounds(in rect: NSRect) {
        if let layoutManager {
            for (index, block) in conflictBlocks.enumerated() {
                guard let blockRect = ConflictVisualStyle.rect(block.range, in: self, layout: layoutManager), blockRect.intersects(rect) else { continue }
                let selected = index == selectedConflict
                NSColor.systemOrange.withAlphaComponent(selected ? 0.95 : 0.50).setFill()
                NSRect(x: visibleRect.minX, y: blockRect.minY, width: selected ? 4 : 2, height: blockRect.height).intersection(rect).fill()
                if selected {
                    NSColor.systemOrange.withAlphaComponent(0.80).setStroke()
                    let border = NSBezierPath(rect: blockRect.insetBy(dx: 0.5, dy: 0.5))
                    border.lineWidth = 1
                    border.stroke()
                }
            }
        }
        if var highlight = navigationHighlightRect {
            highlight.size.width = bounds.width
            NSColor.systemOrange.withAlphaComponent(0.22).setFill(); highlight.intersection(rect).fill()
            NSColor.systemOrange.withAlphaComponent(0.85).setStroke()
            NSBezierPath(rect: highlight.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
        guard highlightCurrentLine, let layoutManager else { return }
        let source = string as NSString
        let character = min(selectedRange().location, source.length)
        var line: NSRect
        if layoutManager.numberOfGlyphs == 0 || (character == source.length && source.length > 0 && source.character(at: source.length - 1) == 10) {
            line = layoutManager.extraLineFragmentRect
            if line.height == 0 { line.size.height = layoutManager.defaultLineHeight(for: font ?? .monospacedSystemFont(ofSize: 12, weight: .regular)) }
        } else {
            let paragraph = source.lineRange(for: NSRange(location: min(character, max(0, source.length - 1)), length: min(selectedRange().length, max(0, source.length - character))))
            let first = layoutManager.glyphIndexForCharacter(at: paragraph.location)
            let last = layoutManager.glyphIndexForCharacter(at: max(paragraph.location, NSMaxRange(paragraph) - 1))
            let top = layoutManager.lineFragmentUsedRect(forGlyphAt: first, effectiveRange: nil)
            let bottom = layoutManager.lineFragmentUsedRect(forGlyphAt: last, effectiveRange: nil)
            line = NSRect(x: 0, y: top.minY, width: bounds.width, height: bottom.maxY - top.minY)
        }
        line.origin.y += textContainerInset.height
        line.origin.x = 0; line.size.width = bounds.width
        NSColor.selectedTextBackgroundColor.withAlphaComponent(currentLineFocused ? 0.24 : 0.12).setFill()
        line.intersection(rect).fill()
    }
    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if !isEditable { updateInsertionPointStateAndRestartTimer(true) }
        needsDisplay = true
    }
    var blockMenu: ((Int) -> [(String, () -> Void)])?
    private var actions: [() -> Void] = []
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        guard let layoutManager, let textContainer else { return menu }
        let point = convert(event.locationInWindow, from: nil)
        let glyph = layoutManager.glyphIndex(for: NSPoint(x: point.x - textContainerInset.width, y: point.y - textContainerInset.height), in: textContainer)
        let character = layoutManager.numberOfGlyphs == 0 ? 0 : layoutManager.characterIndexForGlyph(at: min(glyph, layoutManager.numberOfGlyphs - 1))
        let line = string.utf16.prefix(character).filter { $0 == 10 }.count
        if selectedRange().length == 0 { setSelectedRange(NSRange(location: character, length: 0)) }
        let choices = blockMenu?(line) ?? []
        actions = choices.map { $0.1 }
        if !choices.isEmpty { menu.addItem(.separator()) }
        for (index, choice) in choices.enumerated() {
            let item = NSMenuItem(title: choice.0, action: #selector(acceptBlock(_:)), keyEquivalent: "")
            item.target = self; item.tag = index; menu.addItem(item)
        }
        return menu
    }
    @objc private func acceptBlock(_ sender: NSMenuItem) { if actions.indices.contains(sender.tag) { actions[sender.tag]() } }
}
