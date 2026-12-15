import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

private func diffText(_ key: String, _ arguments: CVarArg...) -> String {
    L10n.text(key, table: "Detail", arguments: arguments)
}

private func diffControlText(_ key: String) -> String {
    L10n.text(key, table: "DiffControls")
}

struct DiffPane: View {
    let text: String
    let title: String
    let isLoading: Bool
    var extraMenuItems: AnyView? = nil
    var preview: FileComparisonSnapshot? = nil
    @SettingsValue(SettingsKeys.editorDefaultDiffSideBySide) private var sideBySide
    var leftRevisionTitle: String? = nil
    var rightRevisionTitle: String? = nil
    var onOpenEditableComparison: ((ComparisonSearchOptions, String) -> Void)? = nil
    var forceCompact = false
    var standaloneShortcuts = false
    var isActive = true
    var scope: Binding<Bool>? = nil
    var scopeDisabled = false
    var openEditor: (() -> Void)? = nil
    var editorDisabled = false
    var initialSearchOptions = ComparisonSearchOptions()
    var initialReplacement = ""
    var onChangeTargets: ((ComparisonChangeTargets) -> Void)? = nil
    var externalChangeNavigation = 0
    @State private var hunk = 0
    @SettingsValue(SettingsKeys.editorWrapLines) private var wraps
    @SettingsValue(SettingsKeys.editorShowLineNumbers) private var lineNumbers
    @SettingsValue(SettingsKeys.editorSynchronizeScroll) private var synchronized
    @SettingsValue(SettingsKeys.editorFontSize) private var fontSize: Double
    @State private var searchOptions = ComparisonSearchOptions()
    @State private var replacement = ""
    @SettingsValue(SettingsKeys.diffCompact) private var compact
    @State private var searchStep = 0
    @State private var matchCount = 0
    @State private var matchIndex = 0
    @State private var searchError: String?
    @State private var openedDocumentIdentity = ""
    @State private var showSearch = false
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var changeCommands = ComparisonEditingCommands()
    @StateObject private var parseCache = ComparisonPatchCache()
    private static let empty = DiffParser.parse("")
    private var parsed: ParsedDiff { parseCache.value(for: text) ?? Self.empty }
    var body: some View {
        let diff = parsed
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    titleLabel.frame(minWidth: 120, alignment: .leading)
                    scopeControl
                    Spacer(minLength: 0)
                    hunkControls(diff)
                    displayControls
                }
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        titleLabel
                        Spacer(minLength: 0)
                        hunkControls(diff)
                    }
                    HStack(spacing: 8) {
                        scopeControl
                        displayControls
                        Spacer(minLength: 0)
                    }
                }
            }.controlSize(.small).padding(.horizontal, 12).padding(.vertical, 5).auvGitSectionChrome()
            if !isLoading {
                let modes = preview.flatMap { $0.head.modeChange(to: $0.worktree) }.map { [$0] } ?? diff.modeChanges
                ForEach(Array(modes.enumerated()), id: \.offset) { _, mode in
                    FileModeNotice(change: mode)
                }
            }
            if let preview { StaticComparisonView(snapshot: preview, showsControls: false) }
            else if text.isEmpty || parseCache.value(for: text) == nil {
                if isLoading || !text.isEmpty { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
                else { AuvGitEmptyState(title: diffText("diff.empty"), systemImage: "checkmark.circle") }
            }
            else {
                if parseCache.count > 1 { pageControls }
                if diff.isBinary { Label(diffText("diff.binary"), systemImage: "doc.zipper").font(.caption).padding(8).frame(maxWidth: .infinity, alignment: .leading).background(Color.orange.opacity(0.1)) }
                if diff.isTruncated { Text(diffText("diff.truncated", 20000)).font(.caption).padding(8).frame(maxWidth: .infinity, alignment: .leading).background(Color.orange.opacity(0.15)) }
                DiffTextSurface(diff: diff, sourceText: text, languagePath: title, documentIdentity: documentIdentity, sideBySide: sideBySide, selectedHunk: hunk, dark: colorScheme == .dark, wraps: wraps, lineNumbers: lineNumbers, synchronized: synchronized, fontSize: CGFloat(fontSize), compact: forceCompact || compact, searchOptions: searchOptions, searchStep: searchStep, matchCount: $matchCount, matchIndex: $matchIndex, searchError: $searchError, scrollsToFirstChange: openedDocumentIdentity != documentIdentity, onFirstScroll: { openedDocumentIdentity = documentIdentity }, changeCommands: changeCommands)
            }
        }.background(ComparisonKeyboardRegion(standalone: standaloneShortcuts, isActive: isActive, action: performShortcut))
            .background(AuvGitStyle.canvas).onChange(of: documentIdentity) { _, _ in hunk = 0; clearChangeNavigation() }
            .task(id: text) { await parseCache.load(text) }
            .onChange(of: externalChangeNavigation) { old, new in if supportsChangeNavigation { changeCommands.navigateChange(forward: new > old) } }
            .onChange(of: changeCommands.changeTargets) { _, value in onChangeTargets?(supportsChangeNavigation ? value : .empty) }
            .onChange(of: text) { _, _ in if !supportsChangeNavigation { clearChangeNavigation() } }
            .onChange(of: isLoading) { _, loading in if loading { clearChangeNavigation() } }
            .onChange(of: preview != nil) { _, value in if value { clearChangeNavigation() } }
            .onExitCommand { closeSearch() }
            .onAppear { onChangeTargets?(.empty); searchOptions = initialSearchOptions; replacement = initialReplacement }
            .onChange(of: initialSearchOptions) { _, value in searchOptions = value }
            .onChange(of: initialReplacement) { _, value in replacement = value }
    }
    private func performShortcut(_ command: ShortcutCommand) -> Bool {
        guard !isLoading, preview == nil else { return false }
        switch command {
        case .compareFind: showSearch = true
        case .compareFindNext, .compareFindPrevious:
            guard !searchOptions.query.isEmpty else { return false }
            searchStep += command == .compareFindNext ? 1 : -1
        case .comparePreviousChange:
            guard supportsChangeNavigation, changeCommands.canNavigatePreviousChange else { return false }; changeCommands.navigateChange(forward: false)
        case .compareNextChange:
            guard supportsChangeNavigation, changeCommands.canNavigateNextChange else { return false }; changeCommands.navigateChange(forward: true)
        case .compareWrap: wraps.toggle()
        case .compareCompact: compact.toggle()
        case .compareLines: lineNumbers.toggle()
        case .compareSync: synchronized.toggle()
        default: return false
        }
        return true
    }
    private var supportsChangeNavigation: Bool { !isLoading && preview == nil && !text.isEmpty && !parsed.isBinary && !parsed.hunks.isEmpty }
    private func clearChangeNavigation() { changeCommands.updateChangeTargets(.empty); onChangeTargets?(.empty) }
    private var documentIdentity: String { "\(title)|\(leftRevisionTitle ?? "")|\(rightRevisionTitle ?? "")|\(parseCache.index)" }
    private var pageControls: some View {
        HStack {
            Button(L10n.text("previous", table: "Streaming"), systemImage: "chevron.left") {
                parseCache.select(parseCache.index - 1)
            }.disabled(parseCache.index == 0)
            Text("\(parseCache.index + 1) / \(parseCache.count)").monospacedDigit()
            Button(L10n.text("next", table: "Streaming"), systemImage: "chevron.right") {
                parseCache.select(parseCache.index + 1)
            }.disabled(parseCache.index + 1 == parseCache.count)
        }.labelStyle(.iconOnly).controlSize(.small).padding(.vertical, 4)
    }
    private var titleLabel: some View {
        Text(title.isEmpty ? diffText("diff.title") : title)
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .lineLimit(1).truncationMode(.middle).help(title)
    }
    @ViewBuilder private var scopeControl: some View {
        if let scope {
            let index = historyEndpointTitle(.index)
            let workspace = index + " → " + historyEndpointTitle(.workingTree)
            let staged = "HEAD → " + index
            Picker(L10n.text("diffScope", table: "Main"), selection: scope) {
                Text(workspace).tag(false)
                Text(staged).tag(true)
            }.auvGitCompactPicker(maxWidth: 210).labelsHidden().disabled(scopeDisabled || isLoading)
        }
    }
    private func hunkControls(_ diff: ParsedDiff) -> some View {
        HStack(spacing: 2) {
            AuvGitBadge(diffText("diff.hunkCount", diff.hunks.count), tint: .secondary).fixedSize().padding(.trailing, 6)
            Button { changeCommands.navigateChange(forward: false) } label: { ComparisonToolbarIcon(name: "chevron.up") }.buttonStyle(ComparisonToolbarButtonStyle())
                .disabled(!supportsChangeNavigation || !changeCommands.canNavigatePreviousChange).help(diffText("diff.previousHunk")).accessibilityLabel(diffText("diff.previousHunk"))
            Button { changeCommands.navigateChange(forward: true) } label: { ComparisonToolbarIcon(name: "chevron.down") }.buttonStyle(ComparisonToolbarButtonStyle())
                .disabled(!supportsChangeNavigation || !changeCommands.canNavigateNextChange).help(diffText("diff.nextHunk")).accessibilityLabel(diffText("diff.nextHunk"))
        }.buttonStyle(ToolbarRowButtonStyle(minimumWidth: 22))
    }
    private var displayControls: some View {
        HStack(spacing: 8) {
            Picker(diffText("diff.view"), selection: $sideBySide) {
                Text(diffText("diff.sideBySide")).tag(true)
                Text(diffText("diff.unified")).tag(false)
            }.pickerStyle(.segmented).labelsHidden().frame(height: 24).fixedSize(horizontal: true, vertical: false).accessibilityLabel(diffText("diff.view"))
            if let openEditor {
                Button(action: openEditor) {
                    Image(systemName: "rectangle.split.3x1").frame(width: 24, height: 24)
                        .background(AuvGitStyle.controlFill, in: RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(ToolbarRowButtonStyle()).disabled(editorDisabled || isLoading)
                    .help(compareText("Edit / Three-way Compare")).accessibilityLabel(compareText("Edit / Three-way Compare"))
            }
            Menu {
                Toggle(L10n.text("Changes only", table: "DiffRefinement"), isOn: $compact)
                Toggle(diffControlText("wrap"), isOn: $wraps)
                Toggle(diffControlText("lineNumbers"), isOn: $lineNumbers)
                Toggle(diffControlText("syncScroll"), isOn: $synchronized)
                Divider()
                Button(diffControlText("larger")) { fontSize = min(24, fontSize + 1) }
                Button(diffControlText("smaller")) { fontSize = max(9, fontSize - 1) }
                Button(diffControlText("resetFont")) { fontSize = 12 }
                if let extraMenuItems { Divider(); extraMenuItems.disabled(isLoading) }
            } label: { ComparisonToolbarIcon(name: "ellipsis") }.buttonStyle(ComparisonToolbarButtonStyle())
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(diffControlText("display"))
            Button { showSearch.toggle() } label: { ComparisonToolbarIcon(name: "magnifyingglass") }.buttonStyle(ComparisonToolbarButtonStyle())
                .help(diffControlText("search")).accessibilityLabel(diffControlText("search"))
                .auvGitPopover(isPresented: $showSearch) {
                    ComparisonSearchPopover(options: $searchOptions, replacement: $replacement, matchCount: matchCount, matchIndex: matchIndex, canReplace: false,
                        onNavigate: { searchStep += $0 ? 1 : -1 }, onReplace: { _ in },
                        onOpenEditor: (isLoading ? nil : onOpenEditableComparison).map { action in { action(searchOptions, replacement); showSearch = false } }, error: searchError, onClose: { showSearch = false })
                }
        }.buttonStyle(ToolbarRowButtonStyle(minimumWidth: 22))
    }
    private func closeSearch() { searchOptions.query = ""; showSearch = false }
}

struct FileModeNotice: View {
    let change: GitFileModeChange
    var scope: String? = nil

    var body: some View {
        let isRegular = [change.oldMode, change.newMode].allSatisfy { $0 == "100644" || $0 == "100755" }
        let old = isRegular ? String(change.oldMode.suffix(3)) : change.oldMode
        let new = isRegular ? String(change.newMode.suffix(3)) : change.newMode
        let key = isRegular ? "diff.executableMode" : "diff.fileMode"
        Label {
            Text([scope, diffText(key, old, new)].compactMap { $0 }.joined(separator: " · "))
                .textSelection(.enabled)
        } icon: {
            Image(systemName: "doc.badge.gearshape")
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.1))
    }
}
