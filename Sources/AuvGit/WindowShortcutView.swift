import AppKit

/// Owns the AppKit monitor and limits shortcut dispatch to its attached window.
class WindowShortcutView: NSView {
    var shortcuts = KeyboardShortcuts.shared
    var monitoredEvents: NSEvent.EventTypeMask { .keyDown }
    private var monitor: Any?

    final override func hitTest(_ point: NSPoint) -> NSView? { nil }

    final override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        shortcutWindowDidChange()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: monitoredEvents) { [weak self] event in
            guard let self else { return event }
            if event.type == .leftMouseDown {
                self.observedMouseDown()
                return event
            }
            return self.handle(event)
        }
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

    func shortcutWindowDidChange() {}
    func observedMouseDown() {}
    func handleKeyDown(_ event: NSEvent, in window: NSWindow) -> NSEvent? { event }

    final var shortcutWindow: NSWindow? {
        guard let window, window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor else { return nil }
        return window
    }

    final func handle(_ event: NSEvent) -> NSEvent? {
        guard let window = shortcutWindow, event.window === window else { return event }
        return handleKeyDown(event, in: window)
    }
}
