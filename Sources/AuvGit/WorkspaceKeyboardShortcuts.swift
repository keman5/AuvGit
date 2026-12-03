import AppKit
import SwiftUI

extension Notification.Name { static let auvGitWorkspaceShortcut = Notification.Name("AuvGitWorkspaceShortcut") }

struct WorkspaceKeyboardRegion: NSViewRepresentable {
    let action: (ShortcutCommand) -> Bool
    var onWindow: (NSWindow?) -> Void = { _ in }
    var menuAction: ((ShortcutCommand) -> Bool)? = nil
    final class RegionView: WindowShortcutView {
        var action: (ShortcutCommand) -> Bool = { _ in false }
        var onWindow: (NSWindow?) -> Void = { _ in }
        var menuAction: ((ShortcutCommand) -> Bool)?
        private var observer: NSObjectProtocol?
        override func shortcutWindowDidChange() {
            DispatchQueue.main.async { [weak self] in guard let self else { return }; onWindow(window) }
            if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
            guard window != nil else { return }
            observer = NotificationCenter.default.addObserver(forName: .auvGitWorkspaceShortcut, object: nil, queue: .main) { [weak self] notification in
                guard let self, let window = shortcutWindow,
                      let target = notification.userInfo?["window"] as? NSWindow, target === window,
                      let raw = notification.object as? String, let command = ShortcutCommand(rawValue: raw) else { return }
                _ = (menuAction ?? action)(command)
            }
        }
        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
        override func handleKeyDown(_ event: NSEvent, in window: NSWindow) -> NSEvent? {
            // SwiftTerm is an NSView, not an NSTextView. A remembered file scope
            // must not consume Return, Delete or shell editing chords from it.
            if ShortcutFocus.isInTerminal(window.firstResponder) { return event }
            let responder = window.firstResponder as? NSView
            let textEditing = (responder is NSTextView || responder is NSTextField) &&
                responder.map { WorkspaceFileFocus.isExposed($0, in: window) } == true
            for command in ShortcutCommand.allCases where (command.scopes.contains(.workspace) || command.scopes.contains(.files)) && shortcuts.binding(command).matches(event) {
                if textEditing && !command.worksWhileEditingText { continue }
                if (command == .reset || command == .resetAdvanced), ShortcutFocus.isInComparison(responder) { continue }
                if action(command) { return nil }
            }
            return event
        }
    }
    func makeNSView(context: Context) -> RegionView { RegionView() }
    func updateNSView(_ view: RegionView, context: Context) { view.action = action; view.onWindow = onWindow; view.menuAction = menuAction }
}
