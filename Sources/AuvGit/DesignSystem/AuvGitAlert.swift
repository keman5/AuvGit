import AppKit
import SwiftUI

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

struct AuvGitAlertView<Message: View>: View {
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
