import AppKit

/// Owns the AppKit monitor and limits shortcut dispatch to its attached window.
class WindowShortcutView: NSView {
    var shortcuts = KeyboardShortcuts.shared
    var isActive = true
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
        guard isActive, let window, !window.hasActiveSheet, !isHiddenOrHasHiddenAncestor else { return nil }
        return window
    }

    final func sharesHostingSubtree(with responder: NSView) -> Bool {
        func enclosingHostingView(of view: NSView) -> NSView? {
            var cursor: NSView? = view
            while let current = cursor {
                if NSStringFromClass(type(of: current)).contains("HostingView") { return current }
                cursor = current.superview
            }
            return nil
        }
        return enclosingHostingView(of: self) === enclosingHostingView(of: responder)
    }

    final func handle(_ event: NSEvent) -> NSEvent? {
        guard let window = shortcutWindow, event.window === window else { return event }
        return handleKeyDown(event, in: window)
    }
}
