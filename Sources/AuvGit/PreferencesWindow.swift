import SwiftUI
import AppKit
import AuvGitLocalization

func prefsText(_ key: String) -> String { L10n.text(key, table: "Preferences") }

enum AuvGitPreferences {
    static var restoreRepositories: Bool { SettingsStore.shared.value(for: SettingsKeys.preferencesRestoreRepositories) }
    static var defaultMode: String { SettingsStore.shared.value(for: SettingsKeys.preferencesDefaultMode) == "history" ? "history" : "workspace" }
    static var doubleClick: String { SettingsStore.shared.value(for: SettingsKeys.preferencesDoubleClick) }
    static var historyPageSize: Int { min(1000, max(25, SettingsStore.shared.value(for: SettingsKeys.preferencesHistoryPageSize))) }
    static var backgroundRefresh: Bool { SettingsStore.shared.value(for: SettingsKeys.preferencesBackgroundRefresh) }
    static let pollIntervalRange = 30...300
    static var pollInterval: Double {
        let value = SettingsStore.shared.value(for: SettingsKeys.preferencesPollInterval)
        return Double(pollIntervalSeconds(value))
    }
    static func pollIntervalSeconds(_ value: Double) -> Int {
        let range = pollIntervalRange
        guard value.isFinite else { return Int(SettingsKeys.preferencesPollInterval.defaultValue) }
        return Int(min(Double(range.upperBound), max(Double(range.lowerBound), value)).rounded())
    }
    static func matches(_ path: String, query: String, caseMode: String? = nil) -> Bool {
        let mode = caseMode ?? SettingsStore.shared.value(for: SettingsKeys.preferencesFilterCase)
        let exact = mode == "exact" || (mode == "smart" && query != query.lowercased())
        return path.range(of: query, options: exact ? [] : [.caseInsensitive, .diacriticInsensitive]) != nil
    }
    @MainActor static func applyAppearance() {
        switch SettingsStore.shared.value(for: SettingsKeys.preferencesTheme) {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }
}
func preferencesDate(_ date: Date, style: String? = nil) -> String {
    switch style ?? SettingsStore.shared.value(for: SettingsKeys.preferencesDateStyle) {
    case "relative":
        let formatter = RelativeDateTimeFormatter(); formatter.locale = L10n.locale; return formatter.localizedString(for: date, relativeTo: Date())
    case "date": return date.formatted(Date.FormatStyle(date: .numeric, time: .omitted).locale(L10n.locale))
    default: return date.formatted(Date.FormatStyle(date: .numeric, time: .standard).locale(L10n.locale))
    }
}

struct PreferencesWindow: View {
    @ObservedObject var store: RepositoryStore
    @SheetDismiss private var dismiss
    @State private var selected = "General"
    @State private var query = ""
    @State private var clearAction: String?
    @SettingsValue(SettingsKeys.languagePreference) private var language
    @SettingsValue(SettingsKeys.preferencesRestoreRepositories) private var restore
    @SettingsValue(SettingsKeys.preferencesDefaultMode) private var defaultMode
    @SettingsValue(SettingsKeys.preferencesTheme) private var theme
    @SettingsValue(SettingsKeys.preferencesDoubleClick) private var doubleClick
    @SettingsValue(SettingsKeys.preferencesFilterCase) private var filterCase
    @SettingsValue(SettingsKeys.preferencesHistoryPageSize) private var pageSize
    @SettingsValue(SettingsKeys.preferencesDateStyle) private var dateStyle
    @SettingsValue(SettingsKeys.preferencesBackgroundRefresh) private var background
    @SettingsValue(SettingsKeys.preferencesPollInterval) private var interval
    private let categories = ["General", "Appearance", "Editor", "History", "Commands and Git", "Network and Authentication", "External Tools", "Keyboard Shortcuts", "Git Flow and Hosting", "Updates", "Privacy", "Advanced"]
    private var searchTerms: [String: [String]] {
        ["General": ["Startup", "Reopen last repositories", "Default view for new repositories", "Double-click changed file", "Path filter case", "Smart case"],
         "Appearance": ["Theme", "Language", "Light", "Dark"], "History": ["Commits per page", "Commit dates", "Relative"],
         "Editor": ["Editor", "Font", "Font size", "Wrap lines", "Difference colors", "Syntax colors", "Character differences", "Highlight current line", "Synchronized scrolling", "Comparison layout", "Whitespace", "Tab", "Line numbers"], "Commands and Git": ["Git", "Commit", "Trim", "Executable", "Timeout", "Signing", "Email", "Identity", "Commit message cleanup"],
         "Network and Authentication": ["Proxy", "Authentication", "SSH", "Credentials", "Fetch", "Prune"], "External Tools": ["Compare", "Merge", "Tools", "Executable", "Arguments"],
         "Keyboard Shortcuts": ShortcutCommand.allCases.map(\.title), "Git Flow and Hosting": ["Feature", "Release", "Hotfix", "Review"],
         "Updates": ["Manifest", "Download"], "Privacy": ["Clear recent repositories…", "Clear session drafts…", "Telemetry"],
         "Advanced": ["Background refresh", "Polling interval (seconds)"]]
    }
    private var filtered: [String] { categories.filter { category in
        query.isEmpty || (category == "Editor" && ["Force text preview", "Text preview formats"].contains { previewText($0).localizedCaseInsensitiveContains(query) }) || ([category] + (searchTerms[category] ?? [])).contains { prefsText($0).localizedCaseInsensitiveContains(query) || (category == "Keyboard Shortcuts" && shortcutText($0).localizedCaseInsensitiveContains(query)) || $0.localizedCaseInsensitiveContains(query) }
    } }
    private func categoryIcon(_ category: String) -> String {
        switch category {
        case "General": return "slider.horizontal.3"
        case "Appearance": return "paintpalette"
        case "Editor": return "text.alignleft"
        case "History": return "clock.arrow.circlepath"
        case "Commands and Git": return "terminal"
        case "Network and Authentication": return "network"
        case "External Tools": return "wrench.and.screwdriver"
        case "Keyboard Shortcuts": return "keyboard"
        case "Git Flow and Hosting": return "arrow.triangle.branch"
        case "Updates": return "arrow.down.circle"
        case "Privacy": return "hand.raised"
        default: return "gearshape.2"
        }
    }
    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    StableTextField(prefsText("Search preferences"), text: $query, rounded: false)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel(prefsText("Clear search"))
                    }
                }.font(.system(size: 12)).padding(.horizontal, 9).padding(.vertical, 7)
                    .auvGitInputSurface().padding(.horizontal, 12).padding(.top, 14)
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(filtered, id: \.self) { category in
                            Button { selected = category } label: {
                                Label { Text(prefsText(category)).lineLimit(1) } icon: {
                                    Image(systemName: categoryIcon(category)).font(.system(size: 12)).frame(width: 17)
                                }.font(.system(size: 12, weight: selected == category ? .semibold : .regular))
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 6)
                                    .contentShape(Rectangle())
                            }.buttonStyle(PreferencesNavigationButtonStyle(selected: selected == category))
                        }
                    }.padding(.horizontal, 8).padding(.vertical, 4)
                }
            }.frame(width: 200).background(AuvGitStyle.sidebar)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(prefsText(filtered.isEmpty ? "Search preferences" : selected))
                        .font(.system(size: 18, weight: .semibold))
                    Text(selected == "Keyboard Shortcuts" ? shortcutText("Shortcuts apply to the current view; the same key can serve different views.") + "\n" + shortcutText("Letter shortcuts require Command or Control. Native text editing remains available in text fields.") : designText(selected == "Editor" ? "Configure code and difference display" : "Customize your AuvGit workspace"))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24).padding(.vertical, 12)
                Divider()
                if filtered.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "magnifyingglass").font(.system(size: 27, weight: .light)).foregroundStyle(.tertiary)
                        Text(prefsText("No matching preferences")).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                        Button(prefsText("Clear search")) { query = "" }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    page.scrollContentBackground(.hidden).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.background(AuvGitStyle.canvas)
        }.buttonBorderShape(.roundedRectangle(radius: 6)).frame(minWidth: 760, idealWidth: 1040, minHeight: 620, idealHeight: 780)
            .onChange(of: query) { _, _ in if !filtered.contains(selected), let first = filtered.first { selected = first } }
            .onChange(of: theme) { _, _ in AuvGitPreferences.applyAppearance() }
            .onExitCommand { if clearAction != nil { clearAction = nil } else { dismiss() } }
            .auvGitAlert(prefsText("Clear local records?"), isPresented: Binding(get: { clearAction != nil }, set: { if !$0 { clearAction = nil } })) {
                AuvGitAlertButton(prefsText("Cancel"), role: .cancel) { clearAction = nil }
                AuvGitAlertButton(prefsText("Clear"), role: .destructive) { if clearAction == "recent" { store.clearRecentRepositories() } else { store.clearSessionDrafts() }; clearAction = nil }
            } message: { Text(prefsText(clearAction == "recent" ? "Only the recent repository list is cleared. Repository files remain on disk." : "Saved view state and commit drafts are cleared, including the current draft. Repository files and commits remain on disk.")) }
    }
    @ViewBuilder private var page: some View {
        switch selected {
        case "Editor": EditorPreferencesView()
        case "External Tools": ExternalToolsPreferencesView()
        case "Commands and Git": GitPreferencesView()
        case "Network and Authentication": NetworkPreferencesView()
        case "Keyboard Shortcuts": ShortcutPreferencesView()
        case "Git Flow and Hosting": ExtensionsSettings(page: .workflow, store: store)
        case "Updates": ExtensionsSettings(page: .updates, store: store)
        default:
            Form {
                switch selected {
                case "General":
                    Section(prefsText("Startup")) {
                        Toggle(prefsText("Reopen last repositories"), isOn: $restore)
                        Text(prefsText("Disabling reopening preserves saved sessions and drafts.")).font(.caption).foregroundStyle(.secondary)
                        choices("Default view for new repositories", $defaultMode, [("workspace", "Working Tree"), ("history", "History")])
                    }
                    Section(prefsText("Files")) {
                        choices("Double-click changed file", $doubleClick, [("compare", "Compare"), ("stage", "Stage or unstage")])
                        Text(prefsText("Conflicted files always open comparison.")).font(.caption).foregroundStyle(.secondary)
                        choices("Path filter case", $filterCase, [("insensitive", "Ignore case"), ("exact", "Exact case"), ("smart", "Smart case")])
                        Text(prefsText("Smart case matches uppercase queries exactly; lowercase queries ignore case.")).font(.caption).foregroundStyle(.secondary)
                    }
                    Button(prefsText("Restore category defaults")) { restore = true; defaultMode = "workspace"; doubleClick = "compare"; filterCase = "insensitive" }
                case "Appearance":
                    choices("Theme", $theme, [("system", "Follow System"), ("light", "Light"), ("dark", "Dark")])
                    Picker(prefsText("Language"), selection: $language) { ForEach(AppLanguage.allCases) { Text($0.nativeName).tag($0.rawValue) } }.auvGitCompactPicker()
                    Button(prefsText("Restore category defaults")) { theme = "system"; language = "system" }
                case "History":
                    Stepper(prefsText("Commits per page") + ": \(pageSize)", value: $pageSize, in: 25...1000, step: 25)
                    choices("Commit dates", $dateStyle, [("datetime", "Date and time"), ("date", "Date"), ("relative", "Relative")])
                    Text(prefsText("Page size applies to the next history load.")).font(.caption).foregroundStyle(.secondary)
                    Button(prefsText("Restore category defaults")) { pageSize = 200; dateStyle = "datetime" }
                case "Privacy":
                    Text(prefsText("Preferences, recent paths, security-scoped bookmarks and session drafts are stored locally. AuvGit does not send telemetry. Network actions and update checks run when requested."))
                    Button(prefsText("Clear recent repositories…")) { clearAction = "recent" }
                    Button(prefsText("Clear session drafts…")) { clearAction = "session" }
                default:
                    Section(prefsText("Background refresh")) {
                        Toggle(prefsText("Refresh on filesystem changes and in background"), isOn: $background)
                        PollIntervalField(interval: $interval).disabled(!background)
                        Text(prefsText("Filesystem notifications are debounced. Manual refresh remains available.")).font(.caption).foregroundStyle(.secondary)
                        Button(prefsText("Restore refresh defaults")) {
                            background = true
                            interval = SettingsKeys.preferencesPollInterval.defaultValue
                        }
                    }
                }
            }.formStyle(.grouped).controlSize(.small)
        }
    }
    private func choices(_ title: String, _ value: Binding<String>, _ options: [(String, String)]) -> some View {
        Picker(prefsText(title), selection: value) { ForEach(options, id: \.0) { Text(prefsText($0.1)).tag($0.0) } }.auvGitCompactPicker()
    }
}

private struct PollIntervalField: View {
    @Binding var interval: Double
    @State private var draft = ""
    @FocusState private var editing: Bool
    private let range = AuvGitPreferences.pollIntervalRange

    var body: some View {
        let title = prefsText("Polling interval (seconds)")
        let seconds = AuvGitPreferences.pollIntervalSeconds(interval)
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, text: $draft)
                    .labelsHidden().textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing).monospacedDigit()
                    .frame(width: 64)
                    .focused($editing)
                    .onSubmit { commit() }
                Stepper(title, value: Binding(get: { seconds }, set: { set($0) }), in: range)
                    .labelsHidden().accessibilityValue(String(seconds))
            }
            .help("\(range.lowerBound)–\(range.upperBound)")
        }
        .onAppear { draft = String(seconds) }
        .onChange(of: interval) { _, _ in if !editing { draft = String(seconds) } }
        .onChange(of: editing) { _, editing in if !editing { commit() } }
        .onDisappear { if editing { commit() } }
    }

    private func commit() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        set(Int(normalized) ?? AuvGitPreferences.pollIntervalSeconds(interval))
    }

    private func set(_ seconds: Int) {
        let value = min(range.upperBound, max(range.lowerBound, seconds))
        draft = String(value)
        if interval != Double(value) { interval = Double(value) }
    }
}

struct PreferencesNavigationButtonStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(selected || configuration.isPressed ? Color.white : Color.primary)
            .background(selected || configuration.isPressed ? Color.blue : Color.clear, in: RoundedRectangle(cornerRadius: 6))
    }
}
