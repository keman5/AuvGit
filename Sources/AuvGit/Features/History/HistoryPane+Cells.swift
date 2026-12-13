import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

struct CommitGraphCell: NSViewRepresentable {
    let row: CommitGraph.Row
    let rowIndex: Int
    let styles: HistoryGraphStylePlan
    var selected = false
    func makeNSView(context: Context) -> CommitGraphView { CommitGraphView() }
    func updateNSView(_ view: CommitGraphView, context: Context) {
        view.configure(row: row, rowIndex: rowIndex, styles: styles, selected: selected)
    }
}

/// Read selection during AppKit tracking, before SwiftUI publishes the new binding.
class HistorySelectionView: NSView {
    var selected = false
    private(set) var drawnSelection: Bool?
    override var isFlipped: Bool { true }
    var selectionObservation: NSKeyValueObservation?
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeSelection()
    }
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        observeSelection()
    }
    func observeSelection() {
        selectionObservation = nativeRow?.observe(\.isSelected) { [weak self] row, _ in
            MainActor.assumeIsolated {
                guard let self, self.drawnSelection != row.isSelected else { return }
                self.needsDisplay = true
                row.display()
                self.layer?.displayIfNeeded()
            }
        }
    }
    var nativeRow: NSTableRowView? {
        var ancestor = superview
        while let view = ancestor, !(view is NSTableRowView) { ancestor = view.superview }
        return ancestor as? NSTableRowView
    }
    var nativeSelected: Bool { nativeRow?.isSelected ?? selected }
    override func draw(_ dirtyRect: NSRect) { drawnSelection = nativeSelected }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct HistoryReferenceBadge: NSViewRepresentable {
    let label: String
    let tint: NSColor
    let selected: Bool
    func makeNSView(context: Context) -> HistoryReferenceBadgeView { HistoryReferenceBadgeView() }
    func updateNSView(_ view: HistoryReferenceBadgeView, context: Context) {
        view.label = label; view.tint = tint; view.selected = selected
        view.needsDisplay = true
        view.setAccessibilityLabel(label)
    }
}

final class HistoryReferenceBadgeView: HistorySelectionView {
    var label = ""
    var tint: NSColor = .labelColor
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let badge = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: 4, yRadius: 4)
        (nativeSelected ? NSColor.white.withAlphaComponent(0.92) : tint.withAlphaComponent(0.13)).setFill()
        badge.fill()
        tint.withAlphaComponent(0.4).setStroke(); badge.lineWidth = 0.5; badge.stroke()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let font = NSFont.systemFont(ofSize: 10, weight: .medium)
        let height = ceil(font.ascender - font.descender + font.leading)
        (label as NSString).draw(in: NSRect(x: 4, y: (bounds.height - height) / 2, width: max(0, bounds.width - 8), height: height),
            withAttributes: [.font: font, .foregroundColor: tint, .paragraphStyle: paragraph])
    }
}

final class CommitGraphView: HistorySelectionView {
    var row: CommitGraph.Row?
    var rowIndex = 0
    var styles: HistoryGraphStylePlan?
    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(row: CommitGraph.Row, rowIndex: Int, styles: HistoryGraphStylePlan, selected: Bool) {
        let changed = self.row != row || self.rowIndex != rowIndex
            || self.styles?.nodeStyle(for: row.hash) != styles.nodeStyle(for: row.hash)
            || row.segments.contains { self.styles?.lineStyle(for: $0) != styles.lineStyle(for: $0) }
        self.row = row; self.rowIndex = rowIndex; self.styles = styles; self.selected = selected
        if changed || drawnSelection != nativeSelected { needsDisplay = true }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let row, let styles else { return }
        let selected = nativeSelected
        HistoryGraphPainter.draw(row: row, styles: styles, rowIndex: rowIndex, height: bounds.height, selected: selected)
        super.draw(dirtyRect)
    }
}

struct HistorySearchControl: View {
    @Binding var search: String
    var focusRequest: UUID? = nil
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            HistorySearchField(text: $search, placeholder: historyText("history.searchPlaceholder"),
                               accessibilityLabel: historyText("history.searchAccessibility"), focusRequest: focusRequest)
                .frame(height: 18)
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill").frame(width: 24, height: 24).contentShape(Rectangle()) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel(historyText("history.clearSearch"))
            }
        }.padding(.horizontal, 8).frame(height: 24)
            .auvGitInputSurface()
            .frame(minWidth: 160, maxWidth: .infinity)
    }
}
