import AppKit

/// Supplies modal state without asking AppKit to present the parent window.
final class ShortcutTestWindow: NSWindow {
    var simulatedSheet: NSWindow?
    var simulatesKeyWindow = false

    override var attachedSheet: NSWindow? { simulatedSheet }
    override var isKeyWindow: Bool { simulatesKeyWindow || super.isKeyWindow }
}
