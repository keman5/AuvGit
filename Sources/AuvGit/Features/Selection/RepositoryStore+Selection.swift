import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Phase 3: selection state cluster split out of RepositoryStore
/// (workspace file selection + history row/commit selection).
/// @Observable (macOS 14); the store facade keeps the original names.
@MainActor
@Observable
final class SelectionState {
    var selectedPaths: Set<String> = [] {
        willSet { notifyChange(session: true) }
    }
    var automaticallySelectedPath: String? {
        willSet { notifyChange() }
    }
    var initialWorkspaceSelectionReady = false {
        willSet { notifyChange() }
    }
    var displaysHistorySelection = false {
        willSet { notifyChange(session: true) }
    }
    var selectedHistoryIDs: Set<String> = [] {
        willSet { notifyChange(session: true) }
    }
    var historyComparisonRange: HistoryComparisonRange? {
        willSet { notifyChange(session: true) }
        didSet { historyComparisonRangeChanged.send(historyComparisonRange) }
    }
    var auxiliaryHistoryBranch: String? {
        willSet { notifyChange(session: true) }
    }
    var selectedCommit: String? {
        willSet { notifyChange(session: true) }
        didSet { onSelectedCommitChanged?() }
    }
    var selectedCommitPath: String? {
        willSet { notifyChange(session: true) }
    }
    var historySelectionTask: Task<Void, Never>? {
        willSet { notifyChange() }
    }
    var historySelectionVersion = UUID() {
        willSet { notifyChange() }
    }
    /// Set by RepositoryStore: cancels detail/diff work and clears the
    /// multi-selection when the primary commit leaves it (the former
    /// selectedCommit didSet in the store).
    @ObservationIgnored var onSelectedCommitChanged: (@MainActor () -> Void)?
    /// Combine bridge for non-SwiftUI consumers that used the old
    /// $historyComparisonRange publisher.
    @ObservationIgnored let historyComparisonRangeChanged = PassthroughSubject<HistoryComparisonRange?, Never>()
    /// Transitional bridge (phase 3): set by RepositoryStore to forward
    /// cluster mutations to its objectWillChange synchronously, matching
    /// the old @Published invalidation timing for non-body consumers.
    /// Remove once every consumer observes its cluster directly.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    /// Session-persisted selection fields only: forwarded synchronously,
    /// never coalesced (see HistoryState.onSessionChange).
    @ObservationIgnored var onSessionChange: (@MainActor () -> Void)?
    func notifyChange(session: Bool = false) {
        onChange?()
        if session { onSessionChange?() }
    }
}

@MainActor
extension RepositoryStore {
    var selectedPaths: Set<String> {
        get { selectionState.selectedPaths }
        set { selectionState.selectedPaths = newValue }
    }
    var automaticallySelectedPath: String? {
        get { selectionState.automaticallySelectedPath }
        set { selectionState.automaticallySelectedPath = newValue }
    }
    var initialWorkspaceSelectionReady: Bool {
        get { selectionState.initialWorkspaceSelectionReady }
        set { selectionState.initialWorkspaceSelectionReady = newValue }
    }
    var displaysHistorySelection: Bool {
        get { selectionState.displaysHistorySelection }
        set { selectionState.displaysHistorySelection = newValue }
    }
    var selectedHistoryIDs: Set<String> {
        get { selectionState.selectedHistoryIDs }
        set { selectionState.selectedHistoryIDs = newValue }
    }
    var historyComparisonRange: HistoryComparisonRange? {
        get { selectionState.historyComparisonRange }
        set { selectionState.historyComparisonRange = newValue }
    }
    var auxiliaryHistoryBranch: String? {
        get { selectionState.auxiliaryHistoryBranch }
        set { selectionState.auxiliaryHistoryBranch = newValue }
    }
    var selectedCommit: String? {
        get { selectionState.selectedCommit }
        set { selectionState.selectedCommit = newValue }
    }
    var selectedCommitPath: String? {
        get { selectionState.selectedCommitPath }
        set { selectionState.selectedCommitPath = newValue }
    }
    var historySelectionTask: Task<Void, Never>? {
        get { selectionState.historySelectionTask }
        set { selectionState.historySelectionTask = newValue }
    }
    var historySelectionVersion: UUID {
        get { selectionState.historySelectionVersion }
        set { selectionState.historySelectionVersion = newValue }
    }
    func historyPrimarySelectionChanged() {
        guard !isRestoringViewState else { return }
        guard !followsCurrentBranch else { return }
        guard let selectedCommit else { selectHistoryRows([]); return }
        if !selectedHistoryIDs.contains(selectedCommit) || selectedHistoryIDs.isEmpty {
            selectHistoryRows([selectedCommit])
        }
    }

    /// Journal selection keeps the workspace's file list and preview intact.
    func selectJournalRows(_ ids: Set<String>) {
        guard !isRestoringViewState else { return }
        let wasHistorical = displaysHistorySelection || historyComparisonRange != nil
        historySelectionTask?.cancel(); historySelectionVersion = UUID()
        detailTask?.cancel(); detailVersion = UUID()
        selectedHistoryIDs = ids.intersection(Set(commits.map(\.hash)))
        if !selectedHistoryIDs.isEmpty { selectFirstHistoryCommit = false }
        if !selectedHistoryIDs.contains(selectedCommit ?? "") {
            selectedCommit = commits.first(where: { selectedHistoryIDs.contains($0.hash) })?.hash
        }
        normalizeJournalSelection()
        if wasHistorical { Task { await loadDiff() } }
    }

    func normalizeJournalSelection() {
        guard followsCurrentBranch else { return }
        let realIDs = selectedHistoryIDs.filter { id in
            if case .commit = HistoryEndpoint(id: id) { return true }
            return false
        }
        let primary = selectedCommit.flatMap { id -> String? in
            if case .commit = HistoryEndpoint(id: id) { return id }
            return nil
        } ?? realIDs.sorted().first
        selectedHistoryIDs = realIDs
        selectedCommit = primary
        displaysHistorySelection = false; historyComparisonRange = nil
        clearHistoryFileSelection(); mode = "workspace"
    }

    /// Cached log selections may predate the removal of workspace/index rows.
    func normalizeLogSelection() {
        let virtualIDs: Set<String> = [HistoryEndpoint.workingTree.id, HistoryEndpoint.index.id]
        let realIDs = selectedHistoryIDs.subtracting(virtualIDs)
        let hasVirtualPrimary = selectedCommit.map(virtualIDs.contains) == true
        guard realIDs != selectedHistoryIDs || hasVirtualPrimary else { return }
        selectedHistoryIDs = realIDs
        if hasVirtualPrimary { selectedCommit = realIDs.sorted().first }
        historyComparisonRange = nil
        clearHistoryFileSelection()
    }

    func selectHistoryRows(_ ids: Set<String>) {
        if followsCurrentBranch { selectJournalRows(ids); return }
        guard !isRestoringViewState else { return }
        let available = Set(commits.map(\.hash) + historyVirtualRows.map(\.id))
        let selected = ids.intersection(available)
        if !selected.isEmpty { selectFirstHistoryCommit = false }
        // Re-clicking an active selection must retain its explicit direction.
        if !selected.isEmpty, selected == selectedHistoryIDs { return }
        historySelectionTask?.cancel(); historySelectionVersion = UUID()
        let version = historySelectionVersion
        detailTask?.cancel(); detailVersion = UUID(); diffTask?.cancel(); diffVersion = UUID()
        selectedHistoryIDs = selected; historyComparisonRange = nil
        if !selected.contains(selectedCommit ?? "") {
            selectedCommit = (historyVirtualRows.map(\.id) + commits.map(\.hash)).first(where: selected.contains)
        }
        clearHistoryFileSelection(); clearDiff()
        guard let repository, !selected.isEmpty else { return }
        let ordered = commits.map(\.hash)
        historySelectionTask = Task {
            do {
                let range: HistoryComparisonRange?
                if selected.count == 2 { range = try await repository.historyComparisonRange(ids: selected, orderedCommitIDs: ordered) }
                else if selected == [HistoryEndpoint.workingTree.id] { range = HistoryComparisonRange(from: .index, to: .workingTree) }
                else { range = nil }
                guard !Task.isCancelled, historySelectionVersion == version, self.repository === repository, selectedHistoryIDs == selected else { return }
                historyComparisonRange = range
                guard selected.count <= 2 else { return }
                await loadCommitFiles()
            } catch {
                if !Task.isCancelled, historySelectionVersion == version, self.repository === repository { report(error) }
            }
        }
    }

    func reverseHistoryComparison() {
        guard let range = historyComparisonRange, let repository else { return }
        historySelectionTask?.cancel(); historySelectionVersion = UUID()
        historyComparisonRange = range.reversed
        let version = historySelectionVersion
        historySelectionTask = Task {
            guard self.repository === repository, historySelectionVersion == version else { return }
            await loadCommitFiles()
        }
    }

    func historyComparisonTarget(for path: String) -> DiffTarget? {
        guard let source = historyFileSource else { return nil }
        let file = commitFiles.first { $0.path == path } ?? GitCommitFile(path: path, status: "M")
        let untracked = historyFileDetails?.source == source && historyFileDetails?.untracked.contains(path) == true
        return source.target(for: file, untrackedStashFile: untracked)
    }

    func showWorkspaceDiff() {
        displaysHistorySelection = false
        Task { await loadDiff() }
    }

    func setAuxiliaryHistoryBranch(_ reference: String?) {
        guard reference != auxiliaryHistoryBranch else { return }
        auxiliaryHistoryBranch = reference
        historyNavigationGeneration = UUID()
        Task { await loadHistory(reset: true) }
        requestSessionSave()
    }

    @discardableResult
    func performHistoryGraphDrop(_ request: HistoryGraphDropRequest) -> Bool {
        guard !isBusy, request.repositoryIdentity == graphRepositoryIdentity,
              let head = request.expectedHeadCommitID else { report(GitError(historyComparisonText("stalePreview"))); return false }
        let command: HistoryGraphCommand
        switch request.operation {
        case .cherryPick:
            guard case let .commits(hashes) = request.source else { return false }
            command = .cherryPick(commits: hashes, target: request.targetCommitID, expectedHead: head)
        case .reset:
            guard case .head = request.source else { return false }
            command = .reset(target: request.targetCommitID, expectedHead: head)
        case .moveBranch:
            guard case let .localBranch(name) = request.source, let source = request.expectedSourceCommitID else { return false }
            command = .moveBranch(name: name, target: request.targetCommitID, expectedSource: source)
        case .rebase:
            let branch: String?, source: String?, commits: [String]?
            switch request.source {
            case let .localBranch(name): branch = name; source = request.expectedSourceCommitID; commits = nil
            case let .commits(hashes): branch = nil; source = nil; commits = hashes
            case .head: branch = nil; source = nil; commits = nil
            }
            command = .rebase(target: request.targetCommitID, expectedHead: head, branch: branch, expectedSource: source, commits: commits)
        }
        let started = operation(graphFeatureText(request.operation.rawValue)) { repository in try await repository.executeHistoryGraphCommand(command) }
        if !started { report(GitError(workspaceStatusFailure ?? L10n.text("busy", table: "HistoryReset"))) }
        return started
    }

    func loadHistoryOverlap(_ selected: String, candidates: [String]) async throws -> [String: Int] {
        guard let repository else { return [:] }
        let version = repoVersion
        let result = try await repository.historyOverlap(selected: selected, candidates: candidates)
        guard !Task.isCancelled, repoVersion == version, self.repository === repository else { throw CancellationError() }
        return result
    }
}
