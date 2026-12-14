import AppKit
import SwiftUI
import Combine
import GitCore
import AuvGitLocalization

func logText(_ key: String) -> String { L10n.text(key, table: "LogWindow") }
enum LogCommitMessage {
    static func body(_ commit: GitCommit) -> String {
        let message = commit.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if message == commit.subject { return "" }
        if message.hasPrefix(commit.subject + "\n") {
            return String(message.dropFirst(commit.subject.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return message
    }
}
extension Notification.Name { static let auvGitReuseCommitMessage = Notification.Name("AuvGitReuseCommitMessage") }

/// Reference search applies to every sidebar row, including HEAD, recyclable
/// commits and stashes — not only branches and tags.
enum LogReferenceFilter {
    static func matches(title: String, query: String) -> Bool {
        query.isEmpty || title.localizedCaseInsensitiveContains(query)
    }
}

/// Display name copied for a sidebar reference; internal scope tokens such as
/// `$recyclable` must never reach the pasteboard.
enum LogReferenceCopy {
    static func name(reference: String, branches: [GitBranch],
                     stashes: [GitStash], recyclableTitle: String) -> String {
        if reference == HistoryBranchScope.recyclable { return recyclableTitle }
        if let branch = branches.first(where: { HistoryBranchScope.branchRef($0) == reference }) { return branch.name }
        if reference.hasPrefix("refs/tags/") { return String(reference.dropFirst("refs/tags/".count)) }
        if let stash = stashes.first(where: { HistoryBranchScope.stashRef($0) == reference }) { return stash.subject }
        return reference
    }
}

/// Hand-off for "Use Message for Commit": the receiver marks the request
/// handled synchronously so the sender can report when no main window took it.
final class CommitMessageReuseRequest {
    var handled = false
}

enum CommitMessageReuse {
    enum Decision: Equatable { case apply, confirmOverwrite }
    static func decision(draft: String, message: String) -> Decision {
        draft.isEmpty || draft == message ? .apply : .confirmOverwrite
    }
}

extension GitCommitFile {
    var logFileName: String { (path as NSString).lastPathComponent }
    var logPathHelp: String { originalPath.map { $0 + " → " + path } ?? path }
}

enum LogFileSorting {
    static func cycle(_ proposed: [KeyPathComparator<GitCommitFile>], after previous: [KeyPathComparator<GitCommitFile>]) -> [KeyPathComparator<GitCommitFile>] {
        guard let next = proposed.first else { return [] }
        if let old = previous.first, old.keyPath == next.keyPath,
           old.order == .reverse, next.order == .forward { return [] }
        return [next]
    }
    static func sorted(_ files: [GitCommitFile], by order: [KeyPathComparator<GitCommitFile>]) -> [GitCommitFile] {
        guard !order.isEmpty else { return files }
        return files.sorted(using: order + [KeyPathComparator(\.path, comparator: .localizedStandard)])
    }
}

@MainActor
enum LogPresenter {
    private static var controllers: [String: LogWindowController] = [:]
    static var hasWindows: Bool { !controllers.isEmpty }
    static var isLogWindowActive: Bool { controllers.values.contains { $0.window === NSApp.keyWindow } }
    static func refreshCurrentWindow() -> Bool {
        guard let current = controllers.values.first(where: { $0.window === NSApp.keyWindow }) else { return false }
        Task { await current.store.refresh() }
        return true
    }
    static func showForCurrentWindow(fallback: GitRepository?) {
        if let current = controllers.values.first(where: { $0.window === NSApp.keyWindow }) {
            if let repository = current.store.repository { show(repository: repository) }
        } else if let fallback { show(repository: fallback) }
    }
    static func show(repository: GitRepository, path: String? = nil, ref: String? = nil, search: String? = nil, selectedCommit: String? = nil, stashCommit: String? = nil, stashRef: String? = nil, applyFilter: Bool = false) {
        NSApp.activate()
        let key = RepositoryLocation.key(for: repository.url)
        if let existing = controllers[key] {
            // A plain reopen only brings the window forward; it must not
            // clear the user's search, scope or selection.
            if applyFilter {
                existing.apply(path: path, ref: ref, search: search, selectedCommit: selectedCommit, stashCommit: stashCommit, stashRef: stashRef)
            }
            existing.showWindow(nil); existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = LogWindowController(repository: repository) { controllers.removeValue(forKey: key) }
        controllers[key] = controller
        controller.apply(path: path, ref: ref, search: search, selectedCommit: selectedCommit, stashCommit: stashCommit, stashRef: stashRef)
        controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private final class LogWindowController: NSWindowController, NSWindowDelegate {
    let store = RepositoryStore(persistsSession: false, usesCheckedHistoryScope: true)
    private let historyFocus = WorkspaceFileFocus()
    private let closed: () -> Void
    private var ready = false
    private var requested: (path: String?, ref: String?, search: String?, selection: String?, stashCommit: String?, stashRef: String?) = (nil, nil, nil, nil, nil, nil)
    private var requestVersion = UUID()
    private var opening: Task<Void, Never>?
    init(repository: GitRepository, closed: @escaping () -> Void) {
        self.closed = closed
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1392, height: 836), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = repository.url.lastPathComponent + " — " + logText("Log")
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 1040, height: 640)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LogWindowContent(store: store, historyFocus: historyFocus).nativeFocusRoot().background(WindowFrameStyle()))
        WindowFrameAppearance.clip(window)
        super.init(window: window)
        window.delegate = self; window.center()
        opening = Task { [weak self] in
            guard let self else { return }
            await store.open(repository.url)
            guard !Task.isCancelled else { return }
            ready = true
            await loadRequested()
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func windowDidBecomeKey(_ notification: Notification) {
        RepositoryStore.checkRecentRepositoryRemotes()
        Task { await store.refreshIfChanged() }
    }
    func apply(path: String?, ref: String?, search: String?, selectedCommit: String?, stashCommit: String?, stashRef: String?) {
        requested = (path, ref, search, selectedCommit, stashCommit, stashRef)
        requestVersion = UUID()
        if ready { Task { await loadRequested() } }
    }
    private func loadRequested() async {
        let request = requested, version = requestVersion
        store.isRestoringViewState = true
        defer { if version == requestVersion { store.isRestoringViewState = false } }
        store.mode = "history"
        store.configureCheckedHistoryRefs()
        // A selection-only request (double-click / View Log) keeps the user's
        // search, author and path filters; explicit contexts replace them.
        let selectionOnly = request.selection != nil && request.path == nil && request.ref == nil
            && request.search == nil && request.stashCommit == nil
        var reference = HistoryReference.canonical(request.ref, branches: store.branches)
        if reference == nil, let selection = request.selection, request.stashCommit == nil,
           let repository = store.repository {
            reference = HistoryBranchScope.preferred(containing: (try? await repository.branchesContaining(commit: selection)) ?? [], branches: store.branches) ?? selection
            guard version == requestVersion else { return }
        }
        let branchRefs = Set(store.branches.map(HistoryBranchScope.branchRef))
        if let reference, branchRefs.contains(reference) {
            // Make the target visible by widening the checked scope for this
            // window only. Never replace or persist the user's own scope.
            let current = store.checkedHistoryRefs ?? HistoryBranchScope.defaultRefs(branches: store.branches, branch: store.branch)
            store.checkedHistoryRefs = HistoryBranchScope.widened(current, forBranch: reference)
        }
        if !selectionOnly {
            store.historyPath = request.path
            store.historySearch = request.search ?? ""; store.historyAuthor = ""
        }
        store.historyRef = HistoryBranchScope.presentationReference(requested: reference, previous: store.historyRef, availableBranches: branchRefs)
        store.historyPinnedCommit = request.stashCommit == nil && reference == request.selection ? request.selection : nil
        store.historyStashHash = request.stashCommit; store.historyStashRef = request.stashRef
        store.selectedCommit = request.selection
        store.clearHistoryFileSelection()
        await store.loadHistory(reset: true)
        guard version == requestVersion else { return }
        if let selection = request.selection {
            await pageToSelection(selection, version: version)
            guard version == requestVersion else { return }
            if selectionOnly, !store.commits.contains(where: { $0.hash == selection }),
               (!store.historySearch.isEmpty || !store.historyAuthor.isEmpty || store.historyPath != nil) {
                // The preserved filter hides the target; only then clear it.
                store.historySearch = ""; store.historyAuthor = ""; store.historyPath = nil
                await store.loadHistory(reset: true)
                guard version == requestVersion else { return }
                await pageToSelection(selection, version: version)
                guard version == requestVersion else { return }
            }
            if !store.commits.contains(where: { $0.hash == selection }) {
                // Never silently retarget to the first commit: the user may
                // be about to reset/check out what they asked to open.
                store.report(GitError(logText("Selected commit was not found in the loaded history.")))
            }
        } else if !store.commits.contains(where: { $0.hash == store.selectedCommit }) {
            store.selectedCommit = store.commits.first?.hash
        }
        store.historyNavigationGeneration = UUID()
        await store.loadCommitFiles()
        DispatchQueue.main.async { [weak self] in
            guard let self, version == requestVersion, let window, window.isKeyWindow,
                  (window.firstResponder as? NSTextView)?.isFieldEditor != true else { return }
            window.contentView?.layoutSubtreeIfNeeded()
            historyFocus.focus(in: window)
        }
    }
    /// Pages toward a requested selection with a bound, so opening a missing
    /// or filtered-out commit cannot load the entire history.
    private func pageToSelection(_ selection: String, version: UUID) async {
        var pages = 0
        while !store.commits.contains(where: { $0.hash == selection }), store.hasMore, pages < 10 {
            let count = store.commits.count
            await store.loadHistory(reset: false)
            guard version == requestVersion else { return }
            pages += 1
            if store.commits.count == count { break }
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { !store.isBusy }
    func windowWillClose(_ notification: Notification) { opening?.cancel(); store.closeTransientSession(); closed() }
}
