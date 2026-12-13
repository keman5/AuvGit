import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension DiffTextSurface.Coordinator {
    func alignWrappedRows() {
        guard !aligning, scrolls.allSatisfy({ ($0 as? ComparisonOverviewScrollView)?.isUpdatingGeometry != true }) else { return }
        let widths = scrolls.map { $0.contentSize.width }
        guard widths.allSatisfy({ $0 > 2 * 8 }) else { return }
        guard lastAlignedSignature != signature || lastAlignedWidths != widths || lastAlignedWrap != wraps else { return }
        lastAlignedSignature = signature; lastAlignedWidths = widths; lastAlignedWrap = wraps
        let positions = scrolls.map { $0.contentView.bounds.origin }
        aligning = true
        defer {
            for (scroll, position) in zip(scrolls, positions) {
                var bounds = scroll.contentView.bounds; bounds.origin = position
                scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(bounds).origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            aligning = false; refreshOverviews()
        }
        let views = scrolls.compactMap { $0.documentView as? NSTextView }
        guard split, views.count == 2 else { return }
        if wraps != true {
            for (index, view) in views.enumerated() {
                if let storage = view.textStorage {
                    var spacing: [(NSRange, NSMutableParagraphStyle)] = []
                    storage.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                        guard let style = value as? NSParagraphStyle, style.paragraphSpacing != 0,
                              let paragraph = style.mutableCopy() as? NSMutableParagraphStyle else { return }
                        paragraph.paragraphSpacing = 0
                        spacing.append((range, paragraph))
                    }
                    if !spacing.isEmpty {
                        storage.beginEditing()
                        for (range, paragraph) in spacing { storage.addAttribute(.paragraphStyle, value: paragraph, range: range) }
                        storage.endEditing()
                    }
                }
                view.sizeToFit(); view.setFrameOrigin(.zero)
                view.setFrameSize(NSSize(width: max(view.frame.width, scrolls[index].contentSize.width), height: view.frame.height))
            }
            return
        }
        var rows: [[NSRange]] = []
        for (index, view) in views.enumerated() {
            if wraps == true {
                view.setFrameSize(NSSize(width: scrolls[index].contentSize.width, height: view.frame.height))
                view.textContainer?.containerSize.width = max(1, scrolls[index].contentSize.width - 2 * view.textContainerInset.width)
            }
            let source = view.string as NSString
            var ranges: [NSRange] = [], offset = 0
            view.textStorage?.beginEditing()
            while offset < source.length {
                let range = source.lineRange(for: NSRange(location: offset, length: 0))
                ranges.append(range); offset = NSMaxRange(range)
                if let existing = view.textStorage?.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle, existing.paragraphSpacing != 0,
                   let paragraph = existing.mutableCopy() as? NSMutableParagraphStyle {
                    paragraph.paragraphSpacing = 0
                    view.textStorage?.addAttribute(.paragraphStyle, value: paragraph, range: range)
                }
            }
            view.textStorage?.endEditing()
            view.layoutManager?.ensureLayout(for: view.textContainer!)
            rows.append(ranges)
        }
        guard rows[0].count == rows[1].count else { return }
        let heights = views.enumerated().map { column, view in
            rows[column].map { range -> CGFloat in
                guard let layout = view.layoutManager, let container = view.textContainer else { return 0 }
                let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                return layout.boundingRect(forGlyphRange: glyphs, in: container).height
            }
        }
        views.forEach { $0.textStorage?.beginEditing() }
        for row in rows[0].indices {
            let height = max(heights[0][row], heights[1][row])
            for column in 0..<2 {
                let range = rows[column][row], view = views[column]
                guard let style = view.textStorage?.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle,
                      let paragraph = style.mutableCopy() as? NSMutableParagraphStyle else { continue }
                paragraph.paragraphSpacing = max(0, height - heights[column][row])
                guard paragraph.paragraphSpacing != style.paragraphSpacing else { continue }
                view.textStorage?.addAttribute(.paragraphStyle, value: paragraph, range: range)
            }
        }
        views.forEach { $0.textStorage?.endEditing() }
        for (index, view) in views.enumerated() {
            view.layoutManager?.ensureLayout(for: view.textContainer!); view.sizeToFit(); view.setFrameOrigin(.zero)
            view.setFrameSize(NSSize(width: wraps == true ? scrolls[index].contentSize.width : max(view.frame.width, scrolls[index].contentSize.width), height: view.frame.height))
        }
    }
}
