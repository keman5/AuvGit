import AppKit
import SwiftUI

final class DialogPanel: NSPanel {
    var dismissAction: (() -> Void)?
    var forceClose: (() -> Void)?
    var presentedItemID: AnyHashable?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) {
        if let dismissAction { dismissAction() }
        else { super.cancelOperation(sender) }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           !hasActiveSheet, let dismissAction {
            dismissAction()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class DialogHostingView: NSHostingView<AnyView> {
    var onLayout: (() -> Void)?
    override func layout() {
        super.layout()
        onLayout?()
    }
}

struct DialogSheetAnchor: NSViewRepresentable {
    let itemID: AnyHashable?
    let focusesOnPresentation: Bool
    let onDismiss: (() -> Void)?
    let forceClose: () -> Void
    let makeContent: () -> AnyView

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        update(view)
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        update(view)
    }

    func update(_ view: AnchorView) {
        view.itemID = itemID
        view.focusesOnPresentation = focusesOnPresentation
        view.onDismiss = onDismiss
        view.forceClose = forceClose
        view.makeContent = makeContent
        view.syncPresentation()
    }

    @MainActor
    final class AnchorView: NSView {
        var itemID: AnyHashable?
        var focusesOnPresentation = false
        var onDismiss: (() -> Void)?
        var forceClose: (() -> Void)?
        var makeContent: (() -> AnyView)?

        var presentedItemID: AnyHashable?
        var panel: DialogPanel?
        var hostingView: DialogHostingView?
        weak var parentWindow: NSWindow?
        var eventMonitor: Any?
        var observers: [NSObjectProtocol] = []

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== parentWindow, panel != nil {
                dismissPanel(notifyOnDismiss: false)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncPresentation()
        }

        func syncPresentation() {
            guard let itemID else {
                if panel != nil { dismissPanel(notifyOnDismiss: true) }
                return
            }
            if let panel {
                if presentedItemID != itemID {
                    dismissPanel(notifyOnDismiss: false)
                } else {
                    hostingView?.rootView = wrappedContent()
                    updateContentSize()
                    DialogAppearance.configureDefaultButton(in: panel)
                    return
                }
            }
            guard let window else { return }
            present(in: window, itemID: itemID)
        }

        func wrappedContent() -> AnyView {
            let dismissAction: @MainActor @Sendable () -> Void = { [weak self] in self?.forceClose?() }
            let body = makeContent?() ?? AnyView(EmptyView())
            return AnyView(
                body
                    .environment(\.auvGitDismiss, dismissAction)
                    .buttonStyle(AuvGitDialogButtonStyle())
                    .nativeFocusRoot(focusesOnPresentation: focusesOnPresentation)
                    .environment(\.isEnabled, true)
                    .background(AuvGitStyle.chrome)
            )
        }

        func present(in parent: NSWindow, itemID: AnyHashable) {
            guard !DialogAppearance.hasPresentedSheet(in: parent, itemID: itemID) else {
                DispatchQueue.main.async { [weak self] in self?.forceClose?() }
                return
            }
            let host = DialogHostingView(rootView: wrappedContent())
            host.onLayout = { [weak self] in self?.updateContentSize() }

            let desired = host.fittingSize
            let targetSize = NSSize(width: max(1, desired.width), height: max(1, desired.height))
            let targetFrame = DialogAppearance.centeredSheetFrame(size: targetSize, relativeTo: parent)

            let dialog = DialogPanel(contentRect: targetFrame, styleMask: [.borderless], backing: .buffered, defer: false)
            dialog.isReleasedWhenClosed = false
            dialog.animationBehavior = .none
            dialog.hasShadow = true
            dialog.forceClose = { [weak self] in self?.forceClose?() }
            dialog.presentedItemID = itemID
            dialog.dismissAction = { [weak self] in
                guard let self, let dialog = self.panel else { return }
                @MainActor func cancelButton(in view: NSView) -> KeyViewProxy.Button? {
                    guard !view.isHiddenOrHasHiddenAncestor else { return nil }
                    if let button = view as? KeyViewProxy.Button, button.declaredKeyEquivalent == "\u{1b}" { return button }
                    return view.subviews.lazy.compactMap(cancelButton).first
                }
                if let content = dialog.contentView, let cancel = cancelButton(in: content) {
                    cancel.invoke(nil)
                } else {
                    self.forceClose?()
                }
            }
            dialog.contentView = host
            WindowFrameAppearance.clip(dialog)

            self.panel = dialog
            self.hostingView = host
            self.parentWindow = parent
            self.presentedItemID = itemID

            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] event in
                guard let self, let parent = self.parentWindow, let dialog = self.panel, dialog.isVisible else { return event }
                if event.window === parent {
                    if event.type != .scrollWheel { dialog.makeKey() }
                    return nil
                }
                return event
            }

            DialogAppearance.registerPresentedSheet(dialog, for: parent)
            if DialogAppearance.hasOlderPresentedSheet(before: dialog, in: parent) {
                DispatchQueue.main.async { [weak self, weak dialog, weak parent] in
                    guard let self, let dialog, let parent,
                          self.panel === dialog, dialog.isVisible,
                          DialogAppearance.hasOlderPresentedSheet(before: dialog, in: parent) else { return }
                    self.forceClose?()
                }
            }
            parent.addChildWindow(dialog, ordered: .above)
            dialog.makeKeyAndOrderFront(nil)
            if !focusesOnPresentation {
                dialog.makeFirstResponder(dialog)
            }
            DialogAppearance.configureDefaultButton(in: dialog)

            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: parent, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let dialog = self.panel, dialog.isVisible, !dialog.hasActiveSheet else { return }
                    dialog.makeKey()
                }
            })
            observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: parent, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismissPanel(notifyOnDismiss: false) }
            })
        }

        func updateContentSize() {
            guard let parent = parentWindow, let dialog = panel, let host = hostingView else { return }
            let desired = host.fittingSize
            guard desired.width > 0, desired.height > 0 else { return }
            let target = DialogAppearance.centeredSheetFrame(size: desired, relativeTo: parent)
            guard abs(target.width - dialog.frame.width) > 0.5 || abs(target.height - dialog.frame.height) > 0.5 else { return }
            dialog.setFrame(target, display: true)
        }

        func dismissPanel(notifyOnDismiss: Bool) {
            guard let dialog = panel else { return }
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor); self.eventMonitor = nil }
            DialogAppearance.unregisterPresentedSheet(dialog, for: parentWindow)
            let wasKey = dialog.isKeyWindow || NSApp.keyWindow === dialog
            parentWindow?.removeChildWindow(dialog)
            dialog.orderOut(nil)
            dialog.contentView = nil
            dialog.close()

            let parent = parentWindow
            let callback = notifyOnDismiss ? onDismiss : nil
            self.panel = nil
            self.hostingView = nil
            self.parentWindow = nil
            self.presentedItemID = nil

            if wasKey, let parent, parent.isVisible, NSApp.isActive, !parent.hasActiveSheet {
                parent.makeKey()
            }
            callback?()
        }
    }
}
