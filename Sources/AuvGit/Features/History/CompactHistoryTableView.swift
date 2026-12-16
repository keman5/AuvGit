import AppKit
import SwiftUI
import GitCore
import AuvGitLocalization

final class CompactHistoryTableView: NSTableView {
    final class HistoryToolTipOwner: NSObject, NSViewToolTipOwner {
        weak var table: CompactHistoryTableView?

        func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
            guard let table, view === table, table.historyToolTipOwner === self,
                  let row = table.historyToolTipRows[tag] else { return "" }
            return table.historyToolTip(at: point, expectedRow: row) ?? ""
        }
    }

    var usesWorkspaceAdvancedResetHotKey = false

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted, usesWorkspaceAdvancedResetHotKey { WorkspaceAdvancedResetHotKey.shared.scheduleUpdate() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted, usesWorkspaceAdvancedResetHotKey { WorkspaceAdvancedResetHotKey.shared.scheduleUpdate() }
        return accepted
    }

    var graphClick: ((Int, CGFloat) -> Bool)?
    var didClickSelection: ((Int) -> Void)?
    var mouseOrigin = NSPoint.zero
    var toolTipForRow: ((Int) -> String?)?
    private(set) var historyToolTipOwner: HistoryToolTipOwner?
    private(set) var historyToolTipRows: [NSView.ToolTipTag: Int] = [:]
    private var historyToolTipRects: [NSRect] = []
    private var firstToolTipRow: Int?
    var toolTipsEnabled = true {
        didSet {
            if !toolTipsEnabled && oldValue { invalidateHistoryToolTips() }
        }
    }

    private func historyToolTip(at point: NSPoint, expectedRow: Int) -> String? {
        guard toolTipsEnabled, !isHiddenOrHasHiddenAncestor, let window, let root = window.contentView,
              visibleRect.contains(point), row(at: point) == expectedRow else { return nil }
        // AppKit's delayed request can still carry coordinates from before a split resized.
        let pointer = window.mouseLocationOutsideOfEventStream
        let local = convert(pointer, from: nil)
        let hitPoint = root.superview?.convert(pointer, from: nil) ?? pointer
        guard visibleRect.contains(local), row(at: local) == expectedRow,
              let hit = root.hitTest(hitPoint), hit === self || hit.isDescendant(of: self) else { return nil }
        return toolTipForRow?(expectedRow)
    }

    func refreshHistoryToolTips() {
        let rect = visibleRect.intersection(bounds)
        guard toolTipsEnabled, window != nil, !isHiddenOrHasHiddenAncestor, numberOfRows > 0,
              !rect.isEmpty, let rows = Range(rows(in: rect)), !rows.isEmpty else {
            invalidateHistoryToolTips()
            return
        }
        let regions = rows.map { self.rect(ofRow: $0).intersection(rect) }
        guard firstToolTipRow != rows.lowerBound || historyToolTipRects != regions else { return }
        invalidateHistoryToolTips()
        firstToolTipRow = rows.lowerBound
        historyToolTipRects = regions
        let owner = HistoryToolTipOwner()
        owner.table = self
        historyToolTipOwner = owner
        for (row, region) in zip(rows, regions) where !region.isEmpty {
            let tag = addToolTip(region, owner: owner, userData: nil)
            historyToolTipRows[tag] = row
        }
    }

    func invalidateHistoryToolTips() {
        historyToolTipOwner?.table = nil
        for tag in historyToolTipRows.keys { removeToolTip(tag) }
        historyToolTipOwner = nil
        historyToolTipRows.removeAll(keepingCapacity: true)
        historyToolTipRects.removeAll(keepingCapacity: true)
        firstToolTipRow = nil
    }

    override func reloadData() {
        invalidateHistoryToolTips()
        super.reloadData()
        refreshHistoryToolTips()
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshHistoryToolTips()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        invalidateHistoryToolTips()
        refreshHistoryToolTips()
    }

    override func mouseDown(with event: NSEvent) {
        mouseOrigin = convert(event.locationInWindow, from: nil)
        let row = self.row(at: mouseOrigin)
        // Shift/Command clicks are range/multi selection, never fold toggles.
        let selecting = !event.modifierFlags.intersection([.shift, .command]).isEmpty
        if row >= 0, !selecting, graphClick?(row, mouseOrigin.x) == true { return }
        super.mouseDown(with: event)
        if row >= 0 { didClickSelection?(row) }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        if row >= 0, !selectedRowIndexes.contains(row) { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        return super.menu(for: event)
    }
}
