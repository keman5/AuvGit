import XCTest
@testable import AuvGit
@testable import GitCore

@MainActor
final class AuditFix1LogHistoryTests: XCTestCase {
    private func commit(_ hash: String, subject: String? = nil) -> GitCommit {
        GitCommit(hash: hash, parents: [], author: "A", date: .distantPast,
                  subject: subject ?? hash, body: "", refs: [])
    }

    // F2: widening the scope for a requested branch keeps checked refs.
    func testViewLogScopeWideningPreservesCheckedRefs() {
        let checked: Set<String> = ["refs/heads/main", "refs/heads/topic", HistoryBranchScope.allStashes]
        let widened = HistoryBranchScope.widened(checked, forBranch: "refs/remotes/origin/review")
        XCTAssertEqual(widened, checked.union(["refs/remotes/origin/review"]))
        XCTAssertEqual(HistoryBranchScope.widened(checked, forBranch: "refs/heads/main"), checked)
    }

    // F3: deep selections are retained only while still in the checked scope.
    func testSelectionRetentionRequiresScopeMembership() {
        func inScope(checked: Set<String>, containing: [String], stash: [String] = [], recyclable: [String] = []) -> Bool {
            HistoryBranchScope.selectionIsInScope(selected: "deep", containingRefs: containing, checkedRefs: checked,
                currentBranchRef: "refs/heads/main", checkedStashHashes: stash, recyclableHashes: recyclable)
        }
        XCTAssertTrue(inScope(checked: ["HEAD"], containing: ["refs/heads/main"]))
        XCTAssertTrue(inScope(checked: ["refs/heads/topic"], containing: ["refs/heads/topic", "refs/heads/main"]))
        XCTAssertFalse(inScope(checked: ["refs/heads/main"], containing: ["refs/heads/unrelated"]))
        XCTAssertFalse(inScope(checked: [], containing: ["refs/heads/main"]))
        XCTAssertTrue(inScope(checked: [HistoryBranchScope.allStashes], containing: [], stash: ["deep"]))
        XCTAssertTrue(inScope(checked: [HistoryBranchScope.recyclable], containing: [], recyclable: ["deep"]))
    }

    // F4: fold hit-testing uses the row's drawn lanes, not the column width.
    func testGraphClickHitUsesRowLaneWidthNotColumnWidth() {
        // Two lanes: graph ends at leadingInset(1) + 24 + 4 = 29.
        XCTAssertTrue(HistoryGraphClickHit.contains(x: 10, rowLaneCount: 2))
        XCTAssertTrue(HistoryGraphClickHit.contains(x: 28, rowLaneCount: 2))
        XCTAssertFalse(HistoryGraphClickHit.contains(x: 29, rowLaneCount: 2))
        XCTAssertFalse(HistoryGraphClickHit.contains(x: 200, rowLaneCount: 2))
        XCTAssertTrue(HistoryGraphClickHit.contains(x: 100, rowLaneCount: 10))
    }

    // F5: every sidebar row kind is navigable regardless of checked scope.
    func testSidebarReferenceNavigability() {
        let branches = [GitBranch(name: "main", isCurrent: true, isRemote: false),
                        GitBranch(name: "origin/review", isCurrent: false, isRemote: true)]
        XCTAssertTrue(LogBranchSelection.isNavigable("HEAD", branches: branches))
        XCTAssertTrue(LogBranchSelection.isNavigable("refs/heads/main", branches: branches))
        XCTAssertTrue(LogBranchSelection.isNavigable("refs/remotes/origin/review", branches: branches))
        XCTAssertTrue(LogBranchSelection.isNavigable("refs/tags/v1", branches: branches))
        XCTAssertTrue(LogBranchSelection.isNavigable("$stash:abc", branches: branches))
        XCTAssertTrue(LogBranchSelection.isNavigable(HistoryBranchScope.recyclable, branches: branches))
        XCTAssertFalse(LogBranchSelection.isNavigable("refs/heads/gone", branches: branches))
        XCTAssertFalse(LogBranchSelection.isNavigable("$allStashes", branches: branches))
    }

    // F6: a failed/duplicate page can be retried after a short interval, and
    // resetting (navigation/query change) re-arms immediately.
    func testPaginationGateRetriesAfterFailedPage() {
        var gate = HistoryPaginationGate(prefetchDistance: 10)
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(gate.shouldRequestMore(visibleIndex: 24, commitCount: 25, hasMore: true, isLoading: false, now: start))
        gate.loadFinished(commitCount: 25, now: start)
        XCTAssertFalse(gate.shouldRequestMore(visibleIndex: 24, commitCount: 25, hasMore: true, isLoading: false, now: start.addingTimeInterval(1)))
        XCTAssertTrue(gate.shouldRequestMore(visibleIndex: 24, commitCount: 25, hasMore: true, isLoading: false, now: start.addingTimeInterval(3)))
    }

    func testPaginationGateResetRearmsImmediately() {
        var gate = HistoryPaginationGate(prefetchDistance: 10)
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(gate.shouldRequestMore(visibleIndex: 24, commitCount: 25, hasMore: true, isLoading: false, now: start))
        gate.loadFinished(commitCount: 25, now: start)
        gate.reset()
        XCTAssertTrue(gate.shouldRequestMore(visibleIndex: 24, commitCount: 25, hasMore: true, isLoading: false, now: start))
        // A page that grew needs no retry bookkeeping.
        gate.loadFinished(commitCount: 50, now: start)
        XCTAssertTrue(gate.shouldRequestMore(visibleIndex: 49, commitCount: 50, hasMore: true, isLoading: false, now: start))
    }

    // F7: keyboard mutations are disabled on multi-selection; copy is batch.
    func testKeyboardMutationDisabledDuringMultiSelection() {
        XCTAssertFalse(HistoryBatchCopy.allowsKeyboardAction(.reset, selectedCount: 3))
        XCTAssertFalse(HistoryBatchCopy.allowsKeyboardAction(.checkout, selectedCount: 2))
        XCTAssertFalse(HistoryBatchCopy.allowsKeyboardAction(.useCommitMessage, selectedCount: 2))
        XCTAssertTrue(HistoryBatchCopy.allowsKeyboardAction(.copyHash, selectedCount: 3))
        XCTAssertTrue(HistoryBatchCopy.allowsKeyboardAction(.copyMessage, selectedCount: 3))
        XCTAssertTrue(HistoryBatchCopy.allowsKeyboardAction(.reset, selectedCount: 1))
    }

    func testKeyboardCopyHashCopiesAllSelectedInOrder() {
        let commits = [commit("aaa", subject: "first"), commit("bbb", subject: "second"), commit("ccc", subject: "third")]
        XCTAssertEqual(HistoryBatchCopy.text(action: .copyHash, commits: commits), "aaa\nbbb\nccc")
        XCTAssertEqual(HistoryBatchCopy.text(action: .copyMessage, commits: commits), "first\nsecond\nthird")
        XCTAssertNil(HistoryBatchCopy.text(action: .reset, commits: commits))
    }

    // F8: context actions target the primary, not an arbitrary set element.
    func testContextActionTargetsPrimaryNotArbitrarySetElement() {
        XCTAssertEqual(HistoryContextTarget.resolve(selected: ["b.txt", "a.txt", "c.txt"], primary: "c.txt"), "c.txt")
        XCTAssertEqual(HistoryContextTarget.resolve(selected: ["b.txt", "a.txt"], primary: "gone.txt"), "a.txt")
        XCTAssertEqual(HistoryContextTarget.resolve(selected: [3, 1, 2], primary: nil), 1)
        XCTAssertNil(HistoryContextTarget.resolve(selected: Set<String>(), primary: "a.txt"))
    }

    // F9: operation() reports when it cannot start, so sheets can stay open.
    func testOperationReportsNotStartedWhenBusy() {
        let store = RepositoryStore(persistsSession: false, usesCheckedHistoryScope: true)
        defer { store.closeTransientSession() }
        store.isBusy = true
        XCTAssertFalse(store.operation("Checkout") { _ in })
    }

    // F12: a deleted auxiliary branch is dropped; an unloaded branch list
    // (empty) does not clear a restored value prematurely.
    func testDeletedAuxiliaryBranchIsCleared() {
        let branches = [GitBranch(name: "main", isCurrent: true, isRemote: false),
                        GitBranch(name: "origin/main", isCurrent: false, isRemote: true)]
        XCTAssertNil(HistoryAuxiliaryBranch.validated("refs/heads/gone", branches: branches))
        XCTAssertEqual(HistoryAuxiliaryBranch.validated("refs/heads/main", branches: branches), "refs/heads/main")
        XCTAssertEqual(HistoryAuxiliaryBranch.validated("refs/remotes/origin/main", branches: branches), "refs/remotes/origin/main")
        XCTAssertEqual(HistoryAuxiliaryBranch.validated("refs/heads/gone", branches: []), "refs/heads/gone")
        XCTAssertNil(HistoryAuxiliaryBranch.validated(nil, branches: branches))
    }

    func testHistoryScopeIgnoresDeletedAuxiliaryBranch() {
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true)
        defer { store.closeTransientSession() }
        store.branches = [GitBranch(name: "main", isCurrent: true, isRemote: false)]
        store.auxiliaryHistoryBranch = "refs/heads/gone"
        // No valid auxiliary branch: single-ref HEAD scope. refs must stay
        // nil — log() rejects a single ref and a ref set together.
        XCTAssertNil(store.currentHistoryScope.refs)
        XCTAssertEqual(store.currentHistoryScope.ref, "HEAD")
    }

    // F13: range files never pair with single-commit line stats.
    func testComparisonMetadataDoesNotMixRangeFilesWithSingleCommitStats() {
        XCTAssertFalse(LogMetadataPresentation.showsLineStats(comparisonTitle: "aaa → bbb", isStash: false))
        XCTAssertFalse(LogMetadataPresentation.showsLineStats(comparisonTitle: nil, isStash: true))
        XCTAssertTrue(LogMetadataPresentation.showsLineStats(comparisonTitle: nil, isStash: false))
    }

    // F14: resetting the file range on commit change leaves only the primary.
    func testFileRangeSelectionResetsWhenCommitChangesWithSamePrimaryPath() {
        var range = ListSelectionState<String>()
        let ordered = ["a.txt", "x.txt", "y.txt"]
        range.select(["a.txt", "x.txt", "y.txt"], orderedIDs: ordered, preferred: "x.txt")
        XCTAssertEqual(range.selected(primary: "x.txt", orderedIDs: ordered), ["a.txt", "x.txt", "y.txt"])
        range = .init()
        XCTAssertEqual(range.selected(primary: "x.txt", orderedIDs: ordered), ["x.txt"])
    }

    // F17: a non-empty different draft requires confirmation before reuse.
    func testUseCommitMessageDoesNotOverwriteDraftSilently() {
        XCTAssertEqual(CommitMessageReuse.decision(draft: "", message: "msg"), .apply)
        XCTAssertEqual(CommitMessageReuse.decision(draft: "msg", message: "msg"), .apply)
        XCTAssertEqual(CommitMessageReuse.decision(draft: "draft", message: "msg"), .confirmOverwrite)
        XCTAssertFalse(CommitMessageReuseRequest().handled)
    }

    // F18: reference filter covers stash/recyclable titles; copy never leaks
    // internal scope tokens.
    func testReferenceFilterAppliesToStashesAndRecyclable() {
        XCTAssertTrue(LogReferenceFilter.matches(title: "Recyclable commits", query: "recycl"))
        XCTAssertFalse(LogReferenceFilter.matches(title: "Recyclable commits", query: "main"))
        XCTAssertTrue(LogReferenceFilter.matches(title: "WIP on main", query: "wip"))
        XCTAssertTrue(LogReferenceFilter.matches(title: "HEAD", query: ""))
    }

    func testCopyRecyclableDoesNotLeakInternalToken() {
        let branches = [GitBranch(name: "main", isCurrent: true, isRemote: false)]
        let stashes = [GitStash(ref: "stash@{0}", subject: "wip subject", hash: "abc")]
        func name(_ reference: String) -> String {
            LogReferenceCopy.name(reference: reference, branches: branches,
                                  stashes: stashes, recyclableTitle: "Recyclable commits")
        }
        XCTAssertEqual(name(HistoryBranchScope.recyclable), "Recyclable commits")
        XCTAssertEqual(name("HEAD"), "HEAD")
        XCTAssertEqual(name("refs/heads/main"), "main")
        XCTAssertEqual(name("refs/tags/v1"), "v1")
        XCTAssertEqual(name("$stash:abc"), "wip subject")
    }

    // MARK: - Store integration

    private func makeRepository(_ root: URL, subjects: [String]) async throws -> GitRepository {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = GitRepository(url: root)
        for args in [["init", "-b", "main"], ["config", "user.name", "Test"],
                     ["config", "user.email", "fixture@example.invalid"], ["config", "commit.gpgsign", "false"],
                     ["config", "core.hooksPath", root.appendingPathComponent("no-hooks").path],
                     ["commit", "--allow-empty", "-m", subjects[0]]] {
            _ = try await GitProcess.run(at: root, arguments: args)
        }
        let tree = try await repo.workflowRead(["rev-parse", "HEAD^{tree}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        var parent = try await repo.workflowRevision("HEAD")
        for subject in subjects.dropFirst() {
            parent = try await repo.workflowRead(["commit-tree", tree, "-p", parent, "-m", subject])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await repo.workflowRead(["update-ref", "refs/heads/main", parent])
        return repo
    }

    private func makeLogStore(repo: GitRepository, root: URL) async throws -> RepositoryStore {
        let store = RepositoryStore(persistsSession: false, usesCheckedHistoryScope: true)
        store.repository = repo; store.repositoryURL = root; store.mode = "history"
        store.branches = try await repo.branches()
        store.checkedHistoryRefs = ["HEAD", HistoryBranchScope.allStashes]
        return store
    }

    // F3: refreshing keeps a deep selection (and its comparison partner).
    func testLogRefreshKeepsDeepSelection() async throws {
        let defaults = UserDefaults.standard
        let key = "preferences.historyPageSize"
        let previous = defaults.object(forKey: key)
        defaults.set(25, forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await makeRepository(root, subjects: (0..<60).map { "c\($0)" })
        let store = try await makeLogStore(repo: repo, root: root)
        defer { store.closeTransientSession() }
        await store.loadHistory(reset: true)
        await store.loadHistory(reset: false)
        XCTAssertEqual(store.commits.count, 50)
        let deep = store.commits[45].hash
        store.selectHistoryRows([store.commits[0].hash, deep])
        store.selectedCommit = deep
        await store.loadHistory(reset: true)
        XCTAssertEqual(store.selectedCommit, deep)
        XCTAssertTrue(store.commits.contains { $0.hash == deep })
        XCTAssertEqual(store.selectedHistoryIDs.count, 2)
    }

    // F10: searching keeps a still-matching selection, otherwise selects the
    // first result instead of leaving nothing selected.
    func testSearchKeepsSelectionWhenStillMatching() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let subjects = (0..<8).map { $0 == 3 ? "keepme" : "other-\($0)" }
        let repo = try await makeRepository(root, subjects: subjects)
        let store = try await makeLogStore(repo: repo, root: root)
        defer { store.closeTransientSession() }
        await store.loadHistory(reset: true)
        let keep = try XCTUnwrap(store.commits.first { $0.subject == "keepme" })
        store.selectedCommit = keep.hash

        store.historySearch = "keepme"
        store.scheduleSearch()
        XCTAssertEqual(store.selectedCommit, keep.hash, "Typing must not clear the selection")
        try await waitUntil { store.commits.map(\.subject) == ["keepme"] && !store.loadingHistory }
        XCTAssertEqual(store.selectedCommit, keep.hash)

        store.historySearch = "other"
        store.scheduleSearch()
        try await waitUntil { !store.commits.isEmpty && store.commits.allSatisfy { $0.subject.hasPrefix("other") } && !store.loadingHistory }
        XCTAssertEqual(store.selectedCommit, store.commits.first?.hash)
    }

    // F1/F5: selecting stash/tag/unchecked-branch rows navigates to the
    // commit and never changes the checked scope (or applies the stash).
    func testSelectingSidebarRowsNavigatesWithoutChangingScope() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await makeRepository(root, subjects: ["base", "tip"])
        let base = try await repo.workflowRead(["rev-parse", "HEAD~1"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let tip = try await repo.workflowRevision("HEAD")
        let tree = try await repo.workflowRead(["rev-parse", "HEAD^{tree}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let feature = try await repo.workflowRead(["commit-tree", tree, "-p", base, "-m", "feature"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await repo.workflowRead(["update-ref", "refs/heads/feature", feature])
        _ = try await repo.workflowRead(["update-ref", "refs/tags/v1", base])

        let store = try await makeLogStore(repo: repo, root: root)
        defer { store.closeTransientSession() }
        store.checkedHistoryRefs = ["refs/heads/main"]
        await store.loadHistory(reset: true)
        store.selectedCommit = tip
        let selection = LogBranchSelection()

        await selection.select(["refs/heads/feature"], in: store)?.value
        XCTAssertEqual(store.selectedCommit, feature)
        XCTAssertEqual(store.checkedHistoryRefs, ["refs/heads/main"])

        await selection.select(["refs/tags/v1"], in: store)?.value
        XCTAssertEqual(store.selectedCommit, base)

        await selection.select(["$stash:" + feature], in: store)?.value
        XCTAssertEqual(store.selectedCommit, feature)
        XCTAssertFalse(store.isBusy)
        XCTAssertEqual(store.checkedHistoryRefs, ["refs/heads/main"])
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }
}
