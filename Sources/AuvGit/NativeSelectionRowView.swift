import AppKit

extension IndexSet {
    /// A row action uses the selected group only when invoked on that group.
    func rowsForAction(at row: Int) -> IndexSet {
        contains(row) ? self : IndexSet(integer: row)
    }
}

protocol NativeSelectionCellStyling: AnyObject {
    var nativeSelection: Bool? { get set }
}

/// Propagate native selection while AppKit is still tracking the mouse.
@MainActor
class NativeSelectionRowView: NSTableRowView {
    var usesSoftSelection = false {
        didSet { if oldValue != usesSoftSelection { refreshSelection() } }
    }
    override var isEmphasized: Bool {
        get { true }
        set {
            super.isEmphasized = true
            refreshSelection()
        }
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        usesSoftSelection ? .normal : super.interiorBackgroundStyle
    }
    override func drawSelection(in dirtyRect: NSRect) {
        (usesSoftSelection ? AuvGitStyle.selectionFill : NSColor(AuvGitStyle.blue)).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 7, yRadius: 7).fill()
    }
    override var isSelected: Bool {
        didSet { refreshSelection() }
    }
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        refreshSelection()
    }
    private func refreshSelection() {
        needsDisplay = true
        for view in subviews {
            if let cell = view as? NativeSelectionCellStyling { cell.nativeSelection = isSelected }
            if let cell = view as? NSTableCellView {
                cell.backgroundStyle = isSelected && !usesSoftSelection ? .emphasized : .normal
            }
            view.needsDisplay = true
        }
    }
}

/// The pale selection in the workspace tables uses the regular text and icon colors.
class WorkspaceFileTableCell: NSTableCellView {
    override var backgroundStyle: NSView.BackgroundStyle {
        get { .normal }
        set { super.backgroundStyle = .normal }
    }
}

/// SwiftUI owns its List/Table row classes. Preserve their native active palette
/// without replacing delegates, changing selection, or moving keyboard focus.
@MainActor
final class PersistentListSelection {
    @MainActor
    private final class Entry {
        weak var row: NSTableRowView?
        var observation: NSKeyValueObservation?
        init(_ row: NSTableRowView) {
            self.row = row
            observation = row.observe(\.isEmphasized, options: [.initial, .new]) { row, _ in
                MainActor.assumeIsolated {
                    if !row.isEmphasized { row.isEmphasized = true; row.needsDisplay = true }
                }
            }
        }
    }
    private var entries: [ObjectIdentifier: Entry] = [:]
    func retainRows(in window: NSWindow) {
        entries = entries.filter { $0.value.row?.window === window }
    }
    func register(_ row: NSTableRowView) {
        guard !(row is NativeSelectionRowView) else { return }
        let id = ObjectIdentifier(row)
        if entries[id]?.row !== row { entries[id] = Entry(row) }
    }
}
