import SwiftUI
import GitCore
import AuvGitLocalization

@MainActor
final class WorkspaceConflictEdits: ObservableObject {
    private struct Draft {
        let repository: GitRepository
        let snapshot: FileComparisonSnapshot
        var text: String
        var revision = UUID()
    }

    @Published private var drafts: [URL: Draft] = [:]
    @Published private var saving: Set<URL> = []
    @Published private var errors: [URL: String] = [:]

    static func editableSource(in snapshot: FileComparisonSnapshot) -> FileRevisionContent? {
        if snapshot.worktree.exists { return snapshot.worktree.isEditable ? snapshot.worktree : nil }
        return [snapshot.ours, snapshot.theirs, snapshot.base].compactMap { $0 }.first { $0.isEditable }
    }

    func text(for file: URL, snapshot: FileComparisonSnapshot) -> String {
        drafts[file]?.text ?? snapshot.worktree.text ?? ""
    }

    var pendingDrafts: [URL: UUID] { drafts.mapValues(\.revision) }
    var hasPendingChanges: Bool { !drafts.isEmpty || !saving.isEmpty }
    var hasSaveInProgress: Bool { !saving.isEmpty }

    func isDirty(_ file: URL) -> Bool { drafts[file] != nil }
    func isSaving(_ file: URL) -> Bool { saving.contains(file) }
    func error(for file: URL) -> String? { errors[file] }

    func edit(_ text: String, snapshot: FileComparisonSnapshot, repository: GitRepository) {
        let file = repository.url.appendingPathComponent(snapshot.path)
        guard Self.editableSource(in: snapshot) != nil, !isSaving(file) else { return }
        var draft = drafts[file] ?? Draft(repository: repository, snapshot: snapshot, text: text)
        draft.text = text
        draft.revision = UUID()
        drafts[file] = FileText.matches(text, draft.snapshot.worktree.text ?? "") ? nil : draft
        errors[file] = nil
    }

    func discard(_ file: URL) {
        guard !isSaving(file) else { return }
        drafts[file] = nil
        errors[file] = nil
    }

    @discardableResult
    func save(_ file: URL, didSave: (GitRepository) async -> Void) async -> Bool {
        guard let draft = drafts[file], !isSaving(file) else { return false }
        let repository = draft.repository
        let original = draft.snapshot
        saving.insert(file)
        errors[file] = nil
        defer { saving.remove(file) }
        do {
            let current = try await repository.fileComparison(path: original.path)
            guard current.isConflict, current.status == original.status, current.hasSameConflictStages(as: original),
                  current.worktree.matchesStoredRevision(original.worktree) else {
                throw GitError("The file or conflict changed. Reload before continuing.")
            }
            let source = Self.editableSource(in: original)
            let format = source?.data.map { ComparisonTextDecoder.format(of: $0) }
            _ = try await repository.saveWorktree(path: original.path, text: draft.text, expected: original.worktree,
                format: format, newFileMode: source?.gitMode)
            await didSave(repository)
            drafts[file] = nil
            return true
        } catch {
            errors[file] = compareText(OperationFailure.message(error, repository: repository.url))
            return false
        }
    }
}

struct WorkspaceConflictPreview: View {
    let snapshot: FileComparisonSnapshot
    let repository: GitRepository
    @ObservedObject var edits: WorkspaceConflictEdits
    let permitsEditing: Bool
    let saveDraft: (URL) async -> Void
    var onOpenEditorSearch: ((ComparisonSearchOptions, String) -> Void)? = nil
    var onOpenEditorLine: ((String, Int) -> Void)? = nil
    @StateObject private var blockCache = WorkspaceConflictBlockCache()
    @StateObject private var navigationCommands = ComparisonEditingCommands()
    @State private var compact = false
    @State private var searchOptions = ComparisonSearchOptions()
    @State private var replacement = ""
    @State private var showSearch = false
    @State private var navigation = 0
    @State private var changeNavigation = 0
    @AppStorage("editor.wrapLines") private var wraps = false
    @AppStorage("editor.showLineNumbers") private var numbers = true
    @AppStorage("editor.synchronizeScroll") private var synchronized = true
    @State private var showBase = false
    @StateObject private var resolver = ComparisonResolverState()

    private var file: URL { repository.url.appendingPathComponent(snapshot.path) }
    private var resultText: String { edits.text(for: file, snapshot: snapshot) }
    private var editableSource: FileRevisionContent? { WorkspaceConflictEdits.editableSource(in: snapshot) }
    private var canEdit: Bool { permitsEditing && editableSource != nil && !edits.isSaving(file) }
    private var canSave: Bool { canEdit && edits.isDirty(file) }
    private var blocks: [ConflictDraft.Block] { blockCache.blocks(in: resultText) }
    private func column(_ id: String, _ title: String, _ content: FileRevisionContent?) -> ComparisonEditorColumn {
        ComparisonEditorColumn(id: id, title: URL(fileURLWithPath: snapshot.path).lastPathComponent + " — " + compareText(title), text: content?.text ?? "", isEditable: false,
            message: content?.text != nil ? nil : content?.unavailableReason.map { compareText($0) } ?? compareText("File does not exist in this version"), detail: content?.objectID.map { String($0.prefix(8)) } ?? designCompareText("Read-only"))
    }
    private var columns: [ComparisonEditorColumn] {
        let source = editableSource
        let resultTitle = source != nil ? "Merge Result (Editable)" : "Merge Result (Read-only)"
        let result = ComparisonEditorColumn(id: "worktree", title: URL(fileURLWithPath: snapshot.path).lastPathComponent + " — " + compareText(resultTitle),
            text: resultText, isEditable: canEdit, message: snapshot.worktree.text == nil && source == nil ? compareText(snapshot.worktree.unavailableReason ?? "File does not exist in this version") : nil,
            detail: edits.isDirty(file) ? compareText("Unsaved changes") : (snapshot.worktree.unavailableReason.map { compareText($0) } ?? ""),
            preservesUndo: source != nil,
            lineEnding: source?.data.map { ComparisonTextDecoder.format(of: $0).lineEnding } ?? .lf)
        return [column("ours", "Ours (Stage 2)", snapshot.ours), result, column("theirs", "Theirs (Stage 3)", snapshot.theirs)]
    }

    private func save() {
        guard canSave else { return }
        Task { await saveDraft(file) }
    }
    private var searchError: String? {
        if case .failure = ComparisonSearch.matches(in: "", options: searchOptions) { return comparisonSearchText("Invalid regular expression") }
        return nil
    }
    private func selectConflict(_ index: Int) {
        guard !blocks.isEmpty else { return }
        resolver.select?(min(max(0, index), blocks.count - 1))
    }
    private func performShortcut(_ command: ShortcutCommand) -> Bool {
        switch command {
        case .compareFind: showSearch = true
        case .compareFindNext, .compareFindPrevious:
            compact = false; navigation += command == .compareFindNext ? 1 : -1
        case .compareNextChange, .comparePreviousChange:
            let forward = command == .compareNextChange
            guard navigationCommands.changeTargets.target(forward: forward) != nil else { return false }
            compact = false; changeNavigation += forward ? 1 : -1
        case .compareNextConflict, .comparePreviousConflict:
            guard !compact else { return false }; selectConflict(resolver.selectedBlock + (command == .compareNextConflict ? 1 : -1))
        case .compareCompact: compact.toggle()
        case .compareSave: save()
        case .compareWrap: wraps.toggle()
        case .compareLines: numbers.toggle()
        case .compareSync: synchronized.toggle()
        default: return false
        }
        return true
    }
    var body: some View {
        let blocks = self.blocks
        VStack(spacing: 0) {
            HStack {
                Text(snapshot.path).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Spacer()
                if edits.isDirty(file) {
                    Button { edits.discard(file) } label: { ComparisonToolbarIcon(name: "arrow.uturn.backward") }
                        .buttonStyle(ComparisonToolbarButtonStyle()).disabled(edits.isSaving(file))
                        .help(compareText("Discard Draft")).accessibilityLabel(compareText("Discard Draft"))
                }
                Button(action: save) { ComparisonToolbarIcon(name: "square.and.arrow.down") }
                    .buttonStyle(ComparisonToolbarButtonStyle()).disabled(!canSave)
                    .help(compareText("Save")).accessibilityLabel(compareText("Save"))
                Text(resolverText("Conflict %d of %d", blocks.isEmpty ? 0 : min(resolver.selectedBlock + 1, blocks.count), blocks.count)).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 2) {
                    Button { selectConflict(resolver.selectedBlock - 1) } label: { ComparisonToolbarIcon(name: "chevron.up") }.buttonStyle(ComparisonToolbarButtonStyle())
                        .disabled(blocks.isEmpty || resolver.selectedBlock <= 0)
                        .help(resolverText("Previous conflict")).accessibilityLabel(resolverText("Previous conflict"))
                    Button { selectConflict(resolver.selectedBlock + 1) } label: { ComparisonToolbarIcon(name: "chevron.down") }.buttonStyle(ComparisonToolbarButtonStyle())
                        .disabled(blocks.isEmpty || resolver.selectedBlock >= blocks.count - 1)
                        .help(resolverText("Next conflict")).accessibilityLabel(resolverText("Next conflict"))
                }
                Button { showSearch.toggle() } label: { ComparisonToolbarIcon(name: "magnifyingglass") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .help(comparisonSearchText("Search and replace")).accessibilityLabel(comparisonSearchText("Search and replace"))
                    .auvGitPopover(isPresented: $showSearch) {
                        ComparisonSearchPopover(options: $searchOptions, replacement: $replacement, matchCount: navigationCommands.searchTotal, matchIndex: navigationCommands.searchCurrent,
                            onNavigate: { forward in compact = false; navigation += forward ? 1 : -1 },
                            onOpenEditor: onOpenEditorSearch.map { action in { action(searchOptions, replacement) } }, error: searchError, onClose: { showSearch = false; DispatchQueue.main.async { navigationCommands.focusEditor() } })
                    }
                Button { compact.toggle() } label: { ComparisonToolbarIcon(name: "line.3.horizontal.decrease") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .help(comparisonSearchText("Compact differences")).accessibilityLabel(comparisonSearchText("Compact differences"))
                Menu {
                    Toggle(L10n.text("wrap", table: "DiffControls"), isOn: $wraps)
                    Toggle(L10n.text("lineNumbers", table: "DiffControls"), isOn: $numbers)
                    Toggle(L10n.text("syncScroll", table: "DiffControls"), isOn: $synchronized)
                } label: { ComparisonToolbarIcon(name: "slider.horizontal.3") }.buttonStyle(ComparisonToolbarButtonStyle())
            }.buttonStyle(ToolbarRowButtonStyle(minimumWidth: 22)).controlSize(.small).padding(.horizontal, 12).padding(.vertical, 4).auvGitChrome()
            if let error = edits.error(for: file) {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 4)
            }
            Divider()
            ZStack {
                ComparisonEditor(columns: columns, wrapLines: wraps, showLineNumbers: numbers, synchronizeScroll: synchronized, search: searchOptions.query, navigation: navigation, changeNavigation: changeNavigation, onEdit: { id, text in
                    if id == "worktree", canEdit { edits.edit(text, snapshot: snapshot, repository: repository) }
                }, languagePath: snapshot.path, resolver: resolver, editingCommands: navigationCommands, scrollsToFirstChangeOnOpen: true, searchOptions: searchOptions,
                readOnlyDocumentIdentity: editableSource != nil ? nil : file.path)
                    .opacity(compact ? 0 : 1).allowsHitTesting(!compact).accessibilityHidden(compact)
                if compact { CompactComparisonView(columns: columns, conflict: true, wraps: wraps, numbers: numbers, onReturnToEditor: { compact = false }, onRevealLine: { id, line in
                    if let onOpenEditorLine { onOpenEditorLine(id, line) }
                    else { compact = false; DispatchQueue.main.async { navigationCommands.revealLine(paneID: id, number: line) } }
                }) }
            }
            if let base = snapshot.base {
                Divider()
                CompareBasePanel(column: column("base", "Base (Stage 1)", base), wraps: wraps, numbers: numbers, expanded: $showBase)
            }
        }.background(ComparisonKeyboardRegion(action: performShortcut)).onChange(of: snapshot.path) { _, _ in resolver.selectedBlock = 0 }
    }
}

private final class WorkspaceConflictBlockCache: ObservableObject {
    private var text: String?
    private var cached: [ConflictDraft.Block] = []
    func blocks(in value: String) -> [ConflictDraft.Block] {
        if !FileText.matches(text, value) { text = value; cached = ConflictDraft.blocks(in: value) }
        return cached
    }
}
