import AppKit
import SwiftUI

extension Notification.Name { static let auvGitWorkspaceShortcut = Notification.Name("AuvGitWorkspaceShortcut") }

struct WorkspaceKeyboardRegion: NSViewRepresentable {
    let action: (ShortcutCommand) -> Bool
    var onWindow: (NSWindow?) -> Void = { _ in }
    var menuAction: ((ShortcutCommand) -> Bool)? = nil
    @MainActor
    final class RegionView: WindowShortcutView {
        var action: (ShortcutCommand) -> Bool = { _ in false }
        var onWindow: (NSWindow?) -> Void = { _ in }
        var menuAction: ((ShortcutCommand) -> Bool)?
        private let observers = ObserverTokens()
        override func shortcutWindowDidChange() {
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { guard let self else { return }; self.onWindow(self.window) } }
            observers.remove(for: "shortcut")
            guard window != nil else { return }
            observers.set(NotificationCenter.default.addObserver(forName: .auvGitWorkspaceShortcut, object: nil, queue: .main) { [weak self] notification in
                let target = notification.userInfo?["window"] as? NSWindow
                let raw = notification.object as? String
                MainActor.assumeIsolated {
                    guard let self, let window = self.shortcutWindow,
                          let target, target === window,
                          let raw, let command = ShortcutCommand(rawValue: raw) else { return }
                    if command == .resetAdvanced {
                        _ = self.action(command)
                    } else {
                        _ = (self.menuAction ?? self.action)(command)
                    }
                }
            }, for: "shortcut")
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
                if command == .reset, ShortcutFocus.isInComparison(responder) { continue }
                if action(command) { return nil }
            }
            return event
        }
    }
    func makeNSView(context: Context) -> RegionView { RegionView() }
    func updateNSView(_ view: RegionView, context: Context) { view.action = action; view.onWindow = onWindow; view.menuAction = menuAction }
}
