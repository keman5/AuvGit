import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension ComparisonEditor.Coordinator {
    func alignDisplay() {
        guard !analyzingEdit, !aligning, !panes.isEmpty, panes.allSatisfy({ !$0.scroll.isUpdatingGeometry && ($0.scroll.isHidden || $0.scroll.contentView.bounds.width > ComparisonEditorMetrics.minimumTextViewportWidth) }) else { return }
        let origins = panes.map { $0.scroll.contentView.bounds.origin }
        let sourceIndex = panes.firstIndex(where: { $0.id == scrollSourceID }) ?? panes.firstIndex(where: { $0.text === active }) ?? 0
        let sharedY = origins[sourceIndex].y
        aligning = true
        defer {
            restoreCachedViewport()
            aligning = false
            if geometrySignature() != alignmentGeometry { scheduleAlignment() }
            else { scrollToInitialChangeIfReady() }
        }
        // Apply rail/gutter constraints before measuring wrapped line fragments.
        split?.layoutSubtreeIfNeeded()
        panes.forEach { $0.prepareTextGeometry() }
        let texts = paneTexts()
        let geometry = geometrySignature()
        guard !FileText.matches(texts, alignedTexts) || geometry != alignmentGeometry else { return }
        alignedTexts = texts
        alignmentGeometry = geometry
        let baseline = model.resolver != nil ? (panes.firstIndex(where: { $0.id == "worktree" }) ?? 0) : 0
        let alignment = currentAlignment(texts, baseline: baseline)
        var naturalLayoutsMeasured: Set<String> = []
        let heights = panes.enumerated().map { index, pane -> [Double] in
            let naturalGeometry = "\(model.wrapLines)|\(model.fontName)|\(model.fontSize)|\(model.tabWidth)|" + (model.wrapLines ? String(describing: pane.text.textContainer?.containerSize.width) : "unwrapped")
            if let cached = naturalLayouts[pane.id], FileText.matches(cached.text, texts[index]), cached.geometry == naturalGeometry { return cached.heights }
            let font = pane.text.font ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
            let fallback = Double(pane.text.layoutManager?.defaultLineHeight(for: font) ?? font.pointSize)
            let measured: [Double]
            if !model.wrapLines {
                // Unwrapped logical lines have one font height. No full-document
                // natural-layout pass is needed before applying alignment spacers.
                measured = Array(repeating: fallback, count: pane.gutter.starts.count)
            } else if let storage = pane.text.textStorage, let layout = pane.text.layoutManager, let container = pane.text.textContainer {
                // Only rewrite the paragraph style when alignment padding
                // (or anything else) actually changed it. On cold open the
                // storage already carries the unpadded style and TextKit
                // has laid the document out for sizing, so ensureLayout
                // below is a no-op instead of a second full layout.
                let paragraph = unpaddedParagraphStyle(for: pane)
                if !storageHasParagraphStyle(paragraph, in: storage) {
                    storage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
                }
                pane.text.textContainerInset.height = ComparisonEditorMetrics.textInset.height
                layout.ensureLayout(for: container)
                naturalLayoutsMeasured.insert(pane.id)
                let tops = pane.gutter.starts.indices.map { pane.y(forLine: $0) }
                let documentBottom = layout.usedRect(for: container).maxY + ComparisonEditorMetrics.textInset.height
                measured = tops.indices.map { line in
                    let bottom = line + 1 < tops.count ? tops[line + 1] : documentBottom
                    return max(fallback, Double(bottom - tops[line]))
                }
            } else { measured = Array(repeating: fallback, count: pane.gutter.starts.count) }
            naturalLayoutBuildCount += 1
            naturalLayouts[pane.id] = (texts[index], naturalGeometry, measured)
            return measured
        }
        let padding = alignment.padding(lineHeights: heights)
        var sharedHeight: CGFloat = 2 * ComparisonEditorMetrics.textInset.height
        for index in panes.indices {
            let naturalHeight = heights[index].reduce(0.0, +)
            let trailingPadding = padding.after[index].reduce(0.0, +)
            let documentHeight = CGFloat(naturalHeight + trailingPadding + 2.0 * padding.before[index]) + 2 * ComparisonEditorMetrics.textInset.height
            sharedHeight = max(sharedHeight, documentHeight)
        }
        for (index, pane) in panes.enumerated() {
            guard let storage = pane.text.textStorage else { continue }
            if let applied = appliedPadding[pane.id], FileText.matches(applied.text, texts[index]), applied.geometry == geometry,
               applied.before == padding.before[index], applied.after == padding.after[index] {
                pane.alignedHeight = sharedHeight; pane.fitDocument(); continue
            }
            pane.invalidateDocumentSize()
            let hasPadding = padding.after[index].contains(where: { $0 > 0 })
            // Resetting to the unpadded style is only needed when storage
            // does not already carry it (previous padding, stale edits).
            // When neither that nor new padding applies, leave storage and
            // its valid layout untouched.
            let paragraph = unpaddedParagraphStyle(for: pane)
            let needsReset = !naturalLayoutsMeasured.contains(pane.id) && !storageHasParagraphStyle(paragraph, in: storage)
            if needsReset || hasPadding {
                storage.beginEditing()
                if needsReset {
                    storage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
                }
                for line in pane.gutter.starts.indices where padding.after[index][line] > 0 {
                    let start = pane.gutter.starts[line]
                    let end = line + 1 < pane.gutter.starts.count ? pane.gutter.starts[line + 1] : storage.length
                    guard end > start else { continue }
                    let padded = (pane.text.defaultParagraphStyle?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                    padded.paragraphSpacing = padding.after[index][line]
                    storage.addAttribute(.paragraphStyle, value: padded, range: NSRange(location: start, length: end - start))
                }
                storage.endEditing()
            }
            pane.text.textContainerInset.height = ComparisonEditorMetrics.textInset.height + padding.before[index]
            if needsReset || hasPadding {
                if let container = pane.text.textContainer { pane.text.layoutManager?.ensureLayout(for: container) }
            }
            appliedPadding[pane.id] = (texts[index], geometry, padding.before[index], padding.after[index])
            pane.alignedHeight = sharedHeight
            pane.fitDocument()
            pane.gutter.needsDisplay = true
            pane.text.needsDisplay = true
        }
        refreshOverviews()
        // TextKit may shrink the document while measuring its unpadded layout. Restore
        // the viewport only after every pane has its final aligned document geometry.
        for (index, pane) in panes.enumerated() {
            let clip = pane.scroll.contentView
            let y = model.synchronizeScroll ? sharedY : origins[index].y
            clip.scroll(to: NSPoint(x: origins[index].x, y: min(max(0, y), max(0, pane.text.bounds.height - clip.bounds.height))))
            pane.scroll.reflectScrolledClipView(clip)
        }
        panes.forEach { $0.leftRail.refresh(); $0.rightRail.refresh() }
    }
    /// Runs only after TextKit and every pane have their final shared geometry.
    /// Inspect the first actual range directly; next-change navigation intentionally
    /// skips the current caret and therefore cannot implement initial positioning.
    func scrollToInitialChangeIfReady() {
        guard model.scrollsToFirstChangeOnOpen, !didScrollToInitialChange,
              split?.window != nil, !panes.isEmpty,
              panes.allSatisfy({ $0.scroll.isHidden || ($0.scroll.contentView.bounds.width > 0 && $0.scroll.contentView.bounds.height > 0) }) else { return }
        didScrollToInitialChange = true
        let candidates = panes.filter { !$0.scroll.isHidden }.compactMap { pane -> (ComparisonPane, NSRange, CGFloat)? in
            guard let range = changedRanges[pane.id]?.min(by: { $0.location < $1.location }) else { return nil }
            let line = pane.line(atUTF16: range.location)
            return (pane, range, pane.y(forLine: line))
        }
        guard let first = candidates.min(by: { $0.2 < $1.2 }) else { return }
        // Keep a small amount of context and scroll all columns to the same
        // aligned row even when subsequent scrolling is independent.
        let y = max(0, first.2 - 24)
        scrolling = true
        for pane in panes where !pane.scroll.isHidden {
            let clip = pane.scroll.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: min(y, max(0, pane.text.bounds.height - clip.bounds.height))))
            pane.scroll.reflectScrolledClipView(clip)
        }
        scrolling = false
        first.0.text.setSelectedRange(NSRange(location: first.1.location, length: 0))
        active = first.0.text
        scheduleChangeNavigationState()
        scrollSourceID = first.0.id
    }
    @objc func didScroll(_ notification: Notification) {
        guard !aligning, !updating, !scrolling, let clip = notification.object as? NSClipView else { return }
        defer { panes.forEach { $0.gutter.needsDisplay = true; $0.leftRail.refresh(); $0.rightRail.refresh() } }
        guard let source = panes.first(where: { $0.scroll.contentView === clip }) else { return }
        guard !source.scroll.isUpdatingGeometry else { return }
        scrollSourceID = source.id
        let origin = clip.constrainBoundsRect(clip.bounds).origin
        guard model.synchronizeScroll || !model.wrapLines else { return }
        scrolling = true
        defer { scrolling = false }
        for pane in panes where pane !== source {
            let target = pane.scroll.contentView
            let y = model.synchronizeScroll ? origin.y : target.bounds.minY
            let x = model.wrapLines ? target.bounds.minX : min(origin.x, max(0, pane.text.bounds.width - target.bounds.width))
            target.scroll(to: NSPoint(x: x, y: min(y, max(0, pane.text.bounds.height - target.bounds.height))))
            pane.scroll.reflectScrolledClipView(target)
        }
    }
}
