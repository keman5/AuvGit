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
    static let defaultValue: (@MainActor @Sendable () -> Void)? = nil
}

extension EnvironmentValues {
    var auvGitDismiss: (@MainActor @Sendable () -> Void)? {
        get { self[AuvGitDismissKey.self] }
        set { self[AuvGitDismissKey.self] = newValue }
    }
}

@propertyWrapper
struct SheetDismiss: DynamicProperty {
    @Environment(\.auvGitDismiss) private var sheetDismiss
    @Environment(\.dismiss) private var systemDismiss
    @MainActor var wrappedValue: () -> Void {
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
    func auvGitSheet<Content: View>(isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil, focusesOnPresentation: Bool = false,
                                    @ViewBuilder content: @escaping () -> Content) -> some View {
        background(
            DialogSheetAnchor(
                itemID: isPresented.wrappedValue ? AnyHashable(true) : nil,
                focusesOnPresentation: focusesOnPresentation,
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
