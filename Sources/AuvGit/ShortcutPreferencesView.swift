import SwiftUI

struct ShortcutPreferencesView: View {
    @ObservedObject private var shortcuts = KeyboardShortcuts.shared
    @State private var drafts: [ShortcutCommand: ShortcutBinding] = [:]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(ShortcutCommand.allCases, id: \.self) { command in
                    let draft = Binding(
                        get: { drafts[command] ?? shortcuts.binding(command) },
                        set: { value in
                            drafts[command] = shortcuts.set(value, for: command) ? nil : value
                        }
                    )
                    ShortcutPreferenceRow(
                        title: shortcutText(command.title),
                        value: draft,
                        isValid: drafts[command].map { shortcuts.isValid($0, for: command) } ?? true
                    )
                    Divider()
                }
                Button(shortcutText("Restore Defaults")) {
                    shortcuts.restoreDefaults()
                    drafts = [:]
                }.padding(.top, 12)
            }.padding(.horizontal, 24).padding(.vertical, 12)
        }.controlSize(.small)
    }
}

private struct ShortcutPreferenceRow: View {
    let title: String
    @Binding var value: ShortcutBinding
    let isValid: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 13))
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 3) {
                    ShortcutModifiers(modifiers: $value.modifiers)
                        .fixedSize(horizontal: true, vertical: false).frame(height: 24)
                    ShortcutRecorder(value: value, label: title + ": " + shortcutText("Key")) { value = $0 }
                        .frame(width: 88, height: 24)
                        .overlay(alignment: .trailing) {
                            Button {
                                value = ShortcutBinding(key: "", modifiers: 0, enabled: value.enabled)
                            } label: {
                                Image(systemName: "xmark.circle").frame(width: 20, height: 24)
                            }.buttonStyle(.plain).padding(.trailing, 2)
                                .help(shortcutText("Clear Shortcut"))
                                .accessibilityLabel(title + ": " + shortcutText("Clear Shortcut"))
                        }
                }
                Toggle(shortcutText("Enabled"), isOn: $value.enabled)
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini).frame(width: 36).padding(.leading, 8)
                    .accessibilityLabel(title + ": " + shortcutText("Enabled"))
            }
            if !isValid {
                Text(shortcutText("Shortcut conflicts with another enabled action or needs Command/Control."))
                    .font(.caption).foregroundStyle(.orange)
            }
        }.padding(.vertical, 5)
    }
}
