import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension DiffTextSurface.Coordinator {
    func synchronizeScroll(from source: NSScrollView) {
        guard !syncing, !aligning, (source as? ComparisonOverviewScrollView)?.isUpdatingGeometry != true, synchronized || wraps == false else { return }
        syncing = true; defer { syncing = false }
        // Elastic bounds lie outside the document. Forward only the legal
        // document position, and constrain it independently for each pane.
        let sourcePosition = source.contentView.constrainBoundsRect(source.contentView.bounds).origin
        for target in scrolls where target !== source && !target.isHidden {
            var bounds = target.contentView.bounds
            if wraps == false { bounds.origin.x = sourcePosition.x }
            if synchronized { bounds.origin.y = sourcePosition.y }
            let position = target.contentView.constrainBoundsRect(bounds).origin
            guard abs(position.x - target.contentView.bounds.minX) > 0.01
                    || abs(position.y - target.contentView.bounds.minY) > 0.01 else { continue }
            target.contentView.scroll(to: position)
            target.reflectScrolledClipView(target.contentView)
        }
    }
    func currentChangeTargets() -> ComparisonChangeTargets {
        let view = changeActiveText ?? (scrolls.first?.documentView as? NSTextView)
        let column = scrolls.firstIndex(where: { $0.documentView === view }) ?? 0
        let ranges = hunkRanges.compactMap { $0.indices.contains(column) ? $0[column].location..<NSMaxRange($0[column]) : nil }
        return ComparisonChangeTargets(ranges: ranges, position: view?.selectedRange().location ?? 0, selected: changeSelectedHunk)
    }
    func scheduleChangeTargets() {
        guard !changeUpdateScheduled else { return }; changeUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }; self.changeUpdateScheduled = false
            self.changeCommands?.updateChangeTargets(self.currentChangeTargets())
        }
    }
    func navigateChange(forward: Bool) {
        guard let index = currentChangeTargets().target(forward: forward), hunkRanges.indices.contains(index) else { scheduleChangeTargets(); return }
        let column = scrolls.firstIndex(where: { $0.documentView === changeActiveText }) ?? 0
        selectingChange = true; changeSelectedHunk = index
        lastHunk = index; navigate(column: column, range: hunkRanges[index][column])
        selectingChange = false; scheduleChangeTargets()
    }
    func highlightCurrentRow(in active: NSTextView) {
        changeActiveText = active
        if !selectingChange { changeSelectedHunk = nil }
        scheduleChangeTargets()
        guard let sourceIndex = scrolls.firstIndex(where: { $0.documentView === active }) else { return }
        let string = active.string as NSString
        let location = min(active.selectedRange().location, max(0, string.length - 1))
        var row = 0, offset = 0
        while offset < location {
            let next = NSMaxRange(string.lineRange(for: NSRange(location: offset, length: 0)))
            if next > location { break }; row += 1; offset = next
        }
        for (index, scroll) in scrolls.enumerated() {
            guard let view = scroll.documentView as? ReadOnlyDiffTextView else { continue }
            view.highlightedRow = index == sourceIndex || split ? row : nil
            view.needsDisplay = true
        }
    }
    /// Explicit navigation always moves both aligned documents, independently of manual scroll preferences.
    func navigate(column: Int, range: NSRange) {
        guard scrolls.indices.contains(column), let view = scrolls[column].documentView as? NSTextView,
              NSMaxRange(range) <= (view.string as NSString).length else { return }
        syncing = true
        var missing = NSRange()
        let isMissing = range.length > 0 && view.textStorage?.attribute(.auvGitDiffMissingRowColor, at: range.location, longestEffectiveRange: &missing, in: NSRange(location: 0, length: view.textStorage?.length ?? 0)) != nil && NSMaxRange(missing) >= NSMaxRange(range)
        view.setSelectedRange(isMissing ? NSRange(location: range.location, length: 0) : range)
        view.scrollRangeToVisible(range)
        let y = scrolls[column].contentView.bounds.origin.y
        for scroll in scrolls where !scroll.isHidden {
            scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.origin.x, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        syncing = false
        highlightCurrentRow(in: view)
    }
    func refreshOverviews() {
        for (column, scroll) in scrolls.enumerated() {
            guard let scroll = scroll as? ComparisonOverviewScrollView, let view = scroll.documentView as? NSTextView,
                  let layout = view.layoutManager, let container = view.textContainer else { continue }
            layout.ensureLayout(for: container)
            let height = max(1, view.bounds.height)
            let textLength = view.textStorage?.length ?? 0
            scroll.overview.markers = hunkRanges.enumerated().map { index, ranges in
                let range = ranges[column]
                let location = min(range.location, max(0, textLength - 1))
                let glyph = layout.numberOfGlyphs > 0 ? layout.glyphIndexForCharacter(at: location) : 0
                let rect = layout.numberOfGlyphs > 0 ? layout.lineFragmentRect(forGlyphAt: min(glyph, layout.numberOfGlyphs - 1), effectiveRange: nil) : .zero
                let end = min(max(location, NSMaxRange(range) - 1), max(0, textLength - 1))
                let last = layout.numberOfGlyphs > 0 ? layout.glyphIndexForCharacter(at: end) : 0
                let bottom = layout.numberOfGlyphs > 0 ? layout.lineFragmentRect(forGlyphAt: min(last, layout.numberOfGlyphs - 1), effectiveRange: nil).maxY : rect.maxY
                return ComparisonOverviewMarker(lower: min(1, Double((rect.minY + view.textContainerInset.height) / height)), upper: min(1, Double((bottom + view.textContainerInset.height) / height)), kind: self.hunkKinds.indices.contains(index) ? self.hunkKinds[index] : .modification, index: index)
            }
            scroll.overview.onNavigate = { [weak self] fraction in
                guard let self else { return }
                let point = NSPoint(x: 0, y: max(0, CGFloat(fraction) * height - view.textContainerInset.height))
                let glyph = layout.glyphIndex(for: point, in: container)
                let character = fraction == 1 ? textLength : layout.numberOfGlyphs > 0 ? layout.characterIndexForGlyph(at: min(glyph, layout.numberOfGlyphs - 1)) : 0
                self.navigate(column: column, range: NSRange(location: character, length: 0))
            }
            scroll.overview.onSelect = { [weak self] index in
                guard let self, self.hunkRanges.indices.contains(index) else { return }
                self.navigate(column: column, range: self.hunkRanges[index][column])
            }
        }
    }
}
