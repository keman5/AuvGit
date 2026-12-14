import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

final class ComparisonSplitView: AuvGitTransparentSplitView {
    var onAttach: (() -> Void)?
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window != nil { onAttach?() } }
    private var distributeEqually = true
    private var distributionGeneration = 0
    private var lastDistributedWidth: CGFloat = -1
    func resetDistribution() {
        distributionGeneration += 1
        let generation = distributionGeneration
        distributeEqually = true
        needsLayout = true
        // Give every arranged pane usable geometry before AppKit solves its
        // internal constraints, including when changing split orientation.
        resizeSubviews(withOldSize: bounds.size)
        layoutSubtreeIfNeeded()
        equalizeDividers()
        // A reused pane retains its former frame until AppKit's arranged-subview layout completes.
        // Repeat once after that pass, only for this rebuild, without affecting later user drags.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.distributionGeneration == generation else { return }
            self.layoutSubtreeIfNeeded()
            self.equalizeDividers()
        }
    }
    private func equalizeDividers() {
        guard bounds.width > 0, !subviews.isEmpty else { return }
        distributeEqually = false
        lastDistributedWidth = isVertical ? bounds.width : bounds.height
        let extent = isVertical ? bounds.width : bounds.height
        let width = max(1, (extent - CGFloat(subviews.count - 1) * dividerThickness) / CGFloat(subviews.count))
        for index in (0..<max(0, subviews.count - 1)).reversed() {
            setPosition(CGFloat(index + 1) * width + CGFloat(index) * dividerThickness, ofDividerAt: index)
        }
        subviews.forEach { $0.needsLayout = true }
    }
    override func layout() {
        super.layout()
        // AppKit's divider constraints can overwrite frames assigned by
        // resizeSubviews. Update the actual divider positions after that layout
        // pass when the split width changes; manual drags at the same width remain.
        if distributeEqually || (isVertical ? bounds.width : bounds.height) != lastDistributedWidth { equalizeDividers() }
    }
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        guard !subviews.isEmpty else { return }
        if (isVertical ? oldSize.width != bounds.width : oldSize.height != bounds.height) { distributeEqually = true }
        let available = max(1, (isVertical ? bounds.width : bounds.height) - CGFloat(subviews.count - 1) * dividerThickness)
        var x: CGFloat = 0
        for view in subviews {
            let width = available / CGFloat(subviews.count)
            view.frame = isVertical ? NSRect(x: x, y: 0, width: width, height: bounds.height) : NSRect(x: 0, y: x, width: bounds.width, height: width)
            x += width + dividerThickness
        }
    }
}
