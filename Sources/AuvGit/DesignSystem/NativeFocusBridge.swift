import AppKit
import SwiftUI
import Combine

private struct NativeFocusScopeKey: EnvironmentKey {
    static let defaultValue: NativeFocusCoordinator? = nil
}
extension EnvironmentValues {
    var nativeFocusScope: NativeFocusCoordinator? {
        get { self[NativeFocusScopeKey.self] }
        set { self[NativeFocusScopeKey.self] = newValue }
    }
}

struct NativeFocusBridge: NSViewRepresentable {
    let scope: NativeFocusCoordinator
    var focusesOnPresentation = false
    func makeNSView(context: Context) -> RootView {
        scope.focusesOnPresentation = focusesOnPresentation
        return RootView(scope: scope)
    }
    func updateNSView(_ view: RootView, context: Context) {
        scope.focusesOnPresentation = focusesOnPresentation
        scope.attach(to: view.window); scope.schedule()
    }
    static func dismantleNSView(_ view: RootView, coordinator: ()) { view.scope.cancel() }
    final class RootView: NSView {
        let scope: NativeFocusCoordinator
        init(scope: NativeFocusCoordinator) { self.scope = scope; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); scope.attach(to: window) }
    }
}

private struct NativeFocusRoot: ViewModifier {
    var reusingParent: Bool
    var focusesOnPresentation: Bool
    @Environment(\.nativeFocusScope) private var inherited
    @StateObject private var scope = NativeFocusCoordinator()
    @ViewBuilder func body(content: Content) -> some View {
        if reusingParent && inherited != nil { content }
        else {
            content.environment(\.nativeFocusScope, scope)
                .focusEffectDisabled(!scope.showsKeyboardFocus)
                .background(NativeFocusBridge(scope: scope, focusesOnPresentation: focusesOnPresentation).frame(width: 0, height: 0))
        }
    }
}
extension View {
    func nativeFocusRoot(reusingParent: Bool = false, focusesOnPresentation: Bool = false) -> some View {
        modifier(NativeFocusRoot(reusingParent: reusingParent, focusesOnPresentation: focusesOnPresentation))
    }
}

/// Native action/selection control whose whole label participates in hit testing.
/// NSButton supplies activation, accessibility actions and the system focus ring.
enum NativeFocusNavigation {
    static var editorHelp: String { workflowText("Use Control-Tab or Control-Shift-Tab to leave the terminal or code editor.") }
    /// Editors keep Tab for input; only this exact Control chord leaves them.
    @MainActor
    static func leaveEditor(_ event: NSEvent, from view: NSView) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard event.keyCode == 48, flags == .control || flags == [.control, .shift],
              let window = view.window, window.firstResponder === view, !window.hasActiveSheet else { return false }
        window.recalculateKeyViewLoop()
        if flags.contains(.shift) { window.selectPreviousKeyView(nil) }
        else { window.selectNextKeyView(nil) }
        return true
    }
}
