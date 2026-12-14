import AppKit
import SwiftUI
import Combine

/// AppKit owns the key-view order. Controls wait for Tab before entering the loop
/// unless a presentation explicitly opts into initial focus.
@MainActor
final class NativeFocusCoordinator: ObservableObject {
    @Published private(set) var showsKeyboardFocus = false
    private var appearance: NativeFocusAppearance?
    private var appearanceSubscription: AnyCancellable?
    private final class Target {
        weak var view: NSView?
        var initial: Bool
        var request: UUID?
        var acknowledged: UUID?
        init(_ view: NSView, initial: Bool, request: UUID?) {
            self.view = view; self.initial = initial; self.request = request
        }
    }
    private var targets: [ObjectIdentifier: Target] = [:]
    private weak var window: NSWindow?
    private var pending: DispatchWorkItem?
    private var shouldRecalculateLoop = false
    // The entry responder must be unlinked from the window's responder chain
    // even when this coordinator is released off the main thread, which a
    // main-actor deinit cannot do; the box owns that cleanup.
    private let entryResponderBox = EntryResponderBox()
    private var entryResponder: EntryResponder? {
        get { entryResponderBox.responder }
        set { entryResponderBox.set(responder: newValue, window: window) }
    }
    var focusesOnPresentation = false
    private var presentationFocused = false
    private let observers = ObserverTokens()
    @MainActor
    fileprivate final class EntryResponder: NSResponder {
        weak var scope: NativeFocusCoordinator?
        init(scope: NativeFocusCoordinator) { self.scope = scope; super.init() }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 48, event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
               scope?.enterKeyViewLoop(backwards: event.modifierFlags.contains(.shift)) == true { return }
            super.keyDown(with: event)
        }
        override func insertTab(_ sender: Any?) {
            if scope?.enterKeyViewLoop(backwards: false) != true { super.insertTab(sender) }
        }
        override func insertBacktab(_ sender: Any?) {
            if scope?.enterKeyViewLoop(backwards: true) != true { super.insertBacktab(sender) }
        }
        func unlink(from window: NSWindow?) {
            var previous: NSResponder? = window
            var visited = Set<ObjectIdentifier>()
            while let node = previous, visited.insert(ObjectIdentifier(node)).inserted {
                if node.nextResponder === self { node.nextResponder = nextResponder; break }
                previous = node.nextResponder
            }
        }
    }
    deinit {
        if Thread.isMainThread { MainActor.assumeIsolated { pending?.cancel() } }
        // EntryResponderBox unlinks the responder on the main queue.
    }

    func attach(to window: NSWindow?) {
        guard let window else { return }
        let changedWindow = self.window !== window
        if changedWindow { removeEntryResponder(); presentationFocused = false }
        self.window = window
        if changedWindow {
            observers.set(NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification,
                object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.focusesOnPresentation,
                          !self.presentationFocused || self.window?.firstResponder === self.window,
                          self.window?.isVisible == true else { return }
                    self.schedule()
                }
            }, for: "presentation")
            observers.set(NotificationCenter.default.addObserver(forName: NSPopover.didShowNotification,
                object: nil, queue: .main) { [weak self] notification in
                let popover = notification.object as? NSPopover
                MainActor.assumeIsolated {
                    guard let self, self.focusesOnPresentation,
                          let popover,
                          popover.contentViewController?.view.window === self.window else { return }
                    // AppKit resets the responder while presenting the popover.
                    self.presentationFocused = false
                    self.schedule()
                }
            }, for: "popover")
            appearance = NativeFocusAppearance.forWindow(window)
            appearanceSubscription = appearance?.$isVisible.sink { [weak self] visible in
                MainActor.assumeIsolated {
                    guard self?.showsKeyboardFocus != visible else { return }
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.showsKeyboardFocus = self.appearance?.isVisible ?? false
                        }
                    }
                }
            }
        }
        entryResponderBox.set(responder: entryResponder, window: window)
        appearance?.navigationScope = self
        appearance?.scheduleApply()
        window.autorecalculatesKeyViewLoop = true
        if entryResponder == nil {
            let responder = EntryResponder(scope: self)
            responder.nextResponder = window.nextResponder
            window.nextResponder = responder
            entryResponder = responder
        }
        schedule(recalculatingLoop: changedWindow)
    }
    func register(_ view: NSView, initial: Bool = false, request: UUID? = nil) {
        let key = ObjectIdentifier(view)
        let changed: Bool
        if let target = targets[key] {
            changed = target.initial != initial || target.request != request
            target.initial = initial; target.request = request
        } else {
            targets[key] = Target(view, initial: initial, request: request)
            changed = true
        }
        schedule(recalculatingLoop: changed)
    }
    func unregister(_ view: NSView) {
        let removed = targets.removeValue(forKey: ObjectIdentifier(view)) != nil
        schedule(recalculatingLoop: removed)
    }
    func cancel() {
        pending?.cancel(); pending = nil; removeEntryResponder()
        observers.removeAll()
        appearanceSubscription = nil; appearance = nil
        window = nil
    }
    private func removeEntryResponder() {
        entryResponder?.unlink(from: window)
        entryResponder?.scope = nil; entryResponder = nil
    }
    func enterKeyViewLoop(backwards: Bool) -> Bool {
        guard let window, NativeFocusAppearance.hasContainerResponder(in: window), !window.hasActiveSheet else { return false }
        appearance?.beginNavigation()
        window.recalculateKeyViewLoop()
        let available = targets.values.filter { $0.view.map { isAvailable($0, in: window) } == true }
        if !backwards, let target = available.first(where: { $0.request != nil && $0.request != $0.acknowledged })
            ?? available.first(where: { $0.initial }), let view = target.view, window.makeFirstResponder(view) {
            target.acknowledged = target.request
            return true
        }
        // A button-only dialog already indicates its default action without
        // taking first responder. The first Tab advances from that cue rather
        // than apparently selecting the same action a second time.
        func hasInput(in view: NSView) -> Bool {
            guard !view.isHiddenOrHasHiddenAncestor else { return false }
            if let field = view as? NSTextField, field.isEditable, field.isEnabled { return true }
            if let editor = view as? NSTextView, editor.isEditable, !editor.isFieldEditor { return true }
            return view.subviews.contains { hasInput(in: $0) }
        }
        if let content = window.contentView, !hasInput(in: content),
           let button = window.defaultButtonCell?.controlView,
           let next = backwards ? button.previousValidKeyView : button.nextValidKeyView,
           isAvailable(next, in: window), window.makeFirstResponder(next) { return true }
        // NSWindow.selectNextKeyView cannot always enter a SwiftUI button loop
        // when the window itself owns first responder. Start at its content.
        if let content = window.contentView,
           let view = backwards ? content.previousValidKeyView : content.nextValidKeyView,
           window.makeFirstResponder(view) { return true }
        if backwards { window.selectPreviousKeyView(nil) } else { window.selectNextKeyView(nil) }
        return window.firstResponder !== window
    }
    func schedule(recalculatingLoop: Bool = false) {
        shouldRecalculateLoop = shouldRecalculateLoop || recalculatingLoop
        guard pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            self.refresh()
        }
        pending = work
        DispatchQueue.main.async(execute: work)
    }
    private func refresh() {
        guard let window else { return }
        if shouldRecalculateLoop { window.recalculateKeyViewLoop(); shouldRecalculateLoop = false }
        appearance?.scheduleApply()
        targets = targets.filter { $0.value.view != nil }
        if focusesOnPresentation, (!presentationFocused || window.firstResponder === window), window.isVisible, !window.hasActiveSheet {
            if window.isVisible && window.canBecomeKey { window.makeKey() }
            DialogAppearance.configureDefaultButton(in: window)
            let initial = targets.values.first { $0.initial && $0.view.map { isAvailable($0, in: window) } == true }?.view
            func input(in view: NSView) -> NSView? {
                guard !view.isHiddenOrHasHiddenAncestor else { return nil }
                if let field = view as? NSTextField, field.isEditable, isAvailable(field, in: window) { return field }
                if let editor = view as? NSTextView, editor.isEditable, !editor.isFieldEditor, isAvailable(editor, in: window) { return editor }
                return view.subviews.lazy.compactMap { input(in: $0) }.first
            }
            let editable = window.contentView.flatMap { input(in: $0) }
            let button = window.defaultButtonCell?.controlView.flatMap { isAvailable($0, in: window) ? $0 : nil }
            let fallback = window.contentView?.nextValidKeyView
            if let view = initial ?? button ?? editable ?? fallback, isAvailable(view, in: window) {
                if initial != nil { appearance?.preserveExplicitFocus() }
                else { appearance?.beginNavigation() }
                window.initialFirstResponder = view
                if window.makeFirstResponder(view) {
                    if !presentationFocused, let field = view as? NSTextField { field.selectText(nil) }
                    presentationFocused = true
                }
            }
        }
        guard !window.hasActiveSheet, appearance?.isVisible == true, window.firstResponder !== window else { return }
        let available = targets.values.filter { $0.view.map { isAvailable($0, in: window) } == true }
        if let target = available.first(where: { $0.request != nil && $0.request != $0.acknowledged }), let view = target.view,
           window.makeFirstResponder(view) {
            target.acknowledged = target.request
        }
    }
    private func isAvailable(_ view: NSView, in window: NSWindow) -> Bool {
        view.window === window && !view.isHiddenOrHasHiddenAncestor && view.acceptsFirstResponder && (view as? NSControl)?.isEnabled != false
    }
}

/// Lock-guarded owner for the entry responder and its window. Both are
/// main-actor types; the lock only guards the references themselves, and
/// unlinking is dispatched to the main queue. Hence unchecked Sendable.
private final class EntryResponderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedResponder: NativeFocusCoordinator.EntryResponder?
    private weak var storedWindow: NSWindow?

    var responder: NativeFocusCoordinator.EntryResponder? {
        lock.lock(); defer { lock.unlock() }
        return storedResponder
    }

    func set(responder: NativeFocusCoordinator.EntryResponder?, window: NSWindow?) {
        lock.lock(); storedResponder = responder; storedWindow = window; lock.unlock()
    }

    deinit {
        // Keep the responder alive until its weak chain links are repaired
        // on the UI thread, including standalone fields' fallback scopes.
        let responder = storedResponder, window = storedWindow
        DispatchQueue.main.async { MainActor.assumeIsolated { responder?.unlink(from: window) } }
    }
}
