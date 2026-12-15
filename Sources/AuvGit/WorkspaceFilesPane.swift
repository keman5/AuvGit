import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

enum FileAction {
    case compare, resolveOurs, resolveTheirs, resolveBoth, recreateConflict, open, reveal, history, stage, unstage, discard
    case copyName, copyFiles, copyPath, copyRelativePath, stageAll, unstageAll, rename, ignore, trash
}
struct FilePaneShortcutRequest {
    let id = UUID()
    let command: ShortcutCommand
}

struct WorkspaceFilesPane<TreeContent: View>: View {
    let files: [GitFile]
    var recreatableConflicts: Set<String> = []
    var statusFailure: String? = nil
    var automaticallySelectedPath: String? = nil
    var initialSelectionReady = false
    @SettingsValue(SettingsKeys.preferencesFilterCase) private var filterCase
    @Binding var selection: Set<String>
    @Binding var filter: String
    @Binding var treeMode: Bool
    let isBusy: Bool
    let onAction: (FileAction, Set<String>) -> Void
    let treeContent: (Set<String>?) -> TreeContent
    var repository: GitRepository? = nil
    var fileFocus: WorkspaceFileFocus? = nil
    var shortcutRequest: FilePaneShortcutRequest? = nil
    @State private var filterFocusRequest: UUID?

    @SettingsValue(SettingsKeys.workspaceColumns()) private var columnCustomization: TableColumnCustomization<Row>
    @State private var sortOrder: [WorkspaceFilePreparation.Sort] = []
    @State private var category = WorkspaceStatusFilter.all
    @SettingsValue(SettingsKeys.workspaceShowHiddenFiles) private var showHidden
    @State private var showIgnored = false
    @State private var ignoredPaths: [String] = []
    @State private var ignoredRepository: String?
    @State private var loadingIgnored = false
    @State private var ignoredRequestID = UUID()
    @State private var ignoredTask: Task<Void, Never>?
    @State private var ignoredError: String?
    private typealias Row = WorkspaceFileRow
    @State private var visibleFiles: [Row] = []
    @State private var visiblePaths: Set<String> = []
    @State private var statusCounts: [WorkspaceStatusFilter: Int] = [:]
    @State private var initialSelectionRepository: String?
    @State private var preparationID = UUID()
    @State private var displayedPreparation: WorkspaceFilePreparation?
    @State private var displayedRepository: String?
    @State private var preparing = true

    private var preparationRequest: WorkspaceFilePreparation {
        return WorkspaceFilePreparation(repository: repository?.url.path, files: files, ignoredPaths: ignoredRepository == repository?.url.path ? ignoredPaths : [], filter: filter, filterCase: filterCase, category: category, showHidden: showHidden, showIgnored: showIgnored, sort: sortOrder.isEmpty ? [.init(column: .path, ascending: true)] : sortOrder)
    }
    /// Request identity without an O(n) file-array equality scan on every
    /// body pass: a retained array sharing the buffer cannot have diverged
    /// (copy-on-write), so buffer identity plus the scalar fields is exact.
    private struct PreparationKey: Equatable {
        let request: WorkspaceFilePreparation
        static func == (lhs: PreparationKey, rhs: PreparationKey) -> Bool {
            let a = lhs.request, b = rhs.request
            return a.repository == b.repository && sameArrayBuffer(a.files, b.files)
                && sameArrayBuffer(a.ignoredPaths, b.ignoredPaths) && a.filter == b.filter
                && a.filterCase == b.filterCase && a.category == b.category
                && a.showHidden == b.showHidden && a.showIgnored == b.showIgnored && a.sort == b.sort
        }
    }
    private func isDisplayed(_ request: WorkspaceFilePreparation) -> Bool {
        displayedPreparation.map { PreparationKey(request: $0) == PreparationKey(request: request) } ?? false
    }
    private func rebuildVisibleFiles() async {
        let request = preparationRequest
        if !preparing, isDisplayed(request) { applyInitialSelection(); return }
        let id = UUID()
        preparationID = id
        if let result = WorkspaceFilePreparationCache.shared.cached(request) {
            displayedPreparation = request
            visibleFiles = result.rows
            visiblePaths = result.paths
            statusCounts = result.counts
            displayedRepository = repository?.url.path
            preparing = false
            applyInitialSelection()
            return
        }
        preparing = true
        // A lifecycle task restarts on reappearance; cancelling an onAppear
        // task used to leave retained panes stuck in preparing with no owner.
        await Task.yield()
        guard !Task.isCancelled, preparationID == id else { return }
        let worker = Task.detached(priority: treeMode ? .utility : .userInitiated) { try WorkspaceFilePreparationCache.shared.prepare(request) }
        let result = await withTaskCancellationHandler {
            try? await worker.value
        } onCancel: { worker.cancel() }
        guard !Task.isCancelled, preparationID == id, let result else { return }
        displayedPreparation = request
        visibleFiles = result.rows
        visiblePaths = result.paths
        statusCounts = result.counts
        displayedRepository = request.repository
        preparing = false
        applyInitialSelection()
    }
    private func applyInitialSelection() {
        guard !preparing, displayedRepository == repository?.url.path else { return }
        if let repositoryPath = repository?.url.path, initialSelectionRepository != repositoryPath, initialSelectionReady {
            initialSelectionRepository = repositoryPath
            if let first = visibleFiles.first,
               selection == automaticallySelectedPath.map({ Set([$0]) }) || selection.isDisjoint(with: visiblePaths) {
                selection = [first.path]
            }
        }
    }
    private var treeVisiblePaths: Set<String>? {
        if category == .all && showHidden && filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        if displayedRepository != repository?.url.path {
            return WorkspaceFilePreparationCache.shared.cached(preparationRequest)?.paths ?? []
        }
        return visiblePaths
    }
    private func compactText(_ key: String) -> String { L10n.text(key, table: "CompactWorkspace") }
    private func text(_ key: String) -> String { L10n.text(key, table: "Files") }
    private func eligible(_ action: FileAction, _ paths: Set<String>) -> Set<String> {
        if [.stage, .unstage, .discard, .stageAll, .unstageAll].contains(action) {
            return WorkspaceFileActionTargets.paths(for: action, files: files, selection: paths)
        }
        if paths.count == 1, let path = paths.first {
            guard let file = files.first(where: { $0.path == path }), fileEligible(action, file) else { return [] }
            return [path]
        }
        return Set(files.lazy.filter { paths.contains($0.path) && fileEligible(action, $0) }.map(\.path))
    }
    private func fileEligible(_ action: FileAction, _ file: GitFile) -> Bool {
        switch action {
        case .compare: return true
        case .open: return file.worktreeStatus != "D" && !(file.indexStatus == "D" && !file.isUnstaged)
        case .history: return (!file.isUntracked || file.isStaged) && file.indexStatus != "A"
        case .stage, .stageAll: return file.isUnstaged && !file.isConflict
        case .unstage, .unstageAll: return file.isStaged && !file.isConflict
        case .discard: return file.isUnstaged || file.isConflict
        default: return true
        }
    }
    private func performCompare(_ paths: Set<String>) {
        guard !preparing, displayedRepository == repository?.url.path, !isBusy, paths.count == 1 else { return }
        if paths.allSatisfy({ ignoredPaths.contains($0) }) { reveal(paths); return }
        guard eligible(.compare, paths).count == 1 else { return }
        if AuvGitPreferences.doubleClick == "stage", let file = files.first(where: { paths.contains($0.path) }), !file.isConflict {
            onAction(file.isUnstaged ? .stage : .unstage, paths)
        } else { onAction(.compare, paths) }
    }
    private func actionButton(_ key: String, _ action: FileAction, _ paths: Set<String>, single: Bool = false) -> some View {
        let includesAll = [.stage, .unstage, .discard, .stageAll, .unstageAll].contains(action) && paths.isEmpty
        let enabled = !isBusy && !preparing && displayedRepository == repository?.url.path && (!single || paths.count == 1) && files.contains {
            (includesAll || paths.contains($0.path)) && fileEligible(action, $0)
        }
        return Button(text(key)) {
            if !preparing, displayedRepository == repository?.url.path, !isBusy {
                onAction(action, eligible(action, paths))
            }
        }.disabled(preparing || displayedRepository != repository?.url.path || !enabled)
    }

    private var content: some View {
        // Resolve an exact hit during rendering, before onChange publishes the new state.
        let cached = displayedRepository == repository?.url.path ? nil : WorkspaceFilePreparationCache.shared.cached(preparationRequest)
        // Retain the previous rows and counts while the new repository's
        // preparation is still running: a switch must never expose an
        // intermediate empty table. The retained presentation is inert —
        // selection, actions and shortcuts all stay guarded by `preparing`
        // and the displayed-repository check until the new rows land.
        let rows = cached?.rows ?? visibleFiles
        let statuses = statusControls(counts: cached?.counts ?? statusCounts)
        let controls = fileControls
        return VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { fileHeading; statuses; Spacer(minLength: 4); controls }
                VStack(spacing: 4) { HStack { fileHeading; Spacer(); controls }; HStack { statuses; Spacer() } }
            }.controlSize(.small).buttonBorderShape(.roundedRectangle(radius: 6)).padding(.horizontal, 12).padding(.vertical, 5).auvGitSectionChrome()
            if treeMode && statusFailure == nil { treeContent(treeVisiblePaths).disabled(preparing).background { if let fileFocus { WorkspaceFileFocusRegion(focus: fileFocus).allowsHitTesting(false).accessibilityHidden(true) } } }
            else {
                fileTable(rows, ready: cached != nil || (!preparing && displayedRepository == repository?.url.path && isDisplayed(preparationRequest)))
                    .overlay {
                        if rows.isEmpty && !preparing && displayedRepository == repository?.url.path {
                            AuvGitEmptyState(title: statusFailure ?? text(files.isEmpty ? "clean" : "noFiles"), systemImage: statusFailure != nil ? "exclamationmark.triangle" : files.isEmpty ? "checkmark.circle" : "magnifyingglass")
                                .allowsHitTesting(false)
                        }
                    }
            }
        }
    }
    private var fileHeading: some View {
        HStack(spacing: 6) {
            AuvGitSectionLabel(title: designWorkspaceText("Files"), systemImage: "doc.on.doc")
            AuvGitBadge(String(files.count), tint: .secondary)
        }.fixedSize()
    }
    private var filteredContent: some View {
        content
        .task(id: PreparationKey(request: preparationRequest)) { await rebuildVisibleFiles() }
        .onAppear { if treeMode && showIgnored { treeMode = false } }
        .onChange(of: shortcutRequest?.id) { _, _ in performShortcut() }
        .onChange(of: files) { _, _ in if showIgnored { scheduleIgnored() } }
        .onChange(of: repository?.url.path) { _, _ in initialSelectionRepository = nil }
        .onChange(of: initialSelectionReady) { _, _ in applyInitialSelection() }
    }
    var body: some View {
        filteredContent
        .onDisappear { ignoredTask?.cancel(); ignoredRequestID = UUID() }
        .task(id: (repository?.url.path ?? "") + "|\(showIgnored)") { scheduleIgnored() }
        .onChange(of: showIgnored) { _, value in if value { treeMode = false } }
        .onReceive(NotificationCenter.default.publisher(for: .auvGitWorktreeChanged)) { notification in
            refreshIgnored(notification)
        }
    }
    private func refreshIgnored(_ notification: Notification) {
        if let root = notification.object as? URL, root == repository?.url, showIgnored { scheduleIgnored() }
    }
    private func performShortcut() {
        switch shortcutRequest?.command {
        case .filterFiles: filterFocusRequest = UUID()
        case .showUnversionedFiles: category = category == .untracked ? .all : .untracked
        case .showIgnoredFiles: showIgnored.toggle(); category = .all; treeMode = false
        default: break
        }
    }
    private func statusControls(counts: [WorkspaceStatusFilter: Int]) -> some View {
        HStack(spacing: 5) {
            if let ignoredError { FloatingNotice(message: ignoredError, guidance: noticeText("Ignored files could not be loaded. Toggle Show ignored files off and on to retry. Check the repository status below; this command only reads files and does not stage ignored files."), command: "git status --short --ignored") }
            HStack(spacing: 2) {
                ForEach([WorkspaceStatusFilter.all, .modified, .staged, .untracked], id: \.self) { item in
                    filterPill(item, count: counts[item, default: 0])
                }
                Menu {
                    ForEach([WorkspaceStatusFilter.added, .deleted, .renamed, .conflict], id: \.self) { item in
                        Button { showIgnored = false; category = item } label: {
                            let title = categoryTitle(item) + " · " + String(counts[item, default: 0])
                            if category == item && !showIgnored { Label(title, systemImage: "checkmark") }
                            else { Text(title) }
                        }
                    }
                    Divider()
                    Toggle(compactText("Show hidden files"), isOn: $showHidden)
                    Button {
                        showIgnored.toggle(); category = .all; treeMode = false
                    } label: {
                        if showIgnored { Label(compactText("Show ignored files (read-only)"), systemImage: "checkmark") }
                        else { Text(compactText("Show ignored files (read-only)")) }
                    }.disabled(repository == nil)
                } label: {
                    if loadingIgnored { ProgressView().controlSize(.mini).frame(width: 24, height: 22) }
                    else {
                        Image(systemName: "ellipsis").font(.system(size: AuvGitSectionLabel.iconPointSize, weight: .medium))
                            .frame(width: 24, height: 22)
                    }
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(text("allActions"))
            }
            .padding(2)
        }
    }
    private func filterPill(_ item: WorkspaceStatusFilter, count: Int) -> some View {
        let selected = category == item && !showIgnored
        let title = categoryTitle(item)
        return Button { showIgnored = false; category = item } label: {
            HStack(spacing: 3) {
                WorkspaceStatusIcon(filter: item)
                Text(count, format: .number)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                    .monospacedDigit()
                    .foregroundStyle(selected ? Color.primary : .secondary)
            }
            .padding(.horizontal, 5)
            .frame(height: 22)
            .background(selected ? AuvGitStyle.canvas : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).fixedSize()
            .help(title + " · " + String(count))
            .accessibilityLabel(title).accessibilityValue(String(count))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
    private func categoryTitle(_ item: WorkspaceStatusFilter) -> String { compactText(item.rawValue) }
    private var fileControls: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                HistorySearchField(text: $filter, placeholder: text("filter"), accessibilityLabel: text("filter"), rounded: false, focusRequest: filterFocusRequest)
                    .frame(height: 20)
            }.padding(.horizontal, 9).frame(height: 24).auvGitInputSurface().frame(width: 170)
            Picker(workflowText("Files view"), selection: Binding(get: { treeMode }, set: { tree in
                if tree { showIgnored = false }
                treeMode = tree
            })) {
                Image(systemName: "list.bullet").tag(false)
                Image(systemName: "folder").tag(true)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
                .help(workflowText("Files view")).accessibilityLabel(workflowText("Files view"))
            Menu {
                // Empty selection means all eligible rows; say so.
                actionButton(selection.isEmpty ? "stageAll" : "stage", .stage, selection)
                actionButton(selection.isEmpty ? "unstageAll" : "unstage", .unstage, selection)
                actionButton("compare", .compare, selection, single: true)
                actionButton("history", .history, selection, single: true)
                actionButton(selection.isEmpty ? "discardAll" : "discard", .discard, selection)
                Divider()
                actionButton("stageAll", .stageAll, [])
                actionButton("unstageAll", .unstageAll, [])
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 24).help(text("allActions")).accessibilityLabel(text("allActions"))
        }
    }
    private var visibleColumns: Set<String> {
        Set(["filename", "status", "workspace", "index", "directory"].filter { id in
            if id == "filename" { return true }
            switch columnCustomization[visibility: id] {
            case .visible: return true
            case .hidden: return false
            default: return id != "workspace" && id != "index"
            }
        })
    }
    private func fileTable(_ rows: [Row], ready: Bool) -> some View {
        WorkspaceNativeFilesTable(rows: rows, files: files, repository: repository, selection: Binding(get: { selection }, set: { paths in
            guard !preparing, displayedRepository == repository?.url.path else { return }
            selection = paths
        }), isBusy: isBusy, sortOrder: $sortOrder, visibleColumns: visibleColumns, onVisibleColumnsChange: { columns in
            for id in ["filename", "status", "workspace", "index", "directory"] {
                columnCustomization[visibility: id] = columns.contains(id) ? .visible : .hidden
            }
        }, onAction: { action, paths in
            guard !preparing, displayedRepository == repository?.url.path else { return }
            onAction(action, paths)
        }, onCompare: performCompare, fileFocus: fileFocus, isReady: ready, recreatableConflicts: recreatableConflicts)
    }

    private func openIgnored(_ paths: Set<String>) {
        guard let repository else { return }
        for path in paths.sorted() { NSWorkspace.shared.open(repository.url.appendingPathComponent(path)) }
    }
    private func reveal(_ paths: Set<String>) { if let repository { NSWorkspace.shared.activateFileViewerSelecting(paths.sorted().map { repository.url.appendingPathComponent($0) }) } }
    private func scheduleIgnored() {
        ignoredTask?.cancel()
        ignoredRequestID = UUID()
        guard showIgnored, repository != nil else {
            ignoredPaths = []; ignoredRepository = nil; ignoredError = nil; loadingIgnored = false
            return
        }
        ignoredTask = Task {
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            await loadIgnored()
        }
    }
    private func loadIgnored() async {
        let requestID = UUID()
        ignoredRequestID = requestID
        guard showIgnored, let repository else { ignoredPaths = []; ignoredError = nil; loadingIgnored = false; return }
        loadingIgnored = true
        defer { if ignoredRequestID == requestID { loadingIgnored = false } }
        do {
            let paths = try await repository.ignoredWorkspacePaths()
            guard !Task.isCancelled, ignoredRequestID == requestID, repository.url == self.repository?.url else { return }
            ignoredPaths = paths; ignoredRepository = repository.url.path; ignoredError = nil
        } catch { if !Task.isCancelled, ignoredRequestID == requestID, repository.url == self.repository?.url { ignoredError = compactText("Ignored files could not be loaded") } }
    }

}

/// Apply native table metrics once the SwiftUI table is attached; the list-row
/// environment alone does not control NSTableView's header or intercell gap.
