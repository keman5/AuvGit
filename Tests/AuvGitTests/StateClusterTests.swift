import XCTest
import os
import Combine
import Observation
import GitCore
@testable import AuvGit

/// Workspace/Branch/Remote/Stash/Diff clusters split out of
/// RepositoryStore: facade equivalence, synchronous objectWillChange
/// forwarding, and session-channel isolation (only persisted fields
/// request session encoding, synchronously and uncoalesced).
@MainActor
final class StateClusterTests: XCTestCase {
    func testFacadeReadsAndWritesClusterState() {
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        let file = GitFile(path: "a.txt", originalPath: nil, indexStatus: "M", worktreeStatus: " ")
        store.files = [file]
        XCTAssertEqual(store.workspaceState.files, [file])
        store.workspaceState.mode = "history"
        XCTAssertEqual(store.mode, "history")
        let branch = GitBranch(name: "main", isCurrent: true, isRemote: false, upstream: nil, worktreePath: nil)
        store.branches = [branch]; store.branch = "main"
        XCTAssertEqual(store.branchState.branches, [branch])
        XCTAssertEqual(store.branchState.branch, "main")
        store.remoteNames = ["origin"]
        XCTAssertEqual(store.remoteState.remoteNames, ["origin"])
        let stash = GitStash(ref: "stash@{0}", subject: "wip", hash: "abc")
        store.stashState.stashes = [stash]
        XCTAssertEqual(store.stashes, [stash])
        store.diffText = "diff"; store.loadingDiff = true
        XCTAssertEqual(store.diffState.diffText, "diff")
        XCTAssertTrue(store.diffState.loadingDiff)
        store.setDiffTitle("Select a file to view changes")
        XCTAssertEqual(store.diffTitle, "Select a file to view changes")
    }

    func testLiveClusterFieldsInvalidateButNeverTouchSessionChannel() {
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        var saves = 0, invalidations = 0
        let session = store.sessionChanges.sink { saves += 1 }
        let willChange = store.objectWillChange.sink { invalidations += 1 }
        defer { session.cancel(); willChange.cancel() }
        let mutations: [() -> Void] = [
            { store.files = [] }, { store.filesGeneration = UUID() },
            { store.pendingRepositoryPath = "/tmp/x" }, { store.unavailableRepository = nil },
            { store.repositoryOperation = .merge }, { store.rebaseEditStop = true },
            { store.recreatableConflicts = ["a.txt"] }, { store.recentCommitMessages = ["m"] },
            { store.workspaceCommitRequest = nil }, { store.workspaceStatusFailure = "boom" },
            { store.branches = [] }, { store.branch = "main" },
            { store.remoteNames = ["origin"] }, { store.stashes = [] },
            { store.diffText = "diff" }, { store.conflictPreview = nil },
            { store.loadingDiff = true }, { store.diffState.diffTitleKey = "Other" },
            { store.diffState.diffLeftRevision = "HEAD" }
        ]
        for mutate in mutations { mutate() }
        XCTAssertEqual(saves, 0, "Live cluster churn must not request session encoding")
        XCTAssertEqual(invalidations, mutations.count,
                       "Every cluster mutation forwards objectWillChange synchronously, uncoalesced")
    }

    func testPersistedClusterFieldsPublishSessionChangesSynchronously() {
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        var saves = 0
        let session = store.sessionChanges.sink { saves += 1 }
        defer { session.cancel() }
        XCTAssertEqual(saves, 0, "Subscribing must not replay persisted fields")
        let mutations: [() -> Void] = [
            { store.repositoryURL = URL(fileURLWithPath: "/tmp/cluster-test") },
            { store.openRepositories = ["/tmp/cluster-test"] },
            { store.mode = "history" }, { store.fileFilter = "a" },
            { store.commitMessage = "draft" }, { store.amend = true },
            { store.stagedDiff = true }, { store.ignoreWhitespace = true }
        ]
        for mutate in mutations {
            let previous = saves
            mutate()
            XCTAssertEqual(saves, previous + 1, "Each persisted-field change publishes exactly once, synchronously")
        }
    }

    func testCombineBridgesPublishNewValuesWithoutReplay() {
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        var fileCounts: [Int] = [], branchCounts: [Int] = [], urls: [String?] = []
        let subscriptions = [
            store.workspaceState.filesChanged.sink { fileCounts.append($0.count) },
            store.branchState.branchesChanged.sink { branchCounts.append($0.count) },
            store.workspaceState.repositoryURLChanged.sink { urls.append($0?.path) }
        ]
        defer { subscriptions.forEach { $0.cancel() } }
        XCTAssertTrue(fileCounts.isEmpty && branchCounts.isEmpty && urls.isEmpty,
                      "Bridges must not replay the current value on subscribe")
        store.files = [GitFile(path: "a.txt", originalPath: nil, indexStatus: "M", worktreeStatus: " ")]
        store.branches = [GitBranch(name: "main", isCurrent: true, isRemote: false, upstream: nil, worktreePath: nil)]
        store.repositoryURL = URL(fileURLWithPath: "/tmp/cluster-test")
        XCTAssertEqual(fileCounts, [1])
        XCTAssertEqual(branchCounts, [1])
        XCTAssertEqual(urls, ["/tmp/cluster-test"])
    }

    func testRepositoryChangeClearsPerRepositoryStateOnlyOnIdentityChange() {
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        let repository = GitRepository(url: URL(fileURLWithPath: "/tmp/cluster-repo"))
        store.repositoryOperation = .merge; store.rebaseEditStop = true
        store.recreatableConflicts = ["a.txt"]; store.selectedHistoryIDs = ["abc"]
        store.repository = repository
        XCTAssertNil(store.repositoryOperation)
        XCTAssertFalse(store.rebaseEditStop)
        XCTAssertTrue(store.recreatableConflicts.isEmpty)
        XCTAssertTrue(store.selectedHistoryIDs.isEmpty)
        store.rebaseEditStop = true
        store.repository = repository
        XCTAssertTrue(store.rebaseEditStop, "Re-assigning the same repository must not clear state")
    }

    func testClusterFieldsAreObservationTracked() {
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        let tracked = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = store.branchState.branch
            _ = store.diffState.diffText
        } onChange: { tracked.withLock { $0 += 1 } }
        store.branch = "feature"
        XCTAssertEqual(tracked.withLock { $0 }, 1)
    }
}
