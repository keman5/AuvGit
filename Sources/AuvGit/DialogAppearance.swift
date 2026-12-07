import AppKit
import SwiftUI

struct AuvGitDialogButtonStyle: PrimitiveButtonStyle {
    static let minimumWidth: CGFloat = 80
    static let height: CGFloat = 28
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        let button = Button(role: configuration.role, action: configuration.trigger) {
            configuration.label.frame(minWidth: Self.minimumWidth)
        }
        Group {
            if prominent { button.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction) }
            else { button.buttonStyle(.bordered) }
        }.controlSize(.regular).frame(height: Self.height)
    }
}

/// Explicit dialog actions use the native button for rendering and activation.
struct DialogButton: View {
    @Environment(\.isEnabled) private var isEnabled
    let title: String
    var prominent = false
    var role: ButtonRole? = nil
    let action: () -> Void
    init(_ title: String, prominent: Bool = false, role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.title = title; self.prominent = prominent; self.role = role; self.action = action
    }
    var body: some View {
        KeyViewProxy(label: title, keyEquivalent: role == .cancel ? "\u{1b}" : "", prominent: prominent,
                     minimumWidth: AuvGitDialogButtonStyle.minimumWidth, tint: role == .destructive ? .systemRed : nil, action: action)
            .environment(\.isEnabled, role == .cancel || isEnabled)
    }
}

private struct AuvGitDismissKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var auvGitDismiss: (() -> Void)? {
        get { self[AuvGitDismissKey.self] }
        set { self[AuvGitDismissKey.self] = newValue }
    }
}

@propertyWrapper
struct SheetDismiss: DynamicProperty {
    @Environment(\.auvGitDismiss) private var sheetDismiss
    @Environment(\.dismiss) private var systemDismiss
    var wrappedValue: () -> Void {
        { (sheetDismiss ?? { systemDismiss() })() }
    }
}

extension NSWindow {
    @MainActor
    var hasActiveSheet: Bool {
        attachedSheet != nil || DialogAppearance.hasPresentedSheet(in: self)
    }
}

extension View {
    func auvGitPopover<Content: View>(isPresented: Binding<Bool>, arrowEdge: Edge = .top,
                                      @ViewBuilder content: @escaping () -> Content) -> some View {
        popover(isPresented: isPresented, arrowEdge: arrowEdge) { content().nativeFocusRoot() }
            .transaction(value: isPresented.wrappedValue) {
                $0.animation = nil
                $0.disablesAnimations = true
            }
    }
    func auvGitSheet<Content: View>(isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil,
                                    @ViewBuilder content: @escaping () -> Content) -> some View {
        background(
            DialogSheetAnchor(
                itemID: isPresented.wrappedValue ? AnyHashable(true) : nil,
                focusesOnPresentation: false,
                onDismiss: onDismiss,
                forceClose: { isPresented.wrappedValue = false },
                makeContent: { AnyView(content()) }
            )
        )
    }
    func auvGitSheet<Item: Identifiable, Content: View>(item: Binding<Item?>, onDismiss: (() -> Void)? = nil, focusesOnPresentation: Bool = false,
                                                       @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        background(
            DialogSheetAnchor(
                itemID: item.wrappedValue.map { AnyHashable($0.id) },
                focusesOnPresentation: focusesOnPresentation,
                onDismiss: onDismiss,
                forceClose: { item.wrappedValue = nil },
                makeContent: {
                    if let value = item.wrappedValue { AnyView(content(value)) }
                    else { AnyView(EmptyView()) }
                }
            )
        )
    }
    func auvGitAlert<Message: View>(_ title: String, isPresented: Binding<Bool>,
                                    @AuvGitAlertActions actions: @escaping () -> [AuvGitAlertButton],
                                    @ViewBuilder message: @escaping () -> Message) -> some View {
        auvGitSheet(isPresented: isPresented) {
            AuvGitAlertView(title: title, message: message(), buttons: actions()) { isPresented.wrappedValue = false }
        }
    }
    func auvGitAlert(_ title: String, isPresented: Binding<Bool>,
                     @AuvGitAlertActions actions: @escaping () -> [AuvGitAlertButton]) -> some View {
        auvGitAlert(title, isPresented: isPresented, actions: actions) { EmptyView() }
    }
    func auvGitAlert<Item: Identifiable>(item: Binding<Item?>, focusesOnPresentation: Bool = false,
                                         content: @escaping (Item) -> AuvGitAlert) -> some View {
        auvGitSheet(item: item, focusesOnPresentation: focusesOnPresentation) { value in
            let alert = content(value)
            AuvGitAlertView(title: alert.title, message: Text(alert.message), buttons: alert.buttons) { item.wrappedValue = nil }
        }
    }
}

struct AuvGitAlert {
    let title: String
    let message: String
    let buttons: [AuvGitAlertButton]
}

struct AuvGitAlertButton {
    let title: String
    let role: ButtonRole?
    let action: () -> Void
    var isDisabled = false
    init(_ title: String, role: ButtonRole? = nil, action: @escaping () -> Void = {}) {
        self.title = title; self.role = role; self.action = action
    }
    func disabled(_ value: Bool) -> Self { var button = self; button.isDisabled = value; return button }
}

@resultBuilder
enum AuvGitAlertActions {
    static func buildBlock(_ buttons: AuvGitAlertButton...) -> [AuvGitAlertButton] { buttons }
}

private struct AuvGitAlertView<Message: View>: View {
    let title: String
    let message: Message
    let buttons: [AuvGitAlertButton]
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(title).font(.headline)
            ViewThatFits(in: .vertical) {
                message.textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    message.textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }.frame(maxHeight: 320)
            HStack {
                ForEach(buttons.indices, id: \.self) { index in
                    let button = buttons[index]
                    KeyViewProxy(label: button.title,
                        keyEquivalent: button.role == .cancel ? "\u{1b}" :
                            index == DialogAppearance.defaultButtonIndex(buttons) ? "\r" : "",
                        prominent: index == DialogAppearance.defaultButtonIndex(buttons),
                        minimumWidth: AuvGitDialogButtonStyle.minimumWidth,
                        escapeAction: buttons.count == 1 && button.role == nil ? close : nil) { button.action(); close() }
                        .environment(\.isEnabled, button.role == .cancel || !button.isDisabled)
                }
            }.frame(maxWidth: .infinity)
        }.buttonStyle(AuvGitDialogButtonStyle()).padding(24).frame(width: 360).fixedSize(horizontal: false, vertical: true)
            .onExitCommand {
                if let cancel = buttons.first(where: { $0.role == .cancel }) {
                    cancel.action(); close()
                } else {
                    // Escape must never invoke an affirmative callback.
                    close()
                }
            }
    }
}

@MainActor
enum DialogAppearance {
    private static var presentedSheets: [ObjectIdentifier: [DialogPanel]] = [:]

    static func visibleWindow(for sheet: NSWindow) -> NSWindow {
        sheet
    }

    static func activeSheet(in window: NSWindow) -> NSWindow? {
        window.attachedSheet ?? presentedSheets[ObjectIdentifier(window)]?.last
    }

    static func hasPresentedSheet(in window: NSWindow) -> Bool {
        presentedSheets[ObjectIdentifier(window)]?.isEmpty == false
    }

    static func endActiveSheet(in window: NSWindow) {
        if let sheet = window.attachedSheet {
            window.endSheet(sheet)
        } else if let panel = presentedSheets[ObjectIdentifier(window)]?.last {
            panel.forceClose?()
        }
    }

    fileprivate static func hasPresentedSheet(in parent: NSWindow, itemID: AnyHashable) -> Bool {
        presentedSheets[ObjectIdentifier(parent)]?.contains { $0.isVisible && $0.presentedItemID == itemID } == true
    }

    fileprivate static func hasOlderPresentedSheet(before panel: DialogPanel, in parent: NSWindow) -> Bool {
        guard let list = presentedSheets[ObjectIdentifier(parent)] else { return false }
        return list.first { $0.isVisible } !== panel
    }

    fileprivate static func registerPresentedSheet(_ panel: DialogPanel, for parent: NSWindow) {
        let key = ObjectIdentifier(parent)
        var list = presentedSheets[key] ?? []
        if !list.contains(where: { $0 === panel }) { list.append(panel) }
        presentedSheets[key] = list
    }

    fileprivate static func unregisterPresentedSheet(_ panel: DialogPanel, for parent: NSWindow?) {
        guard let parent else { return }
        let key = ObjectIdentifier(parent)
        guard var list = presentedSheets[key] else { return }
        list.removeAll { $0 === panel }
        if list.isEmpty { presentedSheets.removeValue(forKey: key) }
        else { presentedSheets[key] = list }
    }

    static func boundedFrame(_ frame: NSRect, visibleFrame: NSRect) -> NSRect {
        let available = visibleFrame.insetBy(dx: 16, dy: 16)
        let size = NSSize(width: min(frame.width, max(1, available.width)),
                          height: min(frame.height, max(1, available.height)))
        return NSRect(x: max(available.minX, min(frame.minX, available.maxX - size.width)),
                      y: max(available.minY, min(frame.minY, available.maxY - size.height)),
                      width: size.width, height: size.height)
    }

    static func centeredSheetFrame(size: NSSize, relativeTo parent: NSWindow) -> NSRect {
        let screen = parent.screen?.visibleFrame ?? parent.frame
        let clamped = boundedFrame(NSRect(origin: .zero, size: size), visibleFrame: screen).size
        let origin = NSPoint(x: parent.frame.midX - clamped.width / 2,
                             y: parent.frame.midY - clamped.height / 2)
        return boundedFrame(NSRect(origin: origin, size: clamped), visibleFrame: screen)
    }

    static func fileListSummary(_ paths: [String]) -> String {
        paths.count > 20 ? interactionText("File Count Summary", paths.count) : paths.joined(separator: "\n")
    }

    static func prepareSheet(_ window: NSWindow) {
        guard !(window is DialogPanel) else { return }
        window.alphaValue = 0
        window.animationBehavior = .none
    }

    static func defaultButtonIndex(_ buttons: [AuvGitAlertButton]) -> Int? {
        buttons.firstIndex { !$0.isDisabled && $0.role == nil }
            ?? buttons.firstIndex { !$0.isDisabled && $0.role == .cancel }
            ?? buttons.firstIndex { !$0.isDisabled }
    }

    static func dismissSheet(in window: NSWindow?) {
        guard let panel = window as? DialogPanel else { return }
        panel.forceClose?()
    }

    static func style(_ window: NSWindow, forceClose: (() -> Void)? = nil) {
        if let panel = window as? DialogPanel, let forceClose {
            panel.forceClose = forceClose
        }
        if !(window is DialogPanel) {
            window.styleMask.insert([.titled, .fullSizeContentView])
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(button)?.isHidden = true
            }
            if window.sheetParent != nil, !NativeFocusAppearance.hasExplicitFocus(in: window) {
                window.makeFirstResponder(window)
            }
        }
        WindowFrameAppearance.clip(window)
        configureDefaultButton(in: window)
    }

    /// A default action is independent of the editor's first responder.
    static func configureDefaultButton(in window: NSWindow) {
        func buttons(in view: NSView) -> [NSButton] {
            guard !view.isHiddenOrHasHiddenAncestor else { return [] }
            if let button = view as? NSButton { return button.isEnabled ? [button] : [] }
            return view.subviews.flatMap { buttons(in: $0) }
        }
        guard let content = window.contentView else { return }
        let candidates = buttons(in: content)
        // NSWindow can rewrite its default cell's live key equivalent to Return.
        // Use declared actions so an early Cancel cannot outrank a later primary.
        func declaredKey(_ button: NSButton) -> String {
            (button as? KeyViewProxy.Button)?.declaredKeyEquivalent ?? button.keyEquivalent
        }
        let preferred = candidates.first { declaredKey($0) == "\r" }
            ?? candidates.first { ($0 as? KeyViewProxy.Button)?.isPrimaryAction == true || $0.bezelColor == .controlAccentColor }
            ?? candidates.last { declaredKey($0) == "\u{1b}" }
        window.defaultButtonCell = preferred?.cell as? NSButtonCell
        candidates.compactMap { $0 as? KeyViewProxy.Button }.forEach { $0.updateDefaultActionIndicator() }
    }

    static func confirmClose(message: String) -> NSApplication.ModalResponse {
        let title = compareText("Save changes before closing?")
        let save = compareText("Save")
        let discard = compareText("Discard Draft")
        let cancel = compareText("Cancel")
        let window = DialogPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        let dismiss = { NSApp.stopModal(withCode: .alertThirdButtonReturn) }
        window.dismissAction = dismiss
        let buttons = [AuvGitAlertButton(save) { NSApp.stopModal(withCode: .alertFirstButtonReturn) },
                       AuvGitAlertButton(discard, role: .destructive) { NSApp.stopModal(withCode: .alertSecondButtonReturn) },
                       AuvGitAlertButton(cancel, role: .cancel, action: dismiss)]
        let host = NSHostingView(rootView: AuvGitAlertView(title: title, message: Text(message), buttons: buttons, close: dismiss)
            .background(Color(nsColor: .windowBackgroundColor)).nativeFocusRoot())
        window.contentView = host
        window.setContentSize(host.fittingSize)
        style(window)
        window.center()
        let response = NSApp.runModal(for: window)
        window.orderOut(nil); window.close()
        return response
    }
}

private final class DialogPanel: NSPanel {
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

private final class DialogHostingView: NSHostingView<AnyView> {
    var onLayout: (() -> Void)?
    override func layout() {
        super.layout()
        onLayout?()
    }
}

private struct DialogSheetAnchor: NSViewRepresentable {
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

    private func update(_ view: AnchorView) {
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

        private var presentedItemID: AnyHashable?
        private var panel: DialogPanel?
        private var hostingView: DialogHostingView?
        private weak var parentWindow: NSWindow?
        private var eventMonitor: Any?
        private var observers: [NSObjectProtocol] = []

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

        private func wrappedContent() -> AnyView {
            let dismissAction: () -> Void = { [weak self] in self?.forceClose?() }
            let body = makeContent?() ?? AnyView(EmptyView())
            return AnyView(
                body
                    .environment(\.auvGitDismiss, dismissAction)
                    .nativeFocusRoot(focusesOnPresentation: focusesOnPresentation)
                    .environment(\.isEnabled, true)
                    .background(AuvGitStyle.chrome)
            )
        }

        private func present(in parent: NSWindow, itemID: AnyHashable) {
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

        private func updateContentSize() {
            guard let parent = parentWindow, let dialog = panel, let host = hostingView else { return }
            let desired = host.fittingSize
            guard desired.width > 0, desired.height > 0 else { return }
            let target = DialogAppearance.centeredSheetFrame(size: desired, relativeTo: parent)
            guard abs(target.width - dialog.frame.width) > 0.5 || abs(target.height - dialog.frame.height) > 0.5 else { return }
            dialog.setFrame(target, display: true)
        }

        private func dismissPanel(notifyOnDismiss: Bool) {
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
