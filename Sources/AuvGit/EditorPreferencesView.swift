import SwiftUI
import AppKit
import AuvGitLocalization

func editorPrefsText(_ key: String) -> String { L10n.text(key, table: "EditorPreferences") }

enum EditorPreferences {
    static func color(_ value: String, fallback: NSColor) -> NSColor {
        guard value.count == 6, let rgb = UInt32(value, radix: 16) else { return fallback }
        return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
    static func reset() { SettingsStore.shared.resetEditorPreferences() }
    static func font(name: String, size: Double) -> NSFont { NSFont(name: name, size: CGFloat(min(32, max(9, size)))) ?? .monospacedSystemFont(ofSize: CGFloat(min(32, max(9, size))), weight: .regular) }
}

struct EditorPreferencesView: View {
    @SettingsValue(SettingsKeys.editorAdditionColor) private var additionColor
    @SettingsValue(SettingsKeys.editorDeletionColor) private var deletionColor
    @SettingsValue(SettingsKeys.editorModificationColor) private var modificationColor
    @SettingsValue(SettingsKeys.editorFontName) private var fontName
    @SettingsValue(SettingsKeys.editorFontSize) private var fontSize
    @SettingsValue(SettingsKeys.editorFixedWidthOnly) private var fixedWidthOnly
    @SettingsValue(SettingsKeys.editorShowLineNumbers) private var numbers
    @SettingsValue(SettingsKeys.editorWrapLines) private var wraps
    @SettingsValue(SettingsKeys.editorTabWidth) private var tabWidth
    @SettingsValue(SettingsKeys.editorSynchronizeScroll) private var synchronized
    @SettingsValue(SettingsKeys.editorSyntaxHighlight) private var syntax
    @SettingsValue(SettingsKeys.editorCharacterDiff) private var characters
    @SettingsValue(SettingsKeys.editorShowWhitespace) private var whitespace
    @SettingsValue(SettingsKeys.editorHighlightCurrentLine) private var currentLine
    @SettingsValue(SettingsKeys.editorComparisonLayoutMode) private var layout
    @SettingsValue(SettingsKeys.editorDefaultDiffSideBySide) private var sideBySide
    @MainActor private static let availableFonts = NSFontManager.shared.availableFonts.sorted()
    @MainActor private static let fixedWidthFonts = availableFonts.filter { NSFont(name: $0, size: 12)?.isFixedPitch == true }
    private var fonts: [String] { fixedWidthOnly ? Self.fixedWidthFonts : Self.availableFonts }
    private func colorBinding(_ value: Binding<String>, fallback: NSColor) -> Binding<Color> {
        Binding(get: { Color(nsColor: EditorPreferences.color(value.wrappedValue, fallback: fallback)) }, set: { color in
            guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
            value.wrappedValue = String(format: "%02X%02X%02X", Int((rgb.redComponent * 255).rounded()), Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
        })
    }
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    TextPreviewPreferencesView()
                    section(designText("Font and layout")) {
                        DesignSettingRow(editorPrefsText("Font family"), detail: designText("Choose the editor font")) {
                            Picker(editorPrefsText("Font family"), selection: $fontName) {
                                Text(editorPrefsText("System monospace")).tag("")
                                if !fontName.isEmpty && !fonts.contains(fontName) { Text(fontName).tag(fontName) }
                                ForEach(fonts, id: \.self) { Text($0).tag($0) }
                            }.labelsHidden().frame(width: 220, alignment: .trailing)
                        }
                        Divider()
                        DesignSettingRow(editorPrefsText("Font size"), detail: designText("Size of the editor text")) {
                            Stepper("\(Int(fontSize))", value: $fontSize, in: 9...32).frame(width: 94, alignment: .trailing)
                        }
                        Divider()
                        DesignSettingRow(editorPrefsText("Tab width"), detail: designText("Spaces represented by one tab")) {
                            Stepper("\(tabWidth)", value: $tabWidth, in: 1...16).frame(width: 94, alignment: .trailing)
                        }
                        Divider()
                        settingToggle("Fixed width fonts only", $fixedWidthOnly)
                    }
                    section(designText("Editing behavior")) {
                        settingToggle("Line numbers", $numbers, "Show original source line numbers")
                        Divider()
                        settingToggle("Wrap lines", $wraps, "Wrap text to the available pane width")
                        Divider()
                        settingToggle("Synchronized scrolling", $synchronized, "Keep corresponding changes together")
                    }
                    section(editorPrefsText("Comparison layout")) {
                        DesignSettingRow(editorPrefsText("File comparison")) {
                            Picker(editorPrefsText("File comparison"), selection: $layout) {
                                Text(editorPrefsText("Automatic")).tag("automatic")
                                Text(editorPrefsText("Three columns")).tag("three")
                                Text(editorPrefsText("Two columns")).tag("two")
                                Text(editorPrefsText("Patch")).tag("patch")
                            }.labelsHidden().frame(width: 220, alignment: .trailing)
                        }
                        Divider()
                        settingToggle("Side by side diff", $sideBySide)
                        Divider()
                        settingToggle("Highlight current line", $currentLine)
                        Divider()
                        settingToggle("Show whitespace", $whitespace)
                        Divider()
                        settingToggle("Character differences", $characters)
                        Divider()
                        settingToggle("Syntax colors", $syntax)
                    }
                    section(editorPrefsText("Difference colors")) {
                        DesignSettingRow(editorPrefsText("Added")) {
                            ColorPicker(editorPrefsText("Added"), selection: colorBinding($additionColor, fallback: .systemGreen), supportsOpacity: false).labelsHidden()
                        }
                        Divider()
                        DesignSettingRow(editorPrefsText("Deleted")) {
                            ColorPicker(editorPrefsText("Deleted"), selection: colorBinding($deletionColor, fallback: .systemRed), supportsOpacity: false).labelsHidden()
                        }
                        Divider()
                        DesignSettingRow(editorPrefsText("Modified")) {
                            ColorPicker(editorPrefsText("Modified"), selection: colorBinding($modificationColor, fallback: .systemOrange), supportsOpacity: false).labelsHidden()
                        }
                        Button(editorPrefsText("Reset colors")) { additionColor = ""; deletionColor = ""; modificationColor = "" }.padding(.top, 8)
                    }
                    DesignCard(designText("Font preview")) {
                        Text("func compare(left: String, right: String) {\n    // AuvGit\n    return left == right\n}")
                            .font(Font(EditorPreferences.font(name: fontName, size: fontSize))).textSelection(.enabled)
                    }
                }.padding(24)
            }
            Divider()
            HStack(spacing: 12) {
                Button { EditorPreferences.reset() } label: { Label(editorPrefsText("Reset editor defaults"), systemImage: "arrow.counterclockwise") }
                Text(designText("Changes are applied immediately")).font(.caption).foregroundStyle(.secondary)
                Spacer()
            }.padding(.horizontal, 24).padding(.vertical, 14)
        }.tint(.blue)
    }
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 15, weight: .semibold))
            DesignCard { VStack(spacing: 0, content: content) }
        }
    }
    private func settingToggle(_ key: String, _ binding: Binding<Bool>, _ detail: String = "") -> some View {
        Toggle(isOn: binding) {
            VStack(alignment: .leading, spacing: 4) {
                Text(editorPrefsText(key)).font(.system(size: 13, weight: .medium))
                if !detail.isEmpty { Text(designText(detail)).font(.system(size: 11)).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.toggleStyle(.switch).controlSize(.mini).padding(.vertical, 7)

    }
}
