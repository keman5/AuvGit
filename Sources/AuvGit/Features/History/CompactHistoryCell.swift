import AppKit
import SwiftUI
import GitCore
import AuvGitLocalization

final class CompactHistoryCell: NSView {
    private(set) var drawnSelection: Bool?
    private var parent: NativeCompactHistoryTable?
    var displayedCommitHash: String? {
        guard let parent else { return nil }
        return parent.commit(at: index)?.hash
    }
    private var index = 0
    private var avatarURL: URL?
    private var avatar: NSImage?
    private var avatarTask: Task<Void, Never>?
    override var isFlipped: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Own layer with on-set-needs-display redraw, like HistorySelectionView:
        // selection changes during mouse tracking must be drawable on demand
        // (layer.displayIfNeeded) instead of waiting for the next runloop
        // commit in SwiftUI's layer-backed hierarchy. The transparent layer
        // also lets the graph halo erase reveal the row selection below.
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    func configure(parent: NativeCompactHistoryTable, index: Int) {
        self.parent = parent
        self.index = index
        guard let commit = parent.commit(at: index) else {
            avatarTask?.cancel(); avatarURL = nil; avatar = nil
            let title = parent.virtual(at: index).map { graphFeatureText($0 == .workingTree ? "Working Tree" : "Index") } ?? ""
            setAccessibilityElement(true); setAccessibilityRole(.staticText); setAccessibilityLabel(title)
            needsDisplay = true; return
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(L10n.text("history.commitAccessibility", table: "Detail", arguments: [commit.subject, commit.author, commit.shortHash]))
        let url = parent.showAvatars ? CommitAvatarIdentity.url(email: parent.identityMode.email(commit)) : nil
        if avatarURL != url {
            avatarTask?.cancel()
            avatarURL = url
            avatar = url.flatMap { CommitAvatarCache.shared.cachedImage(for: $0) }
            if avatar == nil, let url {
                avatarTask = Task { @MainActor [weak self] in
                    let image = await CommitAvatarCache.shared.image(for: url)
                    guard !Task.isCancelled, self?.avatarURL == url else { return }
                    self?.avatar = image
                    self?.needsDisplay = true
                }
            }
        }
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let parent else { return }
        if let virtual = parent.virtual(at: index) { drawVirtual(virtual, parent: parent); return }
        let graphIndex = index - parent.virtualRows.count
        guard let commit = parent.commit(at: index), parent.graph.rows.indices.contains(graphIndex) else { return }
        let row = parent.graph.rows[graphIndex]
        let selected = (superview as? NSTableRowView)?.isSelected ?? (parent.selection == commit.hash)
        drawnSelection = selected
        let primary: NSColor = selected ? .white : .labelColor
        let secondary: NSColor = selected ? .white : .secondaryLabelColor
        let widths = HistoryColumnLayout.graphMessageWidths(activeLaneCount: row.laneCount, maximumLaneCount: parent.graph.laneCount, maximumGraphWidth: parent.graphWidth, baseMessageWidth: parent.compact ? 220 : parent.messageWidth)
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: HistoryColumnLayout.leadingInset, y: 0, width: widths.graph, height: bounds.height).clip()
        HistoryGraphPainter.draw(row: row, styles: parent.styles, rowIndex: graphIndex, height: bounds.height, selected: selected, inset: HistoryColumnLayout.leadingInset)
        NSGraphicsContext.restoreGraphicsState()
        if !parent.virtualRows.isEmpty, let headIndex = parent.commits.firstIndex(where: { parent.styles.isCurrentCommit($0.hash) }), graphIndex <= headIndex {
            drawVirtualConnection(parent: parent, selected: selected, endAtNode: graphIndex == headIndex)
        }
        var x = HistoryColumnLayout.leadingInset + widths.graph + 4
        let messageEnd = x + widths.message
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: x, y: 0, width: widths.message, height: bounds.height).clip()
        for badgeLayout in parent.referenceBadges(commit) {
            let font = NSFont.systemFont(ofSize: 10, weight: .medium)
            let width = badgeLayout.width
            let rect = NSRect(x: x, y: (bounds.height - 16) / 2, width: width, height: 16)
            let tint = NSColor(badgeLayout.color.color)
            let badge = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
            (selected ? NSColor.white.withAlphaComponent(0.92) : tint.withAlphaComponent(0.13)).setFill(); badge.fill()
            tint.withAlphaComponent(0.4).setStroke(); badge.lineWidth = 0.5; badge.stroke()
            drawText(badgeLayout.label, x: x + 5, width: badgeLayout.labelWidth, font: font, color: tint)
            drawText(badgeLayout.state, x: x + 5 + badgeLayout.labelWidth, width: badgeLayout.stateWidth, font: font, color: tint)
            x += width + 5
        }
        let collapsed = parent.mergeCount(commit)
        let fold = commit.parents.count > 1 ? (collapsed.map { "▸\($0) " } ?? "▾ ") : ""
        let signature = commit.signatureStatus == "N" || commit.signatureStatus.isEmpty ? "" : commit.signatureStatus == "signed" ? "◇ " : (commit.signatureStatus == "G" || commit.signatureStatus == "U" ? "✓ " : "⚠ ")
        drawText(fold + signature + commit.subject, x: x, width: max(0, messageEnd - x), font: .systemFont(ofSize: 12), color: primary)
        NSGraphicsContext.restoreGraphicsState()
        x = messageEnd + 4
        let hasText = parent.showNames || parent.showEmails
        let identityWidth = parent.compact ? min(100, (parent.showAvatars ? 18 : 0) + (hasText ? parent.nameWidth : 0) + (parent.showAvatars && hasText ? 4 : 0)) : parent.identityWidth
        if parent.showAvatars || hasText {
            NSGraphicsContext.saveGraphicsState()
            NSRect(x: x, y: 0, width: identityWidth, height: bounds.height).clip()
            if parent.showAvatars {
                let rect = NSRect(x: x, y: (bounds.height - 18) / 2, width: 18, height: 18)
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).addClip()
                let image = avatar ?? NSImage(systemSymbolName: "person.crop.circle", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(paletteColors: [secondary]))
                image?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
            }
            if hasText { drawText(parent.identityMode.text(commit, names: parent.showNames, emails: parent.showEmails), x: x + (parent.showAvatars ? 22 : 0), width: max(0, identityWidth - (parent.showAvatars ? 22 : 0)), font: .systemFont(ofSize: parent.compact ? 10 : 12), color: primary) }
            NSGraphicsContext.restoreGraphicsState()
            x += identityWidth + 4
        }
        if parent.showDate { drawText(HistoryCalendarDate.text(commit.committedDate), x: x, width: parent.dateWidth, font: .systemFont(ofSize: 10), color: secondary)
        x += parent.dateWidth + 4 }
        // A concrete font avoids the system monospace descriptor conversion that
        // can throw in CoreText while sizing this custom-drawn cell on macOS 27.
        if parent.showHash { drawText(commit.shortHash, x: x, width: parent.hashWidth, font: NSFont(name: "Menlo-Regular", size: 11) ?? NSFont.userFixedPitchFont(ofSize: 11) ?? .systemFont(ofSize: 11), color: secondary)
            x += parent.hashWidth + 4
        }
        if parent.showOverlap {
            let value = commit.hash == parent.selection ? "●" : parent.overlapValues[commit.hash].map { $0 == 0 ? "—" : "⚠ \($0)" } ?? (parent.overlapIsLoading ? "…" : "")
            drawText(value, x: x, width: 65, font: .systemFont(ofSize: 11), color: secondary)
        }
    }
    private func drawVirtual(_ virtual: HistoryVirtualRow, parent: NativeCompactHistoryTable) {
        let selected = (superview as? NSTableRowView)?.isSelected ?? (parent.selection == virtual.id)
        drawnSelection = selected
        let color: NSColor = selected ? .white : .labelColor
        let headLane = parent.commits.firstIndex(where: { parent.styles.isCurrentCommit($0.hash) }).map { parent.graph.rows[$0].nodeLane } ?? 0
        let nodeX = HistoryColumnLayout.leadingInset + HistoryColumnLayout.laneSpacing / 2 + CGFloat(headLane) * HistoryColumnLayout.laneSpacing
        let line = NSBezierPath(); line.move(to: NSPoint(x: nodeX, y: index == 0 ? bounds.midY : 0)); line.line(to: NSPoint(x: nodeX, y: bounds.maxY)); line.lineWidth = 1.5
        color.withAlphaComponent(0.65).setStroke(); line.setLineDash([3, 2], count: 2, phase: 0); line.stroke()
        let rect = NSRect(x: nodeX - 3.5, y: bounds.midY - 3.5, width: 7, height: 7)
        color.setStroke(); let node = virtual == .index ? NSBezierPath(rect: rect) : NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2); node.lineWidth = 1.5; node.stroke()
        let title = graphFeatureText(virtual == .workingTree ? "Working Tree" : "Index")
        drawText(title, x: HistoryColumnLayout.leadingInset + parent.graphWidth + 4, width: max(0, bounds.width - parent.graphWidth - 12), font: .systemFont(ofSize: 12, weight: .medium), color: color)
    }
    private func drawVirtualConnection(parent: NativeCompactHistoryTable, selected: Bool, endAtNode: Bool) {
        guard let headIndex = parent.commits.firstIndex(where: { parent.styles.isCurrentCommit($0.hash) }) else { return }
        let x = HistoryColumnLayout.leadingInset + HistoryColumnLayout.laneSpacing / 2 + CGFloat(parent.graph.rows[headIndex].nodeLane) * HistoryColumnLayout.laneSpacing
        let path = NSBezierPath(); path.move(to: NSPoint(x: x, y: 0)); path.line(to: NSPoint(x: x, y: endAtNode ? bounds.midY - 5 : bounds.maxY))
        path.lineWidth = 1; path.setLineDash([2, 3], count: 2, phase: CGFloat(index) * bounds.height)
        (selected ? NSColor.white : NSColor.secondaryLabelColor).setStroke(); path.stroke()
    }
    private func drawText(_ value: String, x: CGFloat, width: CGFloat, font: NSFont, color: NSColor) {
        guard width > 0, !value.isEmpty else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let text = NSAttributedString(string: value, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph])
        // These are single-line cells; font metrics suffice without a second
        // attributed-string typesetting pass merely to determine the height.
        let textHeight = ceil(font.ascender - font.descender + font.leading)
        text.draw(in: NSRect(x: x, y: (bounds.height - textHeight) / 2, width: width, height: textHeight))
    }
}

final class CompactHistoryRowView: NativeSelectionRowView {
    override var isSelected: Bool {
        didSet {
            guard oldValue != isSelected else { return }
            // Selected text/graph colors must present synchronously while
            // AppKit is still tracking, before SwiftUI publishes the new
            // binding. display() alone only marks layer-backed views dirty
            // (the draw is deferred to the next Core Animation commit), and
            // the superclass observer that sets needsDisplay may run after
            // this one, so mark dirty first and then force each layer.
            needsDisplay = true
            for subview in subviews { subview.needsDisplay = true }
            display()
            layer?.displayIfNeeded()
            for subview in subviews { subview.layer?.displayIfNeeded() }
        }
    }
    override func drawSelection(in dirtyRect: NSRect) {
        NSColor(AuvGitStyle.blue).setFill()
        bounds.fill()
    }
}
