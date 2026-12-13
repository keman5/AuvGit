import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

final class ComparisonLineGutter: NSView {
    var navigationHighlightRect: NSRect? { didSet { needsDisplay = true } }
    weak var text: NSTextView?
    weak var scroll: NSScrollView?
    private var content = ""
    var starts = [0]
    var contentLength = 0
    var lineBackgrounds: [Int: NSColor] = [:]
    var searchLines = Set<Int>()
    var changedLines = Set<Int>()
    var firstLine = 1
    var showsLineNumbers = true
    var conflictBlocks: [ConflictDraft.Block] = []
    var selectedConflict = 0
    var lineSigns: [Int: Bool] = [:]
    var additionColor: NSColor = .systemGreen
    var deletionColor: NSColor = .systemRed
    private var codeFont: NSFont { text?.font ?? .monospacedSystemFont(ofSize: 12, weight: .regular) }
    var signWidth: CGFloat { ComparisonEditorMetrics.signWidth(codeFont: codeFont) }
    var preferredWidth: CGFloat {
        ComparisonEditorMetrics.gutterWidth(firstLine: firstLine, lineCount: starts.count, codeFont: codeFont, showsNumbers: showsLineNumbers)
    }
    func setContent(_ value: String) {
        guard !FileText.matches(content, value) else { return }
        content = value
        starts = [0]
        contentLength = 0
        for (index, unit) in value.utf16.enumerated() {
            contentLength = index + 1
            if unit == 10 { starts.append(index + 1) }
        }
    }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: bounds).addClip()
        NSColor.controlBackgroundColor.blended(withFraction: 0.45, of: .windowBackgroundColor)?.setFill()
        bounds.intersection(dirtyRect).fill()
        guard let text, let scroll, let layout = text.layoutManager, let container = text.textContainer else { return }
        let visible = scroll.contentView.bounds
        for (index, block) in conflictBlocks.enumerated() {
            guard block.range.location < text.string.utf16.count else { continue }
            if let blockRect = ConflictVisualStyle.rect(block.range, in: text, layout: layout) {
                let gutterRect = NSRect(x: 0, y: blockRect.minY - visible.minY, width: bounds.width, height: blockRect.height)
                ConflictVisualStyle.fill(.systemOrange, emphasis: index == selectedConflict ? 0.20 : 0.11).setFill()
                gutterRect.intersection(bounds).fill()
                for section in ConflictVisualStyle.sections(block, in: text.string) {
                    guard let sectionRect = ConflictVisualStyle.rect(section.0, in: text, layout: layout) else { continue }
                    ConflictVisualStyle.fill(section.1, emphasis: index == selectedConflict ? 0.22 : 0.15).setFill()
                    NSRect(x: 0, y: sectionRect.minY - visible.minY, width: bounds.width, height: sectionRect.height).intersection(bounds).fill()
                }
                NSColor.systemOrange.withAlphaComponent(index == selectedConflict ? 0.95 : 0.5).setFill()
                NSRect(x: bounds.width - 3, y: gutterRect.minY, width: 3, height: gutterRect.height).intersection(bounds).fill()
            }

        }

        if let highlight = navigationHighlightRect {
            let area = NSRect(x: 0, y: highlight.minY - visible.minY, width: bounds.width, height: highlight.height)
            NSColor.systemOrange.withAlphaComponent(0.22).setFill(); area.intersection(bounds).fill()
            NSColor.systemOrange.withAlphaComponent(0.85).setStroke(); NSBezierPath(rect: area.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
        let inset = text.textContainerInset
        let glyphs = layout.glyphRange(forBoundingRect: NSRect(x: 0, y: visible.minY - inset.height, width: visible.width, height: visible.height), in: container)
        let content = text.string as NSString
        let codeFont = text.font ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let numberFont = DiffVisualStyle.lineNumberFont(codeSize: codeFont.pointSize)
        let baselineOffset = codeFont.ascender - numberFont.ascender
        let attrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: DiffVisualStyle.lineNumberColor]
        let signWidth = ComparisonEditorMetrics.signWidth(codeFont: codeFont)
        guard layout.numberOfGlyphs > 0 else {
            let y = inset.height - visible.minY
            var numberAttributes = attrs
            if let native = text as? ComparisonTextView, native.highlightCurrentLine {
                let focused = native.currentLineFocused
                NSColor.selectedTextBackgroundColor.withAlphaComponent(focused ? 0.24 : 0.12).setFill()
                NSRect(x: 0, y: y, width: bounds.width, height: layout.defaultLineHeight(for: codeFont)).intersection(bounds).fill()
                numberAttributes[.font] = NSFont.monospacedDigitSystemFont(ofSize: numberFont.pointSize, weight: focused ? .semibold : .medium)
                numberAttributes[.foregroundColor] = focused ? NSColor.labelColor : DiffVisualStyle.lineNumberColor
            }
            if showsLineNumbers {
                let label = "\(firstLine)" as NSString
                label.draw(at: NSPoint(x: bounds.width - label.size(withAttributes: numberAttributes).width - signWidth - 3, y: y + baselineOffset), withAttributes: numberAttributes)
            }
            return
        }
        // Selection lines are fixed for the whole draw; resolving them per
        // visible fragment would rescan every line start each time.
        func lineIndex(atUTF16 location: Int) -> Int {
            var lower = 0
            var upper = starts.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if starts[middle] <= location { lower = middle + 1 } else { upper = middle }
            }
            return max(lower - 1, 0)
        }
        let selectedLine = lineIndex(atUTF16: text.selectedRange().location)
        let selectionEnd = text.selectedRange().length > 0 ? NSMaxRange(text.selectedRange()) - 1 : text.selectedRange().location
        let lastSelectedLine = lineIndex(atUTF16: selectionEnd)
        layout.enumerateLineFragments(forGlyphRange: glyphs) { rect, used, _, glyphRange, _ in
            let character = layout.characterIndexForGlyph(at: glyphRange.location)
            var lower = 0
            var upper = self.starts.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if self.starts[middle] <= character { lower = middle + 1 } else { upper = middle }
            }
            let line = max(lower, 1) - 1
            let y = rect.minY + inset.height - visible.minY
            if let color = self.lineBackgrounds[line] {
                color.setFill()
                NSRect(x: 0, y: y, width: self.bounds.width, height: used.height).intersection(self.bounds).fill()
            }
            if self.searchLines.contains(line) {
                NSColor.systemYellow.withAlphaComponent(0.45).setFill()
                NSRect(x: 0, y: y, width: self.bounds.width, height: used.height).intersection(self.bounds).fill()
            }
            let current = (selectedLine...lastSelectedLine).contains(line) && (text as? ComparisonTextView)?.highlightCurrentLine == true
            let focused = (text as? ComparisonTextView)?.currentLineFocused == true
            if current {
                NSColor.selectedTextBackgroundColor.withAlphaComponent(focused ? 0.24 : 0.12).setFill()
                NSRect(x: 0, y: y, width: self.bounds.width, height: used.height).intersection(self.bounds).fill()
            }
            if character == 0 || (character <= content.length && content.character(at: character - 1) == 10) {
                if self.showsLineNumbers {
                    let label = "\(self.firstLine + line)" as NSString
                    var numberAttributes = attrs
                    if current {
                        numberAttributes[.font] = NSFont.monospacedDigitSystemFont(ofSize: numberFont.pointSize, weight: focused ? .semibold : .medium)
                        numberAttributes[.foregroundColor] = focused ? NSColor.labelColor : DiffVisualStyle.lineNumberColor
                    }
                    label.draw(at: NSPoint(x: self.bounds.width - label.size(withAttributes: numberAttributes).width - signWidth - 3, y: y + baselineOffset), withAttributes: numberAttributes)
                }
                if let addition = self.lineSigns[line] {
                    (addition ? self.additionColor : self.deletionColor).setStroke()
                    ComparisonEditorMetrics.signPath(addition: addition,
                        center: NSPoint(x: self.bounds.width - signWidth / 2, y: y + codeFont.ascender * 0.55),
                        codeSize: codeFont.pointSize).stroke()
                }
            }
        }
        if content.length == 0 || content.character(at: content.length - 1) == 10 {
            let rect = layout.extraLineFragmentRect
            let y = rect.minY + inset.height - visible.minY
            if y >= -20 && y <= bounds.height {
                var numberAttributes = attrs
                if text.selectedRange().location == content.length, let native = text as? ComparisonTextView, native.highlightCurrentLine {
                    let focused = native.currentLineFocused
                    NSColor.selectedTextBackgroundColor.withAlphaComponent(focused ? 0.24 : 0.12).setFill()
                    NSRect(x: 0, y: y, width: bounds.width, height: rect.height).intersection(bounds).fill()
                    numberAttributes[.font] = NSFont.monospacedDigitSystemFont(ofSize: numberFont.pointSize, weight: focused ? .semibold : .medium)
                    numberAttributes[.foregroundColor] = focused ? NSColor.labelColor : DiffVisualStyle.lineNumberColor
                }
                if showsLineNumbers {
                    let label = "\(firstLine + starts.count - 1)" as NSString
                    label.draw(at: NSPoint(x: bounds.width - label.size(withAttributes: numberAttributes).width - signWidth - 3, y: y + baselineOffset), withAttributes: numberAttributes)
                }
            }
        }
    }
}
