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
        /// AppKit otherwise dims the title while retaining the accent bezel.
        /// A muted surface keeps disabled actions distinct without dimming text.
        final class Cell: NSButtonCell {
            private var usesDisabledPalette: Bool {
                guard let button = controlView as? Button else { return false }
                return button.isPrimaryAction && !button.isCheckbox && !button.isEnabled
            }
            override func drawBezel(withFrame frame: NSRect, in controlView: NSView) {
                guard usesDisabledPalette else { super.drawBezel(withFrame: frame, in: controlView); return }
                let dark = controlView.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                (dark ? NSColor(srgbRed: 0.20, green: 0.26, blue: 0.33, alpha: 1)
                      : NSColor(srgbRed: 0.85, green: 0.89, blue: 0.94, alpha: 1)).setFill()
                NSBezierPath(roundedRect: frame.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
            }
            override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in controlView: NSView) -> NSRect {
                guard usesDisabledPalette else { return super.drawTitle(title, withFrame: frame, in: controlView) }
                let dark = controlView.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                let readableTitle = NSMutableAttributedString(attributedString: title)
                readableTitle.addAttribute(.foregroundColor,
                    value: dark ? NSColor(srgbRed: 0.85, green: 0.89, blue: 0.94, alpha: 1)
                                : NSColor(srgbRed: 0.25, green: 0.30, blue: 0.37, alpha: 1),
                    range: NSRange(location: 0, length: readableTitle.length))
                readableTitle.draw(in: frame)
                return frame
            }
        }
        var activate: (() -> Void)?
        var escapeAction: (() -> Void)?
        var declaredKeyEquivalent: String?
        var isPrimaryAction = false
        var isCheckbox = false
        var isRadio = false
        private(set) var showsDefaultActionFocus = false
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
        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            // Borderless dialog panels do not reliably paint AppKit's automatic
            // ring after traversing the key-view loop. Use the same native mask
            // as the default-action cue for the actual keyboard target too.
            let keyboardFocus = isEnabled && window?.isKeyWindow == true &&
                window?.firstResponder === self && NativeFocusAppearance.isVisible(in: window)
            guard showsDefaultActionFocus || keyboardFocus else { return }
            // Use the native bezel mask, not the view's layout rectangle. The
            // latter includes alignment padding and makes the default taller.
            NSGraphicsContext.saveGraphicsState()
            NSFocusRingPlacement.only.set()
            super.drawFocusRingMask()
            NSGraphicsContext.restoreGraphicsState()
        }
        override var intrinsicContentSize: NSSize {
            var size = super.intrinsicContentSize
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
        button.setButtonType(checked == nil ? .momentaryPushIn : radio ? .radio : .switch)
        button.controlSize = nativeControlSize
        button.font = .systemFont(ofSize: NSFont.systemFontSize(for: button.controlSize))
        button.focusRingType = .exterior
        NativeFocusAppearance.rememberOriginalRing(for: button)
        return button
    }
    func updateNSView(_ button: Button, context: Context) {
        button.title = label; button.setAccessibilityLabel(label)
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
        CGSize(width: max(minimumWidth, nsView.intrinsicContentSize.width),
               height: checked == nil ? AuvGitDialogButtonStyle.height : nsView.intrinsicContentSize.height)
    }
}
