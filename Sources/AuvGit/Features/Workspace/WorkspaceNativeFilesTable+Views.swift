import AppKit
import SwiftUI
import GitCore
import AuvGitLocalization

extension WorkspaceNativeFilesTable {
    final class FileScrollView: NSScrollView {
        override func layout() {
            super.layout()
            guard let table = documentView as? NSTableView,
                  abs(table.frame.width - contentSize.width) > 1,
                  table.tableColumns.filter({ !$0.isHidden }).reduce(CGFloat.zero, { $0 + $1.minWidth + table.intercellSpacing.width }) <= contentSize.width else { return }
            table.setFrameSize(NSSize(width: contentSize.width, height: table.frame.height))
            table.sizeToFit()
        }
    }

    final class FileTable: WorkspacePreviewTable {
        weak var coordinator: Coordinator?
        override func fileToolTip(row: Int, column: NSTableColumn) -> String? {
            coordinator?.fileToolTip(row: row, column: column)
        }
        var isTrackingMouse = false
        private let observers = ObserverTokens()
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.remove(for: "activation")
            guard let window else { return }
            observers.set(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    // Closing a comparison returns to a retained hosting tree.
                    // Reconcile native row geometry even when Git data is unchanged.
                    guard let self, !self.isTrackingMouse, let coordinator = self.coordinator else { return }
                    coordinator.update(coordinator.parent, restoresPresentation: true)
                }
            }, for: "activation")
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            if let range = Range(rows(in: visibleRect)), !range.isEmpty {
                reloadData(forRowIndexes: IndexSet(integersIn: range), columnIndexes: IndexSet(integersIn: 0..<numberOfColumns))
            }
        }
        override func menu(for event: NSEvent) -> NSMenu? { coordinator?.menu(at: convert(event.locationInWindow, from: nil)) }
        override func mouseDown(with event: NSEvent) {
            guard coordinator?.parent.isReady == true else { return }
            let generation = coordinator?.mouseGeneration
            isTrackingMouse = true
            defer {
                isTrackingMouse = false
                if let generation { coordinator?.finishMouseTracking(generation: generation) }
            }
            super.mouseDown(with: event)
        }
        override func keyDown(with event: NSEvent) {
            guard coordinator?.parent.isReady == true else { return }
            super.keyDown(with: event)
        }
        override func selectAll(_ sender: Any?) {
            guard coordinator?.parent.isReady == true else { return }
            super.selectAll(sender)
        }
    }

    final class Cell: NSTableCellView {
        let label = NSTextField(labelWithString: "")
        let icon = NSImageView()
        var nativeSelection: Bool? { didSet { applyForeground() } }
        var normalIcon: NSImage? { didSet { applyForeground() } }
        var selectedIcon: NSImage? { didSet { applyForeground() } }
        var badgeColor: NSColor? { didSet { needsDisplay = true; needsLayout = true } }
        var foregroundColor: NSColor = .labelColor { didSet { applyForeground() } }
        override var backgroundStyle: NSView.BackgroundStyle {
            didSet { applyForeground(); needsDisplay = true }
        }
        private func applyForeground() {
            let selected = nativeSelection ?? (backgroundStyle == .emphasized)
            label.textColor = selected ? .white : foregroundColor
            icon.image = selected ? selectedIcon ?? normalIcon : normalIcon
        }
        override init(frame: NSRect) {
            super.init(frame: frame)
            label.font = .systemFont(ofSize: 12)
            label.lineBreakMode = .byTruncatingMiddle
            label.maximumNumberOfLines = 1
            label.allowsExpansionToolTips = false
            addSubview(label); addSubview(icon)
            textField = label
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func layout() {
            super.layout()
            let inset: CGFloat = icon.isHidden ? 3 : 23
            icon.frame = NSRect(x: 3, y: (bounds.height - 16) / 2, width: 16, height: 16)
            let badge = badgeColor != nil
            let width = max(0, bounds.width - inset - 3)
            let textWidth = badge ? ceil(label.cell?.cellSize.width ?? label.intrinsicContentSize.width) : width
            let textHeight = ceil(label.cell?.cellSize.height ?? label.intrinsicContentSize.height)
            label.frame = NSRect(x: inset + (badge ? 6 : 0), y: (bounds.height - textHeight) / 2, width: badge ? min(max(0, width - 12), textWidth) : width, height: textHeight)
        }
        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard let badgeColor else { return }
            let selected = nativeSelection ?? (backgroundStyle == .emphasized)
            (selected ? NSColor.white : badgeColor).withAlphaComponent(selected ? 0.18 : 0.1).setFill()
            NSBezierPath(roundedRect: label.frame.insetBy(dx: -6, dy: -1), xRadius: 4, yRadius: 4).fill()
        }
    }

}

// The cell is main-actor isolated (AppKit); the styling protocol is not.
extension WorkspaceNativeFilesTable.Cell: @MainActor NativeSelectionCellStyling {}
