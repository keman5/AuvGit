import AppKit
import SwiftUI
import Combine

struct KeyViewProxy: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var controlSize
    @Environment(\.nativeFocusScope) private var scope
    let label: String
    var checked: Bool? = nil
    var radio = false
    var keyEquivalent = ""
    var prominent = false
    var minimumWidth: CGFloat = 0
    var tint: NSColor? = nil
    var escapeAction: (() -> Void)? = nil
    let action: () -> Void
    private var nativeControlSize: NSControl.ControlSize {
        guard checked != nil else { return .regular }
        // SwiftUI reapplies its environment size after representable updates.
        // Match it from the first draw instead of starting checkboxes at small.
        switch controlSize {
        case .mini: return .mini
        case .small: return .small
        case .large: return .large
        default: return .regular
        }
    }
    final class Button: NSButton {
        final class Cell: NSButtonCell {
            override func drawBezel(withFrame frame: NSRect, in controlView: NSView) {
                guard let button = controlView as? Button, !button.isCheckbox else {
                    super.drawBezel(withFrame: frame, in: controlView)
                    return
                }
                // AppKit can extend the drawing frame into the space between buttons.
                // Center the bezel and outline on the width reported to SwiftUI.
                let width = min(frame.width, button.intrinsicContentSize.width)
                let height = min(frame.height, AuvGitDialogButtonStyle.height - 8)
                let rect = NSRect(x: frame.midX - width / 2, y: frame.midY - height / 2,
                                  width: width, height: height)
                let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
                let accent = button.isPrimaryAction && button.isEnabled
                let fill: NSColor
                if button.isPrimaryAction && !button.isEnabled {
                    fill = button.usesDarkAppearance ? NSColor(srgbRed: 0.20, green: 0.26, blue: 0.33, alpha: 1)
                        : NSColor(srgbRed: 0.85, green: 0.89, blue: 0.94, alpha: 1)
                } else {
                    fill = accent ? .controlAccentColor : .controlBackgroundColor
                }
                (isHighlighted && button.isEnabled ? fill.shadow(withLevel: 0.15) ?? fill : fill).setFill()
                path.fill()

                if button.showsActionOutline {
                    let outline = NSBezierPath(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75),
                                               xRadius: 4.25, yRadius: 4.25)
                    outline.lineWidth = 1.5
                    NSColor.keyboardFocusIndicatorColor.setStroke()
                    outline.stroke()
                } else if !accent {
                    path.lineWidth = 0.5
                    NSColor.separatorColor.setStroke()
                    path.stroke()
                }
            }
            override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in controlView: NSView) -> NSRect {
                guard let button = controlView as? Button, !button.isCheckbox else {
                    return super.drawTitle(title, withFrame: frame, in: controlView)
                }
                let color: NSColor
                if button.isPrimaryAction && !button.isEnabled {
                    color = button.usesDarkAppearance ? NSColor(srgbRed: 0.85, green: 0.89, blue: 0.94, alpha: 1)
                        : NSColor(srgbRed: 0.25, green: 0.30, blue: 0.37, alpha: 1)
                } else if !button.isEnabled {
                    color = .disabledControlTextColor
                } else if button.isPrimaryAction {
                    color = .white
                } else {
                    color = button.contentTintColor ?? .labelColor
                }
                let readableTitle = NSMutableAttributedString(attributedString: title)
                readableTitle.addAttribute(.foregroundColor, value: color,
                                           range: NSRange(location: 0, length: readableTitle.length))
                return super.drawTitle(readableTitle, withFrame: frame, in: controlView)
            }
        }
        var activate: (() -> Void)?
        var escapeAction: (() -> Void)?
        var declaredKeyEquivalent: String?
        var isPrimaryAction = false
        var isCheckbox = false
        var isRadio = false
        var minimumWidth: CGFloat = 0 {
            didSet { if oldValue != minimumWidth { invalidateIntrinsicContentSize() } }
        }
        private(set) var showsDefaultActionFocus = false
        private var usesDarkAppearance: Bool {
            effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }
        /// The default-action cue is visual only; it never takes first responder.
        func updateDefaultActionIndicator() {
            let outlined = !isCheckbox && isEnabled && !isHiddenOrHasHiddenAncestor &&
                window?.isKeyWindow == true && window?.defaultButtonCell === cell &&
                !NativeFocusAppearance.isVisible(in: window)
            if showsDefaultActionFocus != outlined {
                showsDefaultActionFocus = outlined
                needsDisplay = true
                noteFocusRingMaskChanged()
            }
        }
        private var showsActionOutline: Bool {
            let keyboardFocus = isEnabled && window?.isKeyWindow == true &&
                window?.firstResponder === self && NativeFocusAppearance.isVisible(in: window)
            return showsDefaultActionFocus || keyboardFocus
        }
        override var intrinsicContentSize: NSSize {
            var size = super.intrinsicContentSize
            size.width = max(minimumWidth, size.width)
            if !isCheckbox { size.height = AuvGitDialogButtonStyle.height }
            return size
        }
        override var acceptsFirstResponder: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
        override var canBecomeKeyView: Bool { acceptsFirstResponder && window != nil }
        override func becomeFirstResponder() -> Bool { needsDisplay = true; noteFocusRingMaskChanged(); return acceptsFirstResponder }
        override func resignFirstResponder() -> Bool { needsDisplay = true; noteFocusRingMaskChanged(); return true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window, window.sheetParent != nil || window is NSPanel {
                DialogAppearance.configureDefaultButton(in: window)
            }
        }
        @objc func invoke(_ sender: Any?) {
            let sourceWindow = window
            activate?()
            if declaredKeyEquivalent == "\u{1b}" { DialogAppearance.dismissSheet(in: sourceWindow) }
        }
        override func keyDown(with event: NSEvent) {
            if isCheckbox, event.keyCode == 49,
               event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
                if isEnabled && !event.isARepeat { invoke(nil) }
                return
            }
            super.keyDown(with: event)
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if event.keyCode == 53,
               event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty, isEnabled {
                if let escapeAction { escapeAction(); return true }
                if declaredKeyEquivalent == "\u{1b}" { invoke(nil); return true }
            }
            return super.performKeyEquivalent(with: event)
        }
    }
    func makeNSView(context: Context) -> Button {
        let button = Button(title: label, target: nil, action: nil)
        button.cell = Button.Cell(textCell: label)
        button.target = button; button.action = #selector(Button.invoke(_:))
        button.bezelStyle = .rounded
        button.isCheckbox = checked != nil
        button.isRadio = radio
        button.minimumWidth = minimumWidth
        button.setButtonType(checked == nil ? .momentaryPushIn : radio ? .radio : .switch)
        button.controlSize = nativeControlSize
        button.font = .systemFont(ofSize: NSFont.systemFontSize(for: button.controlSize))
        button.focusRingType = button.isCheckbox ? .exterior : .none
        NativeFocusAppearance.rememberOriginalRing(for: button)
        return button
    }
    func updateNSView(_ button: Button, context: Context) {
        button.title = label; button.setAccessibilityLabel(label)
        button.minimumWidth = minimumWidth
        button.isEnabled = enabled; button.activate = action
        button.escapeAction = escapeAction
        button.keyEquivalent = keyEquivalent.isEmpty && prominent && checked == nil ? "\r" : keyEquivalent; button.keyEquivalentModifierMask = []
        button.declaredKeyEquivalent = button.keyEquivalent
        button.isPrimaryAction = prominent && checked == nil
        if button.isCheckbox != (checked != nil) || button.isRadio != radio {
            button.setButtonType(checked == nil ? .momentaryPushIn : radio ? .radio : .switch)
            button.isCheckbox = checked != nil
            button.isRadio = radio
        }
        // AppKit type changes reset cell metrics. Configure type first, then
        // apply the same size/font on creation and every state update.
        button.controlSize = nativeControlSize
        button.font = .systemFont(ofSize: NSFont.systemFontSize(for: button.controlSize))
        button.bezelColor = prominent ? .controlAccentColor : nil
        button.contentTintColor = tint
        if let checked { button.state = checked ? .on : .off }
        scope?.register(button)
        if let window = button.window, window.sheetParent != nil || window is NSPanel {
            DialogAppearance.configureDefaultButton(in: window)
        }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Button, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}
