import AppKit
import SwiftUI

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

    static func hasPresentedSheet(in parent: NSWindow, itemID: AnyHashable) -> Bool {
        presentedSheets[ObjectIdentifier(parent)]?.contains { $0.isVisible && $0.presentedItemID == itemID } == true
    }

    static func hasOlderPresentedSheet(before panel: DialogPanel, in parent: NSWindow) -> Bool {
        guard let list = presentedSheets[ObjectIdentifier(parent)] else { return false }
        return list.first { $0.isVisible } !== panel
    }

    static func registerPresentedSheet(_ panel: DialogPanel, for parent: NSWindow) {
        let key = ObjectIdentifier(parent)
        var list = presentedSheets[key] ?? []
        if !list.contains(where: { $0 === panel }) { list.append(panel) }
        presentedSheets[key] = list
    }

    static func unregisterPresentedSheet(_ panel: DialogPanel, for parent: NSWindow?) {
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
        let dismiss = { NSApp.stopModal(withCode: .alertThirdButtonReturn) }
        let buttons = [AuvGitAlertButton(save) { NSApp.stopModal(withCode: .alertFirstButtonReturn) },
                       AuvGitAlertButton(discard, role: .destructive) { NSApp.stopModal(withCode: .alertSecondButtonReturn) },
                       AuvGitAlertButton(cancel, role: .cancel, action: dismiss)]
        let window = alertPanel(title: title, message: message, buttons: buttons, dismiss: dismiss)
        window.center()
        let response = NSApp.runModal(for: window)
        window.orderOut(nil); window.close()
        return response
    }

    static func showError(_ error: Error, in parent: NSWindow?) {
        let error = error as NSError
        showError(error.localizedDescription, detail: error.localizedRecoverySuggestion, in: parent)
    }

    static func showError(_ title: String, detail: String? = nil, in parent: NSWindow? = nil) {
        let buttons = [AuvGitAlertButton(workflowText("Close"))]
        if let parent {
            weak var sheet: DialogPanel?
            let window = alertPanel(title: title, message: detail, buttons: buttons) { [weak parent] in
                if let parent, let sheet, parent.attachedSheet === sheet { parent.endSheet(sheet) }
            }
            sheet = window
            parent.beginSheet(window) { [weak window] _ in window?.close() }
        } else {
            let window = alertPanel(title: title, message: detail, buttons: buttons) { NSApp.stopModal() }
            window.center()
            NSApp.runModal(for: window)
            window.orderOut(nil); window.close()
        }
    }

    private static func alertPanel(title: String, message: String?, buttons: [AuvGitAlertButton], dismiss: @escaping () -> Void) -> DialogPanel {
        let window = DialogPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.dismissAction = dismiss
        let host = NSHostingView(rootView: AuvGitAlertView(title: title, message: Group {
            if let message { Text(message) }
        }, buttons: buttons, close: dismiss)
            .background(Color(nsColor: .windowBackgroundColor)).nativeFocusRoot())
        window.contentView = host
        window.setContentSize(host.fittingSize)
        style(window)
        return window
    }
}
