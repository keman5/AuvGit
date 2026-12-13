import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization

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
    @Published var latestSnapshot: FileComparisonSnapshot?
    @Published var savedWorktree: FileRevisionContent?
    @Published var draft = ""
    @Published var versionDrafts: [String: String] = [:]
    @Published var activePaneID = "worktree"
    @Published var historicalWorktree: FileRevisionContent?
    var draftBaseline = ""
    var versionBaselines: [String: String] = [:]
    @Published var indexDraft = ""
    @Published var partial: PartialStagingSnapshot?
    @Published var unstagePartial = false
    var patchGeneration = 0
    @Published var isBusy = false
    @Published var error: String?
    @Published var status = ""
    @Published var patch = ""
    @Published var ignoreWhitespace = false
    @Published var ignoreCase = false
    @Published var ignoreLineEndings = false
    @Published var languageOverride = "automatic" { didSet { SettingsStore.shared.set(languageOverride, for: SettingsKeys.comparisonLanguage(repositoryPath: repository.url.path, path: path)) } }
    @Published var forceCompare = false
    @Published var preparingForceCompare = false
    var forceTask: Task<Void, Never>?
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
    var usesMergeResultSource: Bool { !isHistorical && snapshot?.isConflict == true }
    var mergeResultTextSource: FileRevisionContent? {
        guard usesMergeResultSource, let savedWorktree else { return nil }
        return snapshot?.mergeResultTextSource(workingCopy: savedWorktree, encoding: preferredEncoding)
    }
    var isHistorical: Bool { switch target { case .commit, .between: return true; default: return false } }
    var revisions: [String: FileRevisionContent] {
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
    init(repository: GitRepository, path: String, target: DiffTarget? = nil) { self.repository = repository; self.path = path; self.target = target; self.languageOverride = SettingsStore.shared.value(for: SettingsKeys.comparisonLanguage(repositoryPath: repository.url.path, path: path)) }
}
