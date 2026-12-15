import AppKit
import SwiftUI

/// History commands belong to their window; native text editing keeps copy and Return.
struct HistoryKeyboardRegion: NSViewRepresentable {
    var paneScoped = false
    var isActive = true
    var canPerform: (HistoryAction) -> Bool = { _ in true }
    let action: (HistoryAction) -> Void
    let find: () -> Void
    var navigate: (Bool) -> Void = { _ in }
    var showChanges: () -> Void = {}
    final class RegionView: WindowShortcutView {
        var paneScoped = false
        var canPerform: (HistoryAction) -> Bool = { _ in true }
        var action: (HistoryAction) -> Void = { _ in }
        var find: () -> Void = {}
        var navigate: (Bool) -> Void = { _ in }
        var showChanges: () -> Void = {}
        override func handleKeyDown(_ event: NSEvent, in window: NSWindow) -> NSEvent? {
            if paneScoped {
                guard let responder = window.firstResponder as? NSView,
                      sharesHostingSubtree(with: responder) else { return event }
                let visible = responder.visibleRect
                guard !visible.isEmpty, bounds.contains(convert(NSPoint(x: visible.midX, y: visible.midY), from: responder)) else { return event }
            }
            if ShortcutFocus.isInTerminal(window.firstResponder) || ShortcutFocus.isInComparison(window.firstResponder) { return event }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let key = event.charactersIgnoringModifiers?.lowercased()
            if window.firstResponder is NSTextView || window.firstResponder is NSTextField {
                if (key == "c" && modifiers == .command) || (key == "\r" && modifiers.isEmpty) { return event }
                if shortcuts.binding(.selectChildCommit).matches(event) || shortcuts.binding(.selectParentCommit).matches(event) { return event }
                if [.checkout, .rebase, .useCommitMessage, .showChanges].contains(where: { shortcuts.binding($0).matches(event) }) { return event }
            }
            if shortcuts.binding(.copyMessage).matches(event) {
                guard let responder = window.firstResponder as? NSView,
                      sharesHostingSubtree(with: responder),
                      bounds.contains(convert(NSPoint(x: responder.visibleRect.midX, y: responder.visibleRect.midY), from: responder)),
                      canPerform(.copyMessage) else { return event }
                action(.copyMessage); return nil
            }
            if shortcuts.binding(.showChanges).matches(event) { showChanges(); return nil }
            if shortcuts.binding(.selectChildCommit).matches(event) { navigate(true); return nil }
            if shortcuts.binding(.selectParentCommit).matches(event) { navigate(false); return nil }
            if shortcuts.binding(.find).matches(event) { find(); return nil }
            // The main workspace routes shared commands using the active store.
            // A nested history host may still be displaying an older snapshot.
            guard let command = ShortcutCommand.allCases.first(where: {
                $0.historyAction != nil && (!paneScoped || !$0.scopes.contains(.workspace)) && shortcuts.binding($0).matches(event)
            }),
                  let selectedAction = command.historyAction,
                  canPerform(selectedAction) else { return event }
            action(selectedAction); return nil
        }
    }
    func makeNSView(context: Context) -> RegionView { RegionView() }
    func updateNSView(_ view: RegionView, context: Context) {
        view.paneScoped = paneScoped
        view.isActive = isActive
        view.canPerform = canPerform
        view.action = action
        view.find = find
        view.navigate = navigate
        view.showChanges = showChanges
    }
}
