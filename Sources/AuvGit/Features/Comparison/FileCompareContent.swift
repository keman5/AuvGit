import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization

struct FileCompareContent: View {
    @ObservedObject var session: FileCompareSession
    var onResolved: () -> Void = {}
    @ObservedObject var shortcuts = KeyboardShortcuts.shared
    @SettingsValue(SettingsKeys.languagePreference) var language
    @State var layout = "automatic"
    @State var baseline = "index"
    @State var previousEditorLayout = "automatic"
    @SettingsValue(SettingsKeys.editorWrapLines) var wrapLines
    @SettingsValue(SettingsKeys.editorShowLineNumbers) var showNumbers
    @SettingsValue(SettingsKeys.editorSynchronizeScroll) var synchronize
    @State var searchOptions = ComparisonSearchOptions()
    @State var replacement = ""
    @State var showSearch = false
    @State var replacementError: String?
    @State var compact = false
    @State var pendingInitialLine: Int?
    let initialPaneID: String
    @State var navigation = 0
    @State var baseNavigation = 0
    @State var changeNavigation = 0
    @State var confirmReload = false
    @State var cursor = ComparisonCursorStatus(line: 1, column: 1, selectedCharacters: 0)
    @State var showBase = false
    @StateObject var resolver = ComparisonResolverState()
    @ObservedObject var primaryEditingCommands: ComparisonEditingCommands
    @ObservedObject var baseEditingCommands: ComparisonEditingCommands
    var editingCommands: ComparisonEditingCommands { session.activePaneID == "base" ? baseEditingCommands : primaryEditingCommands }
    @State var conflictLayout = "all"
    @State var confirmMerge = false
    @State var showConflictHelp = false
    @State var pendingVersion: String?
    @State var confirmVersion = false
    init(session: FileCompareSession, onResolved: @escaping () -> Void = {}, searchOptions: ComparisonSearchOptions? = nil, replacement: String = "", initialLine: Int? = nil, initialPaneID: String = "worktree") {
        self.session = session
        self.onResolved = onResolved
        self.initialPaneID = initialPaneID
        _pendingInitialLine = State(initialValue: initialLine)
        _searchOptions = State(initialValue: searchOptions ?? ComparisonSearchOptions())
        _replacement = State(initialValue: replacement)
        _showSearch = State(initialValue: searchOptions != nil)
        self.primaryEditingCommands = session.editingCommands
        self.baseEditingCommands = session.baseEditingCommands
        let preference = SettingsStore.shared.value(for: SettingsKeys.editorComparisonLayoutMode)
        let initialLayout = session.isHistorical && preference == "patch" ? "automatic" : preference
        _layout = State(initialValue: ["automatic", "two", "three", "patch"].contains(initialLayout) ? initialLayout : "automatic")
        session.usesPatchLayout = initialLayout == "patch"
    }
    var editorLayout: String { layout == "patch" ? previousEditorLayout : layout }
    var resolvedLayout: String {
        let effective = editorLayout
        return effective == "automatic" ? (session.snapshot?.presentation.layout == .three ? "three" : "two") : effective
    }
    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if let snapshot = session.snapshot, !snapshot.isConflict {
                if session.isHistorical {
                    if let change = snapshot.head.modeChange(to: snapshot.worktree) {
                        FileModeNotice(change: change)
                    }
                } else {
                    if let change = snapshot.head.modeChange(to: snapshot.index) {
                        FileModeNotice(change: change, scope: compareText("HEAD") + " → " + compareText("Index"))
                    }
                    if let change = snapshot.index.modeChange(to: session.savedWorktree ?? snapshot.worktree) {
                        FileModeNotice(change: change, scope: compareText("Index") + " → " + compareText("Working Tree"))
                    }
                }
            }
            ZStack {
                Group {
                    if let snapshot = session.snapshot, !session.isHistorical, !isStaticDocument,
                       [snapshot.head, snapshot.index, snapshot.worktree, snapshot.base, snapshot.ours, snapshot.theirs].compactMap({ $0 }).contains(where: \.exceedsPreviewLimit),
                       [snapshot.head, snapshot.index, snapshot.worktree, snapshot.base, snapshot.ours, snapshot.theirs].compactMap({ $0 }).allSatisfy({ !$0.exists || (!$0.isBinary && (!$0.exceedsPreviewLimit || $0.canStreamText)) }) {
                StreamingComparisonView(repository: session.repository, path: session.path, initialSearchOptions: searchOptions, initialReplacement: replacement, compact: compact, searchRequested: showSearch, onSearchClosed: { showSearch = false }, changeNavigation: changeNavigation, searchNavigation: navigation, rules: session.comparisonRules, languagePath: session.languagePath, onChangeTargets: { primaryEditingCommands.updateChangeTargets($0) }, onCursorChange: { cursor = $0 })
            } else if let snapshot = session.snapshot, snapshot.requiresStaticPreview {
                StaticComparisonView(snapshot: snapshot)
            } else if let snapshot = session.snapshot, !session.forceCompare, [snapshot.head.data?.count ?? 0, snapshot.index.data?.count ?? 0, snapshot.worktree.data?.count ?? 0, snapshot.base?.data?.count ?? 0, snapshot.ours?.data?.count ?? 0, snapshot.theirs?.data?.count ?? 0].max()! > 2 * 1024 * 1024 {
                PagedComparisonView(snapshot: snapshot, layout: layout, baseline: baseline, showBase: showBase, initialSearchOptions: searchOptions, initialReplacement: replacement, compact: compact, searchRequested: showSearch, onSearchClosed: { showSearch = false }, changeNavigation: changeNavigation, searchNavigation: navigation, rules: session.comparisonRules, languagePath: session.languagePath, onChangeTargets: { primaryEditingCommands.updateChangeTargets($0) }, onCursorChange: { cursor = $0 })
            } else if session.snapshot != nil {
                ComparisonEditor(columns: columns, wrapLines: wrapLines, showLineNumbers: showNumbers, synchronizeScroll: synchronize, search: searchOptions.query, navigation: navigation, changeNavigation: changeNavigation, onEdit: session.edit, languagePath: session.languagePath, comparisonRules: session.comparisonRules, mergeResultBelow: conflictLayout == "below", publishesChangeNavigation: layout != "patch", onStageEdit: { id, range, kind, unstage in Task { await session.stageEditorSelection(paneID: id, selection: range, granularity: kind, unstage: unstage) } }, resolver: session.snapshot?.isConflict == true ? resolver : nil, onCursorChange: { cursor = $0 }, onActivePaneChange: { session.activePaneID = $0 }, editingCommands: primaryEditingCommands, scrollsToFirstChangeOnOpen: true, searchOptions: searchOptions)
            } else { Spacer(); if session.isBusy { ProgressView() } else { Text(compareText("No file loaded")).foregroundStyle(.secondary) }; Spacer() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(layout == "patch" || showsCompact ? 0 : 1)
                    .allowsHitTesting(layout != "patch" && !showsCompact).accessibilityHidden(layout == "patch" || showsCompact)
                if showsCompact {
                    CompactComparisonView(columns: columns, conflict: session.snapshot?.isConflict == true, wraps: wrapLines, numbers: showNumbers, rules: session.comparisonRules, onReturnToEditor: { compact = false }, onRevealLine: { id, line in
                        compact = false
                        DispatchQueue.main.async { editingCommands.revealLine(paneID: id, number: line) }
                    })
                }
                if layout == "patch" {
                    VStack(spacing: 0) {
                        PartialStagingPane(session: session, changeNavigation: changeNavigation)
                    }
                }
            }.frame(maxWidth: .infinity, minHeight: 180, maxHeight: .infinity)
                .layoutPriority(1)
            if session.snapshot?.isConflict == true, let base = session.snapshot?.base {
                Divider()
                CompareBasePanel(column: column("base", "Base (Stage 1)", base), wraps: wrapLines, numbers: showNumbers, expanded: $showBase, onEdit: session.edit, onActivePaneChange: { session.activePaneID = $0 }, editingCommands: baseEditingCommands, searchOptions: searchOptions, navigation: baseNavigation)
            }
            Divider()
            HStack {
                if session.isBusy { ProgressView().controlSize(.mini) }
                Text(session.isDirty ? session.saveMessage : session.savedWorktree?.unavailableReason.map { compareText($0) } ?? session.status)
                Spacer()
                Text(session.preferredEncoding?.rawValue ?? session.savedWorktree?.data.map { ComparisonTextDecoder.format(of: $0).encoding.rawValue } ?? "").foregroundStyle(.secondary)
                if let data = session.savedWorktree?.data { Text(ComparisonTextDecoder.format(of: data).lineEnding.rawValue.uppercased()).foregroundStyle(.secondary) }
                if session.snapshot != nil { Text(designCompareText("%d versions", columns.count)).foregroundStyle(.secondary) }
                Text(designCompareText("Line %d, column %d", cursor.line, cursor.column)).foregroundStyle(.secondary)
                Text(designCompareText("%d selected", cursor.selectedCharacters)).foregroundStyle(.secondary)
                if session.snapshot?.isConflict == true {
                    Button(compareText("Cancel")) { NSApp.keyWindow?.performClose(nil) }
                    Button(compareText("Save")) { Task { _ = await session.save() } }
                        .disabled(session.isBusy || !session.isDirty || !session.canEdit)
                    Button(compareText("Save & Mark Resolved")) { Task { if await session.stage(resolve: true) { onResolved() } } }
                        .buttonStyle(.borderedProminent).disabled(session.isBusy || !session.canEdit || ConflictDraft.hasConflictMarkers(in: session.draft))
                }
            }.font(.caption).padding(.horizontal, 14).frame(height: session.snapshot?.isConflict == true ? 52 : 34).auvGitChrome()
        }.background(ComparisonKeyboardRegion(standalone: true, action: performShortcut))
            .buttonBorderShape(.roundedRectangle(radius: 6)).environment(\.locale, L10n.locale)
            .onChange(of: supportsTextComparison) { _, supported in if !supported { primaryEditingCommands.updateChangeTargets(.empty) } }
            .onChange(of: supportsNativeComparison) { _, supported in
                if supported, let line = pendingInitialLine {
                    pendingInitialLine = nil
                    DispatchQueue.main.async { editingCommands.revealLine(paneID: initialPaneID, number: line) }
                }
            }
            .onChange(of: compact) { _, value in if value { NSApp.keyWindow?.makeFirstResponder(nil) } }
            .onChange(of: searchOptions) { _, _ in replacementError = nil }
            .onChange(of: session.comparisonRules) { _, _ in Task { await session.reloadPatch() } }
            .onChange(of: layout) { old, new in
                session.usesPatchLayout = new == "patch"
                if new == "patch" { previousEditorLayout = old == "patch" ? previousEditorLayout : old }
                else { previousEditorLayout = new }
            }
            .task { await session.reload() }
            .onDisappear { session.cancelForceCompare() }
            .auvGitAlert(compareText("Replace working tree draft with auto merge?"), isPresented: $confirmMerge) {
                AuvGitAlertButton(compareText("Auto Merge"), role: .destructive) { Task { await session.autoMerge() } }
                AuvGitAlertButton(compareText("Cancel"), role: .cancel) {}
            }
            .auvGitAlert(compareText("Replace unsaved draft with selected version?"), isPresented: $confirmVersion) {
                AuvGitAlertButton(compareText("Replace Draft"), role: .destructive) { if let pendingVersion { session.edit("worktree", text: pendingVersion) }; pendingVersion = nil }
                AuvGitAlertButton(compareText("Cancel"), role: .cancel) { pendingVersion = nil }
            } message: { Text(compareText("This replaces the entire editor draft. Disk and index are unchanged until you save or mark resolved.")) }
            .auvGitAlert(compareText("Discard unsaved changes and reload?"), isPresented: $confirmReload) {
                AuvGitAlertButton(compareText("Reload"), role: .destructive) { Task { await session.reload() } }
                AuvGitAlertButton(compareText("Cancel"), role: .cancel) {}
            }
    }
    func performShortcut(_ command: ShortcutCommand) -> Bool {
        guard !session.isBusy else { return false }
        switch command {
        case .compareReload:
            if session.isDirty { confirmReload = true } else { Task { await session.reload() } }
        case .compareSave:
            guard session.isDirty else { return false }; Task { await session.save() }
        case .compareStage:
            guard session.canEdit else { return false }
            if session.snapshot?.isConflict == true, ConflictDraft.hasConflictMarkers(in: session.draft) { return false }
            Task {
                let resolving = session.snapshot?.isConflict == true
                if await session.stage(resolve: resolving), resolving { onResolved() }
            }
        case .compareReplace:
            guard session.canEdit, supportsNativeComparison, layout != "patch" else { return false }; showSearch = true
        case .compareTakeLeft, .compareTakeRight:
            guard session.canEdit, supportsNativeComparison, layout != "patch", !compact else { return false }
            return editingCommands.takeBlock(fromLeft: command == .compareTakeLeft)
        case .compareNextConflict, .comparePreviousConflict:
            let blocks = ConflictDraft.blocks(in: session.draft)
            guard session.canEdit, supportsNativeComparison, layout != "patch", !compact, !blocks.isEmpty else { return false }
            let current = min(max(0, resolver.selectedBlock), blocks.count - 1)
            resolver.select?((current + (command == .compareNextConflict ? 1 : blocks.count - 1)) % blocks.count)
        case .compareFind:
            guard supportsTextComparison else { return false }; showSearch = true
        case .compareFindNext, .compareFindPrevious:
            guard supportsTextComparison, layout != "patch" else { return false }
            compact = false
            if session.activePaneID == "base" { baseNavigation += command == .compareFindNext ? 1 : -1 }
            else { navigation += command == .compareFindNext ? 1 : -1 }
        case .comparePreviousChange, .compareNextChange:
            guard supportsTextComparison else { return false }
            return requestChange(forward: command == .compareNextChange)
        case .compareCompact:
            guard supportsTextComparison, layout != "patch" else { return false }; compact.toggle()
        case .compareWrap: wrapLines.toggle()
        case .compareLines: showNumbers.toggle()
        case .compareSync: synchronize.toggle()
        default: return false
        }
        return true
    }
    func requestChange(forward: Bool) -> Bool {
        guard !session.isBusy, supportsTextComparison, primaryEditingCommands.changeTargets.target(forward: forward) != nil else { return false }
        if showsCompact { compact = false }
        changeNavigation += forward ? 1 : -1
        return true
    }
    var isStaticDocument: Bool {
        ["pdf", "svg"].contains((session.path as NSString).pathExtension.lowercased())
    }
    var supportsTextComparison: Bool {
        guard let snapshot = session.snapshot, !isStaticDocument else { return false }
        return [snapshot.head, snapshot.index, snapshot.worktree, snapshot.base, snapshot.ours, snapshot.theirs].compactMap { $0 }.allSatisfy { !$0.exists || (!$0.isBinary && (!$0.exceedsPreviewLimit || $0.canStreamText)) }
    }
    var supportsNativeComparison: Bool {
        guard let snapshot = session.snapshot, !snapshot.requiresStaticPreview else { return false }
        let revisions = [snapshot.head, snapshot.index, snapshot.worktree, snapshot.base, snapshot.ours, snapshot.theirs].compactMap { $0 }
        return revisions.allSatisfy { session.forceCompare || ($0.data?.count ?? 0) <= 2 * 1024 * 1024 }
    }
    var showsCompact: Bool { compact && layout != "patch" && supportsNativeComparison }
    var searchError: String? {
        if let replacementError { return replacementError }
        if case .failure = ComparisonSearch.matches(in: "", options: searchOptions) { return comparisonSearchText("Invalid regular expression") }
        return nil
    }
}
