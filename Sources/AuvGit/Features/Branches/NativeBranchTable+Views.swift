import AppKit
import SwiftUI
import GitCore

extension NativeBranchTable {
    final class BranchScrollView: NSScrollView {
        override func tile() {
            super.tile()
            guard let table = documentView as? NSTableView else { return }
            let width = contentView.bounds.width
            if table.frame.width != width { table.setFrameSize(NSSize(width: width, height: table.frame.height)) }
            table.sizeLastColumnToFit()
        }
    }
    final class Table: NSTableView {
        weak var coordinator: Coordinator?
        override func menu(for event: NSEvent) -> NSMenu? { coordinator?.menu(row: row(at: convert(event.locationInWindow, from: nil))) }
        override func keyDown(with event: NSEvent) {
            guard window?.hasActiveSheet != true else { super.keyDown(with: event); return }
            if selectedRowIndexes.count > 1, event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
               event.charactersIgnoringModifiers?.lowercased() == "c" {
                coordinator?.copySelectedNames(); return
            }
            if selectedRowIndexes.count == 1, coordinator?.parent.onShortcut(event) == true { return }
            if [123, 124].contains(event.keyCode), event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
               coordinator?.setExpanded(row: selectedRow, expanded: event.keyCode == 124) == true { return }
            if [36, 76].contains(event.keyCode), event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                if selectedRowIndexes.count == 1 { coordinator?.activate(row: selectedRow) }; return
            }
            super.keyDown(with: event)
        }
    }
    final class Cell: NSTableCellView {
        let disclosure = NSButton()
        let icon = NSImageView()
        let label = NSTextField(labelWithString: "")
        let check = NSImageView()
        let tracking = NSImageView()
        var group = false
        var current = false
        var compactIcon = false
        var depth = 0
        private var fallbackEmphasized = false
        var nativeSelection: Bool? { didSet { applyForeground() } }
        override init(frame: NSRect) {
            super.init(frame: frame)
            disclosure.isBordered = false; disclosure.bezelStyle = .inline
            disclosure.imagePosition = .noImage; disclosure.alignment = .left
            disclosure.font = .systemFont(ofSize: 11, weight: .semibold)
            label.maximumNumberOfLines = 1
            icon.setAccessibilityElement(false); check.setAccessibilityElement(false); tracking.setAccessibilityElement(false)
            [disclosure, icon, label, check, tracking].forEach { addSubview($0) }; textField = label
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func hitTest(_ point: NSPoint) -> NSView? {
            let hit = super.hitTest(point)
            return group && hit != nil ? disclosure : hit
        }
        override func layout() {
            super.layout()
            let indent = CGFloat(max(0, depth - 1)) * 14
            disclosure.frame = bounds
            let iconX = group ? 8 + CGFloat(depth) * 14 : 22 + indent
            let iconSize: CGFloat = group ? 10 : compactIcon ? 12 : 14
            icon.frame = NSRect(x: iconX + (14 - iconSize) / 2, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize)
            let textHeight = ceil(label.cell?.cellSize.height ?? label.intrinsicContentSize.height)
            let textX = icon.frame.maxX + 2
            let availableTextWidth = max(0, bounds.width - textX - 8 - (check.isHidden ? 0 : 18) - (tracking.isHidden ? 0 : 18))
            let nameWidth = ceil((label.stringValue as NSString).size(withAttributes: [.font: label.font ?? NSFont.systemFont(ofSize: 12)]).width) + 4
            let textWidth = tracking.isHidden ? availableTextWidth : min(availableTextWidth, nameWidth)
            label.frame = NSRect(x: textX, y: (bounds.height - textHeight) / 2, width: textWidth, height: textHeight)
            check.frame = NSRect(x: bounds.width - 21, y: (bounds.height - 11) / 2, width: 11, height: 11)
            tracking.frame = NSRect(x: label.frame.maxX + 4, y: (bounds.height - 12) / 2, width: 12, height: 12)
        }
        func configure(_ row: Row, coordinator: Coordinator) {
            depth = row.depth
            current = row.current
            compactIcon = row.symbol == "network"
            group = row.isGroup; disclosure.isHidden = !group; icon.isHidden = false; label.isHidden = false
            label.stringValue = row.title
            label.setAccessibilityElement(!group)
            check.isHidden = !row.current
            tracking.isHidden = row.upstream == nil
            tracking.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
            tracking.contentTintColor = .secondaryLabelColor
            let trackingHelp = row.upstream.map { sidebarRefinementText("Tracking %@", $0) }
            tracking.toolTip = trackingHelp
            setAccessibilityHelp(trackingHelp)
            if let expanded = row.expanded {
                disclosure.title = ""
                icon.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
                icon.contentTintColor = .secondaryLabelColor
                label.font = .systemFont(ofSize: 11, weight: .semibold)
                label.textColor = .secondaryLabelColor
                disclosure.contentTintColor = .secondaryLabelColor
                disclosure.setAccessibilityLabel(row.title)
                disclosure.setAccessibilityValue(sidebarRefinementText(expanded ? "Expanded" : "Collapsed"))
                disclosure.target = coordinator; disclosure.action = #selector(Coordinator.toggle(_:))
                disclosure.identifier = .init(row.id)
            } else {
                label.stringValue = row.title; label.font = .systemFont(ofSize: 12, weight: row.current ? .semibold : .regular)
                label.textColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .labelColor
                label.lineBreakMode = row.id.hasPrefix("stash:") ? .byTruncatingTail : .byTruncatingMiddle
                icon.image = NSImage(systemSymbolName: row.symbol, accessibilityDescription: nil)
                check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
                check.contentTintColor = .controlAccentColor
            }
            setAccessibilityElement(!group); setAccessibilityRole(.staticText); setAccessibilityLabel(row.title)
            toolTip = row.isGroup ? row.title : row.target; needsLayout = true
            applyForeground()
        }
        override var backgroundStyle: NSView.BackgroundStyle {
            get { .normal }
            set {
                fallbackEmphasized = newValue == .emphasized
                super.backgroundStyle = .normal
                applyForeground()
            }
        }
        private func applyForeground() {
            let selected = nativeSelection ?? fallbackEmphasized
            label.textColor = selected || current ? NSColor(AuvGitStyle.selectionInk) : group ? .secondaryLabelColor : .labelColor
            icon.contentTintColor = label.textColor
            tracking.contentTintColor = selected ? label.textColor : .secondaryLabelColor
            check.contentTintColor = selected ? label.textColor : .controlAccentColor
            disclosure.contentTintColor = selected ? label.textColor : .secondaryLabelColor
        }
    }
    final class RowView: NativeSelectionRowView {
        var current = false
        override func drawBackground(in dirtyRect: NSRect) {
            if current && !isSelected {
                AuvGitStyle.selectionFill.setFill()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 7, yRadius: 7).fill()
            }
        }
    }
}

// The cell is main-actor isolated (AppKit); the styling protocol is not.
extension NativeBranchTable.Cell: @MainActor NativeSelectionCellStyling {}
