import AppKit

/// Supplies modal state without asking AppKit to present the parent window.
final class ShortcutTestWindow: NSWindow {
    var simulatedSheet: NSWindow?

    override var attachedSheet: NSWindow? { simulatedSheet }
}
