import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization

func interactionText(_ key: String, _ arguments: CVarArg...) -> String {
    L10n.text(key, table: "Interactions", arguments: arguments)
}
func compareText(_ key: String, _ arguments: CVarArg...) -> String {
    let text = L10n.text(key, table: "Compare", arguments: arguments)
    return text == key ? L10n.text(key, table: "CompareExtras", arguments: arguments) : text
}
extension Notification.Name { static let auvGitWorktreeChanged = Notification.Name("AuvGitWorktreeChanged") }

@MainActor
enum ComparePresenter {
    private static var controllers: [UUID: CompareController] = [:]
    static func show(title: String, repository: GitRepository, target: DiffTarget? = nil, stash: String? = nil, searchOptions: ComparisonSearchOptions? = nil, replacement: String = "", initialLine: Int? = nil, initialPaneID: String = "worktree") {
        let id = UUID()
        let controller = CompareController(title: title, repository: repository, target: target, stash: stash, searchOptions: searchOptions, replacement: replacement, initialLine: initialLine, initialPaneID: initialPaneID) { controllers.removeValue(forKey: id) }
        controllers[id] = controller
        controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
    }
    static var hasUnsavedChanges: Bool { controllers.values.contains { $0.session?.isDirty == true || $0.session?.isBusy == true } }
    static func prepareToTerminate() async -> Bool {
        for controller in Array(controllers.values) {
            guard let session = controller.session else { continue }
            if session.isBusy { return false }
            guard session.isDirty else { continue }
            controller.window?.makeKeyAndOrderFront(nil)
            switch controller.askToClose() {
            case .alertFirstButtonReturn: if !(await session.save()) { return false }
            case .alertSecondButtonReturn: break
            default: return false
            }
        }
        return true
    }
}

@MainActor
private final class FileCompareWindow: NSWindow {
    weak var compareSession: FileCompareSession?
    private func handleEditorUndoKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard event.type == .keyDown, event.charactersIgnoringModifiers?.lowercased() == "z",
              modifiers.contains(.command), !modifiers.contains(.option), !modifiers.contains(.control),
              !hasActiveSheet, let session = compareSession, !session.isBusy, !session.usesPatchLayout else { return false }
        // Search and other form fields own their native undo stack. Only the
        // comparison document's history is routed through these window commands.
        if let text = firstResponder as? NSTextView, text.isFieldEditor { return false }
        if firstResponder is NSTextField { return false }
        let commands = session.activeEditingCommands
        if modifiers.contains(.shift) {
            guard commands.canRedo else { return false }
            commands.redo()
        } else {
            guard commands.canUndo else { return false }
            commands.undo()
        }
        return true
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleEditorUndoKey(event) || super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        if handleEditorUndoKey(event) { return }
        super.sendEvent(event)
    }
}

@MainActor
private final class CompareController: NSWindowController, NSWindowDelegate {
    private let closed: () -> Void
    let session: FileCompareSession?
    private var observer: AnyCancellable?
    private var discardClose = false
    init(title: String, repository: GitRepository, target: DiffTarget?, stash: String?, searchOptions: ComparisonSearchOptions? = nil, replacement: String = "", initialLine: Int? = nil, initialPaneID: String = "worktree", closed: @escaping () -> Void) {
        self.closed = closed
        let path: String?
        switch target {
        case .worktree(let value, _), .staged(let value), .commit(_, let value): path = value
        case .between(_, _, let value, _): path = value
        default: path = nil
        }
        session = path.map { FileCompareSession(repository: repository, path: $0, target: target) }
        let window = FileCompareWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 840), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.compareSession = session
        if let path {
            let fileURL = repository.url.appendingPathComponent(path).standardizedFileURL
            window.title = fileURL.path
            window.representedURL = fileURL
        } else { window.title = title + " — " + interactionText("File Compare") }
        window.minSize = NSSize(width: 1050, height: 600)
        window.isReleasedWhenClosed = false
        if let session { window.contentView = NSHostingView(rootView: FileCompareContent(session: session, onResolved: { [weak window] in window?.performClose(nil) }, searchOptions: searchOptions, replacement: replacement, initialLine: initialLine, initialPaneID: initialPaneID).nativeFocusRoot().background(WindowFrameStyle())) }
        else { window.contentView = NSHostingView(rootView: CompareWindowContent(title: title, repository: repository, target: target, stash: stash).nativeFocusRoot().background(WindowFrameStyle())) }
        WindowFrameAppearance.clip(window)
        super.init(window: window); window.delegate = self; window.center()
        observer = session?.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.window?.isDocumentEdited = self?.session?.isDirty == true }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func askToClose() -> NSApplication.ModalResponse {
        let message = session.map { $0.closeMessage } ?? ""
        return DialogAppearance.confirmClose(message: message)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let session else { return true }
        guard !session.isBusy else { return false }
        guard session.isDirty && !discardClose else { return true }
        switch askToClose() {
        case .alertFirstButtonReturn:
            Task { if await session.save() { discardClose = true; sender.performClose(nil) } }; return false
        case .alertSecondButtonReturn: discardClose = true; return true
        default: return false
        }
    }
    func windowWillClose(_ notification: Notification) { closed() }
}

@MainActor
final class FileCompareSession: ObservableObject {
    let repository: GitRepository
    let path: String
    let target: DiffTarget?
    let editingCommands = ComparisonEditingCommands()
    let baseEditingCommands = ComparisonEditingCommands()
    var activeEditingCommands: ComparisonEditingCommands { activePaneID == "base" ? baseEditingCommands : editingCommands }
    var usesPatchLayout = false
    // Comparison sources stay fixed until the user explicitly reloads.
    @Published var snapshot: FileComparisonSnapshot?
    @Published private(set) var latestSnapshot: FileComparisonSnapshot?
    @Published var savedWorktree: FileRevisionContent?
    @Published var draft = ""
    @Published private(set) var versionDrafts: [String: String] = [:]
    @Published var activePaneID = "worktree"
    @Published private(set) var historicalWorktree: FileRevisionContent?
    private var draftBaseline = ""
    private var versionBaselines: [String: String] = [:]
    @Published var indexDraft = ""
    @Published var partial: PartialStagingSnapshot?
    @Published var unstagePartial = false
    private var patchGeneration = 0
    @Published var isBusy = false
    @Published var error: String?
    @Published var status = ""
    @Published var patch = ""
    @Published var ignoreWhitespace = false
    @Published var ignoreCase = false
    @Published var ignoreLineEndings = false
    @Published var languageOverride = "automatic" { didSet { UserDefaults.standard.set(languageOverride, forKey: "comparison.language." + repository.url.path + "/" + path) } }
    @Published private(set) var forceCompare = false
    @Published private(set) var preparingForceCompare = false
    private var forceTask: Task<Void, Never>?
    var comparisonRules: ComparisonRules { .init(ignoreWhitespace: ignoreWhitespace, ignoreCase: ignoreCase, ignoreLineEndings: ignoreLineEndings, boundedComparison: forceCompare) }
    var languagePath: String { languageOverride == "automatic" ? path : languageOverride == "plain" ? "__plain__.txt" : "override." + languageOverride }
    @Published var preferredEncoding: ComparisonEncoding?
    @Published var pendingExternalResult: String?
    var displayIndex: FileRevisionContent? { snapshot.map { value in preferredEncoding.map { value.index.reinterpreting(as: $0) } ?? value.index } }
    var isDirty: Bool { !dirtyPaneIDs.isEmpty }
    var canEdit: Bool {
        guard let savedWorktree else { return false }
        if savedWorktree.exists { return savedWorktree.isEditable }
        if usesMergeResultSource { return mergeResultTextSource != nil }
        return revisions.values.contains(where: { $0.isEditable })
    }
    private var usesMergeResultSource: Bool { !isHistorical && snapshot?.isConflict == true }
    var mergeResultTextSource: FileRevisionContent? {
        guard usesMergeResultSource, let savedWorktree else { return nil }
        return snapshot?.mergeResultTextSource(workingCopy: savedWorktree, encoding: preferredEncoding)
    }
    var isHistorical: Bool { switch target { case .commit, .between: return true; default: return false } }
    private var revisions: [String: FileRevisionContent] {
        guard let snapshot else { return [:] }
        var result = ["head": snapshot.head, "index": snapshot.index, "worktree": snapshot.worktree]
        if let historicalWorktree { result["current"] = historicalWorktree }
        for (id, revision) in [("base", snapshot.base), ("ours", snapshot.ours), ("theirs", snapshot.theirs)] { if let revision { result[id] = revision } }
        return result
    }
    func text(in id: String) -> String { id == "worktree" ? draft : versionDrafts[id] ?? "" }
    func isDirty(_ id: String) -> Bool {
        if id == "worktree" { return !FileText.matches(draft, draftBaseline) }
        return !FileText.matches(versionDrafts[id], versionBaselines[id])
    }
    func canEdit(_ id: String) -> Bool {
        guard canEdit, let revision = revisions[id] else { return false }
        return (preferredEncoding.map { revision.reinterpreting(as: $0) } ?? revision).isEditable || !revision.exists
    }
    func edit(_ id: String, text: String) {
        guard canEdit(id), !isBusy else { return }
        activePaneID = id
        if id == "worktree" { draft = text } else { versionDrafts[id] = text }
    }
    var dirtyPaneIDs: [String] { (["worktree"] + versionDrafts.keys.sorted()).filter { isDirty($0) } }
    var savingPaneID: String { isDirty(activePaneID) ? activePaneID : dirtyPaneIDs.first ?? activePaneID }
    var savingPaneTitle: String {
        switch savingPaneID {
        case "head": return isHistorical ? historyRevisionTitle + "~1" : "HEAD"
        case "index": return compareText("Index")
        case "ours": return compareText("Ours (Stage 2)")
        case "theirs": return compareText("Theirs (Stage 3)")
        case "base": return compareText("Base (Stage 1)")
        case "current": return compareText("Working Tree")
        default: return isHistorical ? historyRevisionTitle : compareText("Working Tree")
        }
    }
    var historyRevisionTitle: String { switch target { case .commit(let hash, _): return String(hash.prefix(8)); case .between(_, let to, _, _): return to.revisionTitle; default: return "" } }
    var historySourceTitle: String { if case .between(let from, _, _, _) = target { return from.revisionTitle }; return historyRevisionTitle + "~1" }
    var saveMessage: String { savingPaneID == "index" && !isHistorical && snapshot?.isConflict != true ? comparisonParityText("saveIndex") : compareText("Save Copy To Worktree Message", savingPaneTitle) }
    var closeMessage: String {
        path + "\n\n" + saveMessage
            + (dirtyPaneIDs.count > 1 ? "\n" + compareText("Other Drafts Discarded On Close") : "")
    }
    init(repository: GitRepository, path: String, target: DiffTarget? = nil) { self.repository = repository; self.path = path; self.target = target; self.languageOverride = UserDefaults.standard.string(forKey: "comparison.language." + repository.url.path + "/" + path) ?? "automatic" }
    func reload() async {
        guard !isBusy else { return }
        cancelForceCompare()
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            let current: FileComparisonSnapshot?
            let snapshot: FileComparisonSnapshot
            if isHistorical, let target {
                snapshot = try await repository.comparisonPreview(target: target)
                // Historical blobs remain viewable when the current path is inaccessible
                // or traverses a symlink. Without a safe live snapshot, disable editing.
                do { current = try await repository.fileComparison(path: path) }
                catch { try Task.checkCancellation(); current = nil }
            } else {
                let live = try await repository.fileComparison(path: path)
                current = live; snapshot = live
            }
            self.snapshot = snapshot
            latestSnapshot = current
            let working = current.map { live in preferredEncoding.map { live.worktree.reinterpreting(as: $0) } ?? live.worktree }
            let indexed = preferredEncoding.map { snapshot.index.reinterpreting(as: $0) } ?? snapshot.index
            savedWorktree = working
            historicalWorktree = isHistorical ? working : nil
            draft = (preferredEncoding.map { snapshot.worktree.reinterpreting(as: $0) } ?? snapshot.worktree).text ?? ""
            draftBaseline = draft; indexDraft = indexed.text ?? ""
            versionDrafts = revisions.filter { $0.key != "worktree" }.mapValues { revision in
                (preferredEncoding.map { revision.reinterpreting(as: $0) } ?? revision).text ?? ""
            }
            versionBaselines = versionDrafts; activePaneID = "worktree"
            await reloadPatch(); status = compareText("Loaded from disk")
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)) }
    }
    func reloadPatch() async {
        patchGeneration += 1
        guard !isHistorical, let comparison = latestSnapshot else { partial = nil; patch = ""; return }
        let generation = patchGeneration, unstage = unstagePartial
        let ignore = ignoreWhitespace, rules = comparisonRules, repository = repository, path = path
        let untracked = !comparison.index.exists && !comparison.isConflict
        do {
            async let partial = repository.partialStaging(path: path, unstage: unstage, snapshot: comparison)
            async let patch = repository.diff(target: .worktree(path: path, untracked: untracked), ignoreWhitespace: ignore)
            let values = try await (partial, patch)
            guard generation == patchGeneration else { return }
            let displayed = try await comparison.worktreeDisplayPatch(fallingBackFrom: values.1, ignoreWhitespace: ignore)
            guard generation == patchGeneration else { return }
            self.partial = values.0; self.patch = rules.filteringPatch(displayed)
        } catch { if generation == patchGeneration { self.error = compareText(OperationFailure.message(error, repository: repository.url)) } }
    }
    enum WorktreeChange {
        case convert(text: String, format: ComparisonTextFormat)
        case restore(FileRevisionContent)
        case delete
    }

    func changeWorktree(_ change: WorktreeChange) async -> Bool {
        guard let expected = latestSnapshot, !isBusy, !isDirty else { return false }
        isBusy = true
        error = nil
        defer { isBusy = false }
        do {
            let written: FileRevisionContent
            let stagesResolution: Bool
            switch change {
            case .convert(let text, let format):
                let current = try await repository.fileComparison(path: path)
                guard current.hasSameSourceRevisions(as: expected) else {
                    throw GitError("The index or working tree changed. Reload before partial staging.")
                }
                written = try await repository.convertWorktree(path: path, text: text, format: format, expected: expected.worktree)
                preferredEncoding = format.encoding
                stagesResolution = false
            case .restore(let source):
                stagesResolution = expected.isConflict
                written = try await repository.restoreComparedVersion(path: path, source: source, expected: expected, resolve: stagesResolution)
            case .delete:
                stagesResolution = expected.isConflict
                written = try await repository.deleteComparedFile(path: path, expected: expected, resolve: stagesResolution)
            }

            replaceWorktreeDraft(with: written)
            let updated = expected.replacing(worktree: written)
            if stagesResolution {
                await refreshAfterStaging(before: updated, status: compareText("Marked resolved and staged"))
            } else {
                _ = await refreshAfterSavedDraft(updated, destination: \.worktree, status: compareText("Saved editor drafts"))
            }
            return true
        } catch let failure as ComparisonResolutionStagingError {
            replaceWorktreeDraft(with: failure.worktree)
            comparisonDidWrite(expected: nil)
            self.error = compareText(OperationFailure.message(failure.cause, repository: repository.url))
            return false
        } catch {
            self.error = compareText(OperationFailure.message(error, repository: repository.url))
            return false
        }
    }

    private func replaceWorktreeDraft(with written: FileRevisionContent) {
        let working = preferredEncoding.map { written.reinterpreting(as: $0) } ?? written
        savedWorktree = working
        if isHistorical {
            versionDrafts["current"] = working.text ?? ""
            versionBaselines["current"] = versionDrafts["current"]
        } else {
            draft = working.text ?? ""
            draftBaseline = draft
        }
    }

    func establishRename(from originalPath: String) async -> Bool {
        guard let expected = latestSnapshot, !isBusy, !isDirty else { return false }
        isBusy = true
        error = nil
        defer { isBusy = false }
        do {
            try await repository.prepareRenameIdentity(path: path, originalPath: originalPath, expected: expected)
            await refreshAfterStaging(before: expected, status: compareText("Staged"))
            return true
        } catch {
            self.error = compareText(OperationFailure.message(error, repository: repository.url))
            return false
        }
    }

    func reinterpret(as encoding: ComparisonEncoding) {
        guard !isBusy, !isDirty, let savedWorktree else { return }
        cancelForceCompare()
        preferredEncoding = encoding
        let working = savedWorktree.reinterpreting(as: encoding)
        self.savedWorktree = working
        draft = (isHistorical ? snapshot?.worktree.reinterpreting(as: encoding) : working)?.text ?? ""
        draftBaseline = draft
        versionDrafts = revisions.filter { $0.key != "worktree" }.mapValues { $0.reinterpreting(as: encoding).text ?? "" }
        versionBaselines = versionDrafts
    }
    @discardableResult
    func save() async -> Bool {
        savingPaneID == "index" && !isHistorical && snapshot?.isConflict != true ? await saveIndexDraft() : await save(paneID: savingPaneID)
    }
    @discardableResult
    func saveToWorktree() async -> Bool { await save(paneID: savingPaneID) }
    @discardableResult
    func saveIndexDraft() async -> Bool {
        guard !isBusy, !isHistorical, let expectedSnapshot = latestSnapshot, snapshot?.isConflict != true, isDirty("index") else { return false }
        let expected = expectedSnapshot.index
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            let current = try await repository.fileComparison(path: path)
            guard current.hasSameSourceRevisions(as: expectedSnapshot), current.worktree.matchesStoredRevision(savedWorktree) else { throw GitError("The index changed. Reload before saving to the index.") }
            let value = text(in: "index")
            let saved = try await repository.saveIndex(path: path, text: value, expected: expected,
                format: ComparisonTextDecoder.format(of: expected.data ?? Data(), encoding: preferredEncoding))
            guard await refreshAfterSavedDraft(current.replacing(index: saved), destination: \.index,
                status: comparisonParityText("savedIndex")) else { return false }
            versionBaselines["index"] = value; indexDraft = value
            return true
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)); return false }
    }
    func stageEditorSelection(paneID: String, selection: NSRange, granularity: ComparisonTransfer.Granularity, unstage: Bool) async {
        guard !isBusy, !isDirty, !isHistorical, let expected = latestSnapshot, !expected.isConflict else { return }
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            let current = try await repository.fileComparison(path: path)
            guard current.hasSameSourceRevisions(as: expected), current.worktree.matchesStoredRevision(savedWorktree) else { throw GitError("The index or working tree changed. Reload before partial staging.") }
            let source = (unstage ? current.head : current.worktree).text ?? "", index = current.index.text ?? ""
            let edit = unstage ? ComparisonTransfer.edit(source: source, target: index, selection: selection, granularity: granularity) : ComparisonTransfer.editFromSourceSelection(source: source, target: index, selection: selection, granularity: granularity)
            guard let edit else { throw GitError(comparisonParityText("noSelectedChange")) }
            let value = edit.applying(to: index)
            let status = compareText(unstage ? "Unstaged" : "Staged")
            if value.isEmpty, unstage, !current.head.exists {
                try await repository.unstage(paths: [path])
                await refreshAfterStaging(before: current, status: status, updatesIndexDraft: true)
            } else if value.isEmpty, !unstage, !current.worktree.exists {
                try await repository.stage(paths: [path])
                await refreshAfterStaging(before: current, status: status, updatesIndexDraft: true)
            } else {
                let index = try await repository.saveIndex(path: path, text: value, expected: current.index,
                    newFileMode: unstage ? current.head.gitMode : current.worktree.gitMode)
                if await refreshAfterSavedDraft(current.replacing(index: index), destination: \.index, status: status) {
                    updateIndexDraft(from: index)
                }
            }
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)) }
    }
    func requestForceCompare() {
        guard !isBusy, !preparingForceCompare, let snapshot else { return }
        preparingForceCompare = true; error = nil
        forceTask = Task { @MainActor [weak self] in
            let preparation = Task.detached(priority: .userInitiated) {
                let revisions = [snapshot.head, snapshot.index, snapshot.worktree, snapshot.base, snapshot.ours, snapshot.theirs].compactMap { $0 }
                var total = 0
                for revision in revisions where revision.exists {
                    guard !Task.isCancelled, let text = revision.text, !revision.isBinary else { return false }
                    total += text.utf8.count
                    guard total <= 16 * 1024 * 1024 else { return false }
                    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                    guard lines.count <= 100_000, lines.allSatisfy({ $0.utf8.count <= 262_144 }) else { return false }
                }
                return true
            }
            let valid = await withTaskCancellationHandler { await preparation.value } onCancel: { preparation.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.preparingForceCompare = false; self.forceCompare = valid
            if !valid { self.error = comparisonParityText("forceLimit") }
            self.forceTask = nil
        }
    }
    func cancelForceCompare() { forceTask?.cancel(); forceTask = nil; preparingForceCompare = false; forceCompare = false }
    private func save(paneID: String) async -> Bool {
        guard !isBusy, let expected = savedWorktree else { return false }
        if !isDirty(paneID) { return true }
        guard let latestSnapshot else {
            error = compareText("The index or working tree changed. Reload before partial staging.")
            return false
        }
        guard canEdit else {
            error = expected.unavailableReason.map { compareText($0) } ?? compareText("File does not exist in this version")
            return false
        }
        isBusy = true; error = nil
        defer { isBusy = false }
        let value = text(in: paneID), hadWorktreeDraft = isDirty("worktree"), hadCurrentDraft = isDirty("current")
        do {
            let before = try await repository.fileComparison(path: path)
            guard before.worktree.matchesStoredRevision(expected), before.hasSameSourceRevisions(as: latestSnapshot) else {
                throw GitError("The index or working tree changed. Reload before partial staging.")
            }
            let source = paneID == "worktree" && usesMergeResultSource ? mergeResultTextSource : revisions[paneID]
            let format = ComparisonTextDecoder.format(of: expected.data ?? source?.data ?? Data(), encoding: preferredEncoding)
            let saved = try await repository.saveWorktree(path: path, text: value, expected: expected,
                format: format, newFileMode: source?.gitMode)
            // Saving changes the clean baseline; it is not a new editor document.
            savedWorktree = saved
            guard await refreshAfterSavedDraft(before.replacing(worktree: saved), destination: \.worktree,
                status: compareText("Saved editor drafts")) else { return false }
            if paneID == "worktree" { draftBaseline = value }
            else {
                versionBaselines[paneID] = value
                if !isHistorical, !hadWorktreeDraft { draft = value; draftBaseline = value }
            }
            if isHistorical, paneID != "current", !hadCurrentDraft { versionDrafts["current"] = value; versionBaselines["current"] = value }
            return true
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)); return false }
    }
    private func refreshAfterSavedDraft(_ written: FileComparisonSnapshot,
                                        destination: KeyPath<FileComparisonSnapshot, FileRevisionContent>,
                                        status: String) async -> Bool {
        comparisonDidWrite(expected: written)
        let changed = compareText("The index or working tree changed. Reload before partial staging.")
        do {
            let refreshed = try await repository.fileComparison(path: path)
            guard refreshed[keyPath: destination].matchesStoredRevision(written[keyPath: destination]) else {
                error = changed
                return false
            }
            if refreshed.hasSameSourceRevisions(as: written), refreshed.worktree.matchesStoredRevision(written.worktree) {
                latestSnapshot = refreshed
                await reloadPatch()
            } else {
                error = changed
            }
        } catch {
            self.error = compareText(OperationFailure.message(error, repository: repository.url))
        }
        self.status = status
        return true
    }

    private func comparisonDidWrite(expected: FileComparisonSnapshot?) {
        latestSnapshot = expected
        patchGeneration += 1
        partial = nil
        patch = ""
        NotificationCenter.default.post(name: .auvGitWorktreeChanged, object: repository.url)
    }

    private func updateIndexDraft(from index: FileRevisionContent) {
        versionDrafts["index"] = index.text ?? ""
        versionBaselines["index"] = versionDrafts["index"]
    }

    private func refreshAfterStaging(before: FileComparisonSnapshot, status: String, updatesIndexDraft: Bool = false) async {
        comparisonDidWrite(expected: nil)
        self.status = status
        do {
            let current = try await repository.fileComparison(path: path)
            guard !current.isConflict, current.worktree.matchesStoredRevision(before.worktree) else {
                throw GitError("The index or working tree changed. Reload before partial staging.")
            }
            latestSnapshot = current
            if updatesIndexDraft { updateIndexDraft(from: current.index) }
            await reloadPatch()
        } catch {
            self.error = compareText(OperationFailure.message(error, repository: repository.url))
        }
    }

    func unstageFile() async {
        guard !isBusy, !isDirty, let partial else { return }
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            let current = try await repository.fileComparison(path: path)
            guard current.hasSameSourceRevisions(as: partial.file), current.worktree.matchesStoredRevision(savedWorktree) else {
                throw GitError("The index changed. Reload before saving to the index.")
            }
            try await repository.unstage(paths: [path])
            await refreshAfterStaging(before: current, status: compareText("Unstaged"))
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)) }
    }
    /// Returns success so the pane can keep the line selection on failure
    /// (e.g. a stale snapshot) instead of forcing a re-selection.
    @discardableResult
    func applySelection(_ lines: Set<Int>) async -> Bool {
        guard !isBusy, !isDirty, let partial else { return false }
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            try await repository.applyPartialStaging(partial, selectedLines: lines)
            await refreshAfterStaging(before: partial.file, status: compareText(partial.unstage ? "Unstaged" : "Staged"))
            return error == nil
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)); return false }
    }
    func autoMerge() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        guard snapshot?.base?.text != nil, snapshot?.ours?.text != nil, snapshot?.theirs?.text != nil else { return }
        do { draft = try await MergePreview.create(base: text(in: "base"), ours: text(in: "ours"), theirs: text(in: "theirs")).text; activePaneID = "worktree" } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)) }
    }
    @discardableResult
    func stage(resolve: Bool) async -> Bool {
        guard !isBusy else { return false }
        // Stage the working-tree result, never an unrelated active source copy.
        let resultPaneID = isHistorical ? "current" : "worktree"
        if isDirty(resultPaneID) { guard await save(paneID: resultPaneID) else { return false } }
        guard let expected = savedWorktree, let latestSnapshot else { return false }
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            let current = try await repository.fileComparison(path: path)
            guard current.worktree.matchesStoredRevision(expected), current.hasSameSourceRevisions(as: latestSnapshot) else {
                throw GitError("The index or working tree changed. Reload before partial staging.")
            }
            let resolving = resolve || latestSnapshot.isConflict
            if resolving { try await repository.markResolved(path: path, expected: expected, encoding: preferredEncoding) }
            else { try await repository.stage(paths: [path]) }
            await refreshAfterStaging(before: current,
                status: compareText(resolving ? "Marked resolved and staged" : "Staged working tree file"))
            return true
        } catch { self.error = compareText(OperationFailure.message(error, repository: repository.url)); return false }
    }
}

private struct FileCompareContent: View {
    @ObservedObject var session: FileCompareSession
    var onResolved: () -> Void = {}
    @ObservedObject private var shortcuts = KeyboardShortcuts.shared
    @AppStorage(L10n.preferenceKey) private var language = "system"
    @State private var layout = "automatic"
    @State private var baseline = "index"
    @State private var previousEditorLayout = "automatic"
    @AppStorage("editor.wrapLines") private var wrapLines = false
    @AppStorage("editor.showLineNumbers") private var showNumbers = true
    @AppStorage("editor.synchronizeScroll") private var synchronize = true
    @State private var searchOptions = ComparisonSearchOptions()
    @State private var replacement = ""
    @State private var showSearch = false
    @State private var replacementError: String?
    @State private var compact = false
    @State private var pendingInitialLine: Int?
    private let initialPaneID: String
    @State private var navigation = 0
    @State private var baseNavigation = 0
    @State private var changeNavigation = 0
    @State private var confirmReload = false
    @State private var cursor = ComparisonCursorStatus(line: 1, column: 1, selectedCharacters: 0)
    @State private var showBase = false
    @StateObject private var resolver = ComparisonResolverState()
    @ObservedObject private var primaryEditingCommands: ComparisonEditingCommands
    @ObservedObject private var baseEditingCommands: ComparisonEditingCommands
    private var editingCommands: ComparisonEditingCommands { session.activePaneID == "base" ? baseEditingCommands : primaryEditingCommands }
    @State private var conflictLayout = "all"
    @State private var confirmMerge = false
    @State private var showConflictHelp = false
    @State private var pendingVersion: String?
    @State private var confirmVersion = false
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
        let preference = UserDefaults.standard.string(forKey: "editor.comparisonLayoutMode") ?? "automatic"
        let initialLayout = session.isHistorical && preference == "patch" ? "automatic" : preference
        _layout = State(initialValue: ["automatic", "two", "three", "patch"].contains(initialLayout) ? initialLayout : "automatic")
        session.usesPatchLayout = initialLayout == "patch"
    }
    private var editorLayout: String { layout == "patch" ? previousEditorLayout : layout }
    private var resolvedLayout: String {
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
    private func performShortcut(_ command: ShortcutCommand) -> Bool {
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
    private func requestChange(forward: Bool) -> Bool {
        guard !session.isBusy, supportsTextComparison, primaryEditingCommands.changeTargets.target(forward: forward) != nil else { return false }
        if showsCompact { compact = false }
        changeNavigation += forward ? 1 : -1
        return true
    }
    private var isStaticDocument: Bool {
        ["pdf", "svg"].contains((session.path as NSString).pathExtension.lowercased())
    }
    private var supportsTextComparison: Bool {
        guard let snapshot = session.snapshot, !isStaticDocument else { return false }
        return [snapshot.head, snapshot.index, snapshot.worktree, snapshot.base, snapshot.ours, snapshot.theirs].compactMap { $0 }.allSatisfy { !$0.exists || (!$0.isBinary && (!$0.exceedsPreviewLimit || $0.canStreamText)) }
    }
    private var supportsNativeComparison: Bool {
        guard let snapshot = session.snapshot, !snapshot.requiresStaticPreview else { return false }
        let revisions = [snapshot.head, snapshot.index, snapshot.worktree, snapshot.base, snapshot.ours, snapshot.theirs].compactMap { $0 }
        return revisions.allSatisfy { session.forceCompare || ($0.data?.count ?? 0) <= 2 * 1024 * 1024 }
    }
    private var showsCompact: Bool { compact && layout != "patch" && supportsNativeComparison }
    private var searchError: String? {
        if let replacementError { return replacementError }
        if case .failure = ComparisonSearch.matches(in: "", options: searchOptions) { return comparisonSearchText("Invalid regular expression") }
        return nil
    }
    private var controls: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                primaryToolbar
                ScrollView(.horizontal) { primaryToolbar.fixedSize(horizontal: true, vertical: false) }
                    .scrollIndicators(.hidden)
            }.frame(height: 32)
            if session.snapshot?.isConflict == true {
                Divider()
                ViewThatFits(in: .horizontal) {
                    conflictToolbar
                    ScrollView(.horizontal) { conflictToolbar.fixedSize(horizontal: true, vertical: false) }
                        .scrollIndicators(.hidden)
                }.frame(height: 32)
            }
        }.controlSize(.small).auvGitChrome()
    }
    private var primaryToolbar: some View {
        HStack(spacing: 6) {
            comparisonToolbar
            if let error = session.error { FloatingNotice(message: error, guidance: noticeText("Review the file and reload the comparison before trying again. Save any draft you want to keep before reloading. The message remains available here until the next operation.")) }
            HStack(spacing: 6) {
                Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(session.repository.url.appendingPathComponent(session.path).path, forType: .string) } label: { ComparisonToolbarIcon(name: "doc.on.doc") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .help(designCompareText("Copy path")).accessibilityLabel(designCompareText("Copy path"))
                if session.isDirty { Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.orange).help(compareText("Unsaved changes")).accessibilityLabel(compareText("Unsaved changes")) }
                Button { if session.isDirty { confirmReload = true } else { Task { await session.reload() } } } label: { ComparisonToolbarIcon(name: "arrow.clockwise") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .disabled(session.isBusy).help(compareText("Reload")).accessibilityLabel(compareText("Reload"))
                Button { editingCommands.undo() } label: { ComparisonToolbarIcon(name: "arrow.uturn.backward") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .help(designCompareText("Undo")).accessibilityLabel(designCompareText("Undo"))
                    .disabled(session.isBusy || layout == "patch" || !editingCommands.canUndo)
                Button { editingCommands.redo() } label: { ComparisonToolbarIcon(name: "arrow.uturn.forward") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .help(designCompareText("Redo")).accessibilityLabel(designCompareText("Redo"))
                    .disabled(session.isBusy || layout == "patch" || !editingCommands.canRedo)
                Menu {
                    if let snapshot = session.snapshot {
                        if session.isHistorical { versionButton(session.historySourceTitle, snapshot.head); versionButton(session.historyRevisionTitle, snapshot.worktree) }
                        else if snapshot.isConflict { versionButton("Ours", snapshot.ours); versionButton("Theirs", snapshot.theirs); versionButton("Base", snapshot.base) }
                        else { versionButton("HEAD", snapshot.head); versionButton("Index", snapshot.index) }
                    }
                } label: { ComparisonToolbarIcon(name: "doc.badge.arrow.up") }.buttonStyle(ComparisonToolbarButtonStyle()).menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize().frame(width: 22, height: 24)
                    .help(compareText("Use Version")).accessibilityLabel(compareText("Use Version"))
                    .disabled(!session.canEdit || session.isBusy || layout == "patch")
                if let snapshot = session.snapshot {
                    ExternalComparisonButton(snapshot: snapshot, iconOnly: true, resultText: session.draft, resultEncoding: session.preferredEncoding, onResult: { session.pendingExternalResult = $0 })
                        .font(.system(size: 11)).fixedSize()
                }
                ComparisonExtrasMenu(session: session).frame(height: 24)
                ComparisonParityMenu(session: session)
                if session.preparingForceCompare { Button(comparisonParityText("cancelForce")) { session.cancelForceCompare() } }
                Button { Task { await session.save() } } label: { ComparisonToolbarIcon(name: "square.and.arrow.down") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .configuredShortcut(.compareSave, using: shortcuts).help(compareText("Save")).accessibilityLabel(compareText("Save"))
                    .fixedSize().layoutPriority(1).disabled(!session.isDirty || session.isBusy)
                if session.snapshot?.isConflict != true {
                    Button { Task { await session.stage(resolve: false) } } label: { ComparisonToolbarIcon(name: "tray.and.arrow.down") }.buttonStyle(ComparisonToolbarButtonStyle())
                        .help(compareText("Save & Stage")).accessibilityLabel(compareText("Save & Stage"))
                        .foregroundStyle(Color.accentColor).fixedSize().layoutPriority(1).disabled(session.isBusy || !session.canEdit)
                }
            }.fixedSize()
        }.buttonStyle(ToolbarRowButtonStyle(minimumWidth: 22)).font(.system(size: 11)).padding(.horizontal, 12).frame(height: 32)
    }
    private var comparisonToolbar: some View {
        HStack(spacing: 6) {
            Picker(compareText("Layout"), selection: $layout) {
                Text(compareText("Automatic")).tag("automatic")
                Text(compareText("Two Columns")).tag("two")
                Text(compareText("Three Columns")).tag("three")
                if !session.isHistorical { Text(compareText("Patch")).tag("patch") }
            }.pickerStyle(.menu).labelsHidden().frame(width: 115, height: 24).accessibilityLabel(compareText("Layout"))
            if resolvedLayout == "two" && !session.isHistorical && session.snapshot?.isConflict != true {
                Picker(compareText("Baseline"), selection: $baseline) { Text("HEAD").tag("head"); Text(compareText("Index")).tag("index") }
                    .labelsHidden().frame(width: 65, height: 24).accessibilityLabel(compareText("Baseline"))
            }
            Button { showSearch.toggle() } label: { ComparisonToolbarIcon(name: "magnifyingglass") }.buttonStyle(ComparisonToolbarButtonStyle())
                .help(comparisonSearchText("Search and replace")).accessibilityLabel(comparisonSearchText("Search and replace"))
                .auvGitPopover(isPresented: Binding(get: { showSearch && supportsNativeComparison }, set: { showSearch = $0 }), arrowEdge: .bottom) {
                    ComparisonSearchPopover(options: $searchOptions, replacement: $replacement, matchCount: editingCommands.searchTotal, matchIndex: editingCommands.searchCurrent,
                        canReplace: session.canEdit(session.activePaneID) && !session.isBusy && layout != "patch", onNavigate: { forward in
                            compact = false
                            if session.activePaneID == "base" { baseNavigation += forward ? 1 : -1 }
                            else { navigation += forward ? 1 : -1 }
                        }, onReplace: { all in
                            compact = false
                            replacementError = editingCommands.replaceSearch(options: searchOptions, replacement: replacement, all: all)
                        }, error: searchError, onClose: {
                            showSearch = false
                            DispatchQueue.main.async { editingCommands.focusEditor() }
                        })
                }.disabled(session.snapshot == nil || !supportsTextComparison)
            Button { compact.toggle() } label: { ComparisonToolbarIcon(name: "line.3.horizontal.decrease") }.buttonStyle(ComparisonToolbarButtonStyle())
                .help(comparisonSearchText("Compact differences")).accessibilityLabel(comparisonSearchText("Compact differences"))
                .foregroundStyle(compact ? Color.accentColor : Color.primary)
                .disabled(layout == "patch" || !supportsTextComparison)
            HStack(spacing: 2) {
                Button { _ = requestChange(forward: false) } label: { ComparisonToolbarIcon(name: "arrow.up") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .help(compareText("Previous change")).accessibilityLabel(compareText("Previous change")).disabled(!supportsTextComparison || session.isBusy || !primaryEditingCommands.canNavigatePreviousChange)
                Button { _ = requestChange(forward: true) } label: { ComparisonToolbarIcon(name: "arrow.down") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .help(compareText("Next change")).accessibilityLabel(compareText("Next change")).disabled(!supportsTextComparison || session.isBusy || !primaryEditingCommands.canNavigateNextChange)
            }
            CompareDisplayButton(title: designCompareText("Sync"), symbol: "link", enabled: $synchronize)
            CompareDisplayButton(title: designCompareText("Wrap"), symbol: "text.alignleft", enabled: $wrapLines)
            CompareDisplayButton(title: designCompareText("Lines"), symbol: "list.number", enabled: $showNumbers)
            Spacer(minLength: 0)
            if session.snapshot?.isConflict != true && !session.isHistorical {
                Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                    .help(designCompareText("HEAD ← Index ← Working Tree"))
                    .accessibilityLabel(designCompareText("HEAD ← Index ← Working Tree"))
            }
        }.buttonStyle(ToolbarRowButtonStyle(minimumWidth: 22)).frame(height: 32)
    }
    private var conflictToolbar: some View {
        HStack(spacing: 8) {
            ConflictResolverToolbar(state: resolver, blocks: ConflictDraft.blocks(in: session.draft), enabled: session.canEdit && !session.isBusy && layout != "patch", malformed: ConflictDraft.blocks(in: session.draft).isEmpty && ConflictDraft.hasConflictMarkers(in: session.draft))
            Picker(resolverText("Resolver layout"), selection: $conflictLayout) {
                Text(resolverText("Ours + Result")).tag("left")
                Text(resolverText("All three")).tag("all")
                Text(resolverText("Result + Theirs")).tag("right")
                Text(comparisonParityText("mergeBelow")).tag("below")
            }.pickerStyle(.menu).labelsHidden().frame(width: 145, height: 24).accessibilityLabel(resolverText("Resolver layout"))
            Button(comparisonParityText("compareBase")) { if let snapshot = session.snapshot { BaseComparisonPresenter.show(snapshot: snapshot, path: session.path) } }
            Button(compareText("Auto Merge")) { if session.isDirty { confirmMerge = true } else { Task { await session.autoMerge() } } }
                .fixedSize().disabled(session.isBusy)
            Button { showConflictHelp.toggle() } label: { ComparisonToolbarIcon(name: "info.circle") }.buttonStyle(ComparisonToolbarButtonStyle())
                .foregroundStyle(.secondary)
                .help(compareText("Conflict: edit the result, save, then mark resolved")).accessibilityLabel(compareText("Conflict: edit the result, save, then mark resolved"))
                .auvGitPopover(isPresented: $showConflictHelp, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(compareText("Conflict: edit the result, save, then mark resolved")).fontWeight(.semibold)
                        Text(resolverText("Ours = Stage 2; Theirs = Stage 3. During rebase, Ours is the upstream side."))
                        Text(compareText("Choices change the draft only. Save, then mark resolved to stage it."))
                    }.font(.callout).padding(16).frame(width: 340)
                }
        }.buttonStyle(ToolbarRowButtonStyle(minimumWidth: 22)).font(.system(size: 11)).padding(.horizontal, 12).frame(height: 32)
    }
    private func versionButton(_ name: String, _ version: FileRevisionContent?) -> some View {
        Button(compareText(name)) {
            let revision = session.preferredEncoding.flatMap { version?.reinterpreting(as: $0) } ?? version
            if let text = revision?.text {
                if session.isDirty("worktree") { pendingVersion = text; confirmVersion = true } else { session.edit("worktree", text: text) }
            }
        }.disabled((session.preferredEncoding.flatMap { version?.reinterpreting(as: $0) } ?? version)?.text == nil)
    }
    private func column(_ id: String, _ name: String, _ revision: FileRevisionContent?, editable: Bool = true) -> ComparisonEditorColumn {
        let revision = session.preferredEncoding.flatMap { encoding in revision?.reinterpreting(as: encoding) } ?? revision
        let keepsTextSurface = editable && session.canEdit(id)
        let message = revision?.text != nil || keepsTextSurface ? nil : (revision?.unavailableReason.map { compareText($0) } ?? (revision?.exists == true ? nil : compareText("File does not exist in this version")))
        let canEdit = editable && session.canEdit(id)
        let formatSource = id == "worktree" ? session.mergeResultTextSource ?? revision : revision
        return ComparisonEditorColumn(id: id, title: URL(fileURLWithPath: session.path).lastPathComponent + " — " + compareText(name), text: editable ? session.text(in: id) : (revision?.text ?? ""), isEditable: canEdit && !session.isBusy, message: message, detail: session.isDirty(id) ? compareText("Unsaved changes") : canEdit ? compareText("Editable Copy") : revision?.objectID.map { String($0.prefix(8)) } ?? designCompareText("Read-only"), preservesUndo: canEdit, lineEnding: formatSource?.data.map { ComparisonTextDecoder.format(of: $0, encoding: session.preferredEncoding).lineEnding } ?? .lf)
    }
    private var columns: [ComparisonEditorColumn] {
        guard let snapshot = session.snapshot else { return [] }
        if session.isHistorical {
            let sources = [column("head", session.historySourceTitle, snapshot.head), column("worktree", session.historyRevisionTitle, snapshot.worktree)]
            return resolvedLayout == "three" ? sources + [column("current", "Working Tree", session.historicalWorktree)] : sources
        }
        if snapshot.isConflict {
            let left = column("ours", "Ours (Stage 2)", snapshot.ours)
            let result = column("worktree", session.canEdit ? "Merge Result (Editable)" : "Merge Result (Read-only)", session.savedWorktree, editable: true)
            let right = column("theirs", "Theirs (Stage 3)", snapshot.theirs)
            if conflictLayout == "left" { return [left, result] }
            if conflictLayout == "right" { return [result, right] }
            return [left, result, right]
        }
        let title = session.canEdit ? "Working Tree (Editable)" : "Working Tree (Read-only)"
        let working = column("worktree", title, session.savedWorktree, editable: true)
        if resolvedLayout == "two" {
            let useHead = editorLayout == "automatic" ? snapshot.presentation.leftRevision == .head : baseline == "head"
            return [useHead ? column("head", "HEAD", snapshot.head) : column("index", "Index", snapshot.index), working]
        }
        return [column("head", "HEAD", snapshot.head), column("index", "Index", snapshot.index), working]
    }
}

private struct CompareWindowContent: View {
    let title: String
    let repository: GitRepository
    let target: DiffTarget?
    let stash: String?
    @AppStorage(L10n.preferenceKey) private var language = "system"
    @State private var ignoreWhitespace = false
    @State private var text = ""
    @State private var preview: FileComparisonSnapshot?
    @State private var error: String?
    @State private var isLoading = true
    @State private var version = UUID()
    private var revisionTitles: (String?, String?) {
        switch target {
        case .commit(let hash, let path):
            let name = URL(fileURLWithPath: path).lastPathComponent
            let revision = String(hash.prefix(8))
            return (name + " — " + revision + "~1", name + " — " + revision)
        case .staged(let path):
            let name = URL(fileURLWithPath: path).lastPathComponent
            return (name + " — HEAD", name + " — " + compareText("Index"))
        case .worktree(let path, _):
            let name = URL(fileURLWithPath: path).lastPathComponent
            return (name + " — " + compareText("Index"), name + " — " + compareText("Working Tree"))
        case .between(let from, let to, _, _): return (from.revisionTitle, to.revisionTitle)
        case nil: return (nil, nil)
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if let error { FloatingNotice(message: error, guidance: noticeText("Check that the repository and selected revision are still available, then use Refresh to retry. The command below reports the current repository state without changing files or the index."), command: "git status --short") }
                Text(repository.url.lastPathComponent).foregroundStyle(.secondary); Spacer()
                Toggle(interactionText("Ignore Whitespace"), isOn: $ignoreWhitespace).disabled(stash != nil)
                Button(interactionText("Refresh")) { Task { await reload() } }
            }.font(.caption).padding(10)
            DiffPane(text: text, title: title, isLoading: isLoading, preview: preview, leftRevisionTitle: revisionTitles.0, rightRevisionTitle: revisionTitles.1, standaloneShortcuts: true)
        }.background(ComparisonKeyboardRegion(standalone: true, commands: [.compareReload]) { command in
            guard command == .compareReload, !isLoading else { return false }
            Task { await reload() }; return true
        }).buttonBorderShape(.roundedRectangle(radius: 6)).environment(\.locale, L10n.locale).task { await reload() }
            .onChange(of: ignoreWhitespace) { _, _ in Task { await reload() } }.onDisappear { version = UUID() }
    }
    private func reload() async {
        let token = UUID(); version = token; isLoading = true; error = nil; preview = nil
        do {
            let output: String
            if let stash { output = try await repository.stashDiff(ref: stash) }
            else if let target {
                let result = try await repository.displayDiff(target: target, ignoreWhitespace: ignoreWhitespace)
                guard token == version else { return }
                preview = result.preview
                output = result.text
            }
            else { output = "" }
            guard token == version else { return }; text = output
        } catch { if token == version { self.error = OperationFailure.message(error, repository: repository.url) } }
        if token == version { isLoading = false }
    }
}
