import Foundation
import GitCore

struct HistoryMemorySnapshot {
    let files: [GitFile]
    let filesGeneration: UUID
    let branches: [GitBranch]
    var remoteNames: [String] = []
    let branch: String
    let stashes: [GitStash]
    let observedState: RepositoryChangeState?
    let historyState: String?
    let mainHistoryHead: String?
    let historyScope: [String]?
    let commits: [GitCommit]
    var incomingCommits: [GitCommit] = []
    var hasMoreIncoming = true
    let loadedCount: Int
    let hasMore: Bool
    let localUnpushedCommitHashes: Set<String>?
    let viewState: RepositoryViewState
    let commitFiles: [GitCommitFile]
    let diffText: String
    let staticPreview: FileComparisonSnapshot?
    let conflictPreview: FileComparisonSnapshot?
    let diffIdentity: String?
    let diffFilename: String?
    let diffLeft: String?
    let diffRight: String?
    let diffTitle: String
    let diffArguments: [String]
    let retainedBytes: Int
    var workspaceStatusFailure: String? = nil
    var historyFileDetails: (source: HistoryFileSource, untracked: Set<String>)? = nil
    var historyPageSource: HistoryPageSource? = nil
    var graphHeadCommitID: String? = nil

    func presentation(tree: [WorkspaceFileNode]?) -> RepositoryPresentationSnapshot {
        // The disk cache presents content while fresh validation supplies filesystem state.
        RepositoryPresentationSnapshot(files: files, branches: branches, remoteNames: remoteNames,
            branch: branch, stashes: stashes, commits: commits, commitFiles: commitFiles,
            tree: tree, loadedCount: loadedCount, hasMore: hasMore, observedState: nil,
            historyState: historyState, mainHistoryHead: mainHistoryHead, historyScope: historyScope,
            localUnpushedCommitHashes: localUnpushedCommitHashes, diffText: diffText,
            diffIdentity: diffIdentity, diffFilename: diffFilename, diffLeft: diffLeft,
            diffRight: diffRight, diffTitle: diffTitle, diffArguments: diffArguments,
            workspaceStatusFailure: workspaceStatusFailure, graphHeadCommitID: graphHeadCommitID)
    }
}

/// Per-store snapshots used to present a project while its fresh state loads.
struct HistoryMemoryCache {
    private var snapshots: [String: HistoryMemorySnapshot] = [:]
    var paths: [String] { Array(snapshots.keys) }

    subscript(path: String) -> HistoryMemorySnapshot? { snapshots[path] }

    mutating func removeValue(forKey path: String) {
        snapshots.removeValue(forKey: path)
    }

    mutating func insert(_ snapshot: HistoryMemorySnapshot, for path: String, openPaths: [String], activePath: String?) {
        if snapshots[path] == nil, snapshots.count >= 32,
           let candidate = openPaths.first(where: { $0 != path && snapshots[$0] != nil }) ?? snapshots.keys.first {
            snapshots.removeValue(forKey: candidate)
        }
        snapshots[path] = snapshot

        while snapshots.count > 1 && exceedsContentBudget {
            guard let candidate = snapshots.keys.first(where: { $0 != path && $0 != activePath }) else { break }
            snapshots.removeValue(forKey: candidate)
        }
    }

    private var exceedsContentBudget: Bool {
        snapshots.values.reduce(0) { $0 + $1.files.count + $1.commits.count } > 100_000
            || snapshots.values.reduce(0) { $0 + $1.retainedBytes } > 128 * 1024 * 1024
    }
}
