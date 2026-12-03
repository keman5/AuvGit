import AppKit
import SwiftUI

/// A native field keeps empty replacement fields clickable and provides explicit
/// Return / Shift-Return / Escape handling without stealing the editor's focus.
struct ComparisonSearchField: NSViewRepresentable {
    @Environment(\.nativeFocusScope) private var scope
    @Environment(\.isEnabled) private var enabled
    @Binding var text: String
    let placeholder: String
    var initialFocus = false
    let onNavigate: (Bool) -> Void
    let onEscape: () -> Void
    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ComparisonSearchField
        let fallbackScope = NativeFocusCoordinator()
        init(_ parent: ComparisonSearchField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            publishCommittedText(in: field)
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            publishCommittedText(in: field)
        }
        private func publishCommittedText(in field: NSTextField) {
            let editor = field.currentEditor() as? NSTextView
            guard editor?.hasMarkedText() != true else { return }
            let value = editor?.string ?? field.stringValue
            if parent.text != value { parent.text = value }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // Let the IME confirm/cancel candidates before handling search commands.
            guard !textView.hasMarkedText() else { return false }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) || commandSelector == #selector(NSResponder.insertLineBreak(_:)) {
                parent.onNavigate(!(NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false)); return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) { parent.onEscape(); return true }
            return false
        }
    }
    static func isEditingQuery(in window: NSWindow) -> Bool {
        guard window.attachedSheet == nil else { return false }
        if (window.childWindows ?? []).contains(where: { $0.isVisible && isEditingQuery(in: $0) }) { return true }
        guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = window.contentView.flatMap({ query(in: $0) }) else { return false }
        return field.currentEditor() === editor
    }
    static func focusQuery(in window: NSWindow) -> Bool {
        guard window.attachedSheet == nil else { return false }
        for child in window.childWindows ?? [] where child.isVisible {
            if focusQuery(in: child) { return true }
        }
        guard let field = window.contentView.flatMap({ query(in: $0) }) else { return false }
        return field.focusAndSelect()
    }
    private static func query(in view: NSView) -> ClickableSearchTextField? {
        guard !view.isHiddenOrHasHiddenAncestor else { return nil }
        if let field = view as? ClickableSearchTextField, field.isQuery { return field }
        return view.subviews.lazy.compactMap { query(in: $0) }.first
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTextField {
        let field = ClickableSearchTextField()
        field.isQuery = initialFocus
        field.cell = StableSingleLineCell(textCell: "")
        field.isEditable = true; field.isSelectable = true
        field.isBezeled = true; field.bezelStyle = .roundedBezel
        field.font = .systemFont(ofSize: 12)
        field.delegate = context.coordinator
        field.setAccessibilityLabel(placeholder)
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.isEnabled != enabled { field.isEnabled = enabled }
        let editor = field.currentEditor() as? NSTextView
        // An older search can finish while the IME owns the field editor.
        // Never overwrite composition with the last committed binding value.
        if editor?.hasMarkedText() != true, (editor?.string ?? field.stringValue) != text {
            field.stringValue = text
        }
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
        let focusScope = scope ?? context.coordinator.fallbackScope
        if scope == nil { focusScope.attach(to: field.window) }
        focusScope.register(field, initial: initialFocus)
        if scope == nil && field.window == nil {
            DispatchQueue.main.async { [weak field, weak focusScope] in focusScope?.attach(to: field?.window) }
        }
    }
}
private final class ClickableSearchTextField: NSTextField {
    var isQuery = false
    func focusAndSelect() -> Bool {
        guard let window, !isHiddenOrHasHiddenAncestor, isEnabled else { return false }
        NativeFocusAppearance.forWindow(window).beginNavigation()
        guard window.makeFirstResponder(self) else { return false }
        window.makeKey()
        selectText(nil)
        return true
    }
    override func accessibilityPerformPress() -> Bool {
        guard window?.makeFirstResponder(self) == true else { return false }
        return true
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }
}
