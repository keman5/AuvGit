import XCTest
@testable import AuvGit

/// Phase 4 RepositoryRuntime: coalesced reads execute once, writes
/// serialize with user-over-background priority, generation/snapshot
/// staleness, and the RefreshScope/operation-name change-set mapping.
@MainActor
final class RepositoryRuntimeTests: XCTestCase {
    private actor Counter {
        var value = 0
        func increment() -> Int { value += 1; return value }
    }

    private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("condition not met")
    }

    func testCoalescedReadExecutesOnceForConcurrentConsumers() async throws {
        let runtime = RepositoryRuntime()
        let counter = Counter()
        let gate = AsyncGate()
        let first = Task { try await runtime.coalescedRead(key: "status") { await gate.wait(); return await counter.increment() } }
        let second = Task { try await runtime.coalescedRead(key: "status") { await gate.wait(); return await counter.increment() } }
        try await waitUntil { await counter.value == 0 && runtime.pendingWriteCount == 0 }
        try await Task.sleep(nanoseconds: 50_000_000)
        await gate.open()
        let results = try await (first.value, second.value)
        XCTAssertEqual(results.0, 1)
        XCTAssertEqual(results.1, 1, "both consumers share the single execution")
        // Completed reads are not a cache: the next call re-executes.
        let fresh = try await runtime.coalescedRead(key: "status") { await counter.increment() }
        XCTAssertEqual(fresh, 2)
        // A different key is independent work.
        let other = try await runtime.coalescedRead(key: "refs") { await counter.increment() }
        XCTAssertEqual(other, 3)
    }

    func testWritesSerializeInOrderAndUserJumpsQueuedBackground() async throws {
        let runtime = RepositoryRuntime()
        var order: [String] = []
        let gate = AsyncGate()
        let first = Task { try await runtime.enqueueWrite(priority: .background) { await gate.wait(); order.append("first") } }
        try await waitUntil { runtime.isWriteRunning }
        let background = Task { try await runtime.enqueueWrite(priority: .background) { order.append("background") } }
        try await waitUntil { runtime.pendingWriteCount == 1 }
        let user = Task { try await runtime.enqueueWrite(priority: .user) { order.append("user") } }
        try await waitUntil { runtime.pendingWriteCount == 2 }
        await gate.open()
        _ = try await (first.value, background.value, user.value)
        XCTAssertEqual(order, ["first", "user", "background"],
                       "running write is not preempted; queued user write beats queued background")
        XCTAssertFalse(runtime.isWriteRunning)
        XCTAssertEqual(runtime.pendingWriteCount, 0)
    }

    func testCancelledQueuedWriteNeverRunsAndReleasesQueue() async throws {
        let runtime = RepositoryRuntime()
        var ran: [String] = []
        let gate = AsyncGate()
        let first = Task { try await runtime.enqueueWrite { await gate.wait(); ran.append("first") } }
        try await waitUntil { runtime.isWriteRunning }
        let queued = Task { try await runtime.enqueueWrite { ran.append("queued") } }
        try await waitUntil { runtime.pendingWriteCount == 1 }
        queued.cancel()
        await gate.open()
        try await first.value
        do { try await queued.value; XCTFail("cancelled waiter must throw") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(ran, ["first"])
        // Queue still usable afterwards.
        try await runtime.enqueueWrite { ran.append("after") }
        XCTAssertEqual(ran, ["first", "after"])
    }

    func testUserWriteNotifiesBackgroundHookOnlyWhenAsked() async throws {
        let runtime = RepositoryRuntime()
        var notifications = 0
        runtime.onUserWriteEnqueued = { notifications += 1 }
        try await runtime.enqueueWrite(priority: .background) {}
        XCTAssertEqual(notifications, 0)
        try await runtime.enqueueWrite(priority: .user, notifyBackground: false) {}
        XCTAssertEqual(notifications, 0, "files-only path already stopped background sync itself")
        try await runtime.enqueueWrite(priority: .user) {}
        XCTAssertEqual(notifications, 1)
    }

    func testGenerationSnapshotAndStaleness() {
        let runtime = RepositoryRuntime()
        let url = URL(fileURLWithPath: "/tmp/repo-a")
        runtime.bind(to: url)
        let token = runtime.captureToken()
        XCTAssertTrue(runtime.isCurrent(token))
        XCTAssertNil(runtime.snapshot)

        let snapshot = runtime.publishSnapshot(
            repositoryURL: url, branch: "main", headCommitID: "abc",
            fileCount: 3, stagedCount: 1, conflictCount: 0,
            branchCount: 2, stashCount: 1, commitCount: 10, changeSet: .full)
        XCTAssertEqual(snapshot.generation, runtime.generation)
        XCTAssertEqual(runtime.snapshot, snapshot)
        XCTAssertEqual(snapshot.branch, "main")
        XCTAssertEqual(snapshot.fileCount, 3)
        XCTAssertFalse(runtime.isCurrent(token), "publishing makes earlier tokens stale")

        let afterPublish = runtime.captureToken()
        runtime.noteWrite(changeSet: RefreshChangeSet(domains: [.files, .staging], paths: ["a.txt"]))
        XCTAssertFalse(runtime.isCurrent(afterPublish), "a write invalidates read tokens")
        XCTAssertEqual(runtime.lastChangeSet.paths, ["a.txt"])

        // Rebinding the same repository is a no-op; a different one resets.
        let generation = runtime.generation
        runtime.bind(to: url)
        XCTAssertEqual(runtime.generation, generation)
        runtime.bind(to: URL(fileURLWithPath: "/tmp/repo-b"))
        XCTAssertGreaterThan(runtime.generation, generation)
        XCTAssertNil(runtime.snapshot)
        XCTAssertFalse(runtime.isCurrent(generation: runtime.generation, repositoryURL: url))
        XCTAssertTrue(runtime.isCurrent(generation: runtime.generation,
                                        repositoryURL: URL(fileURLWithPath: "/tmp/repo-b")))
    }

    func testRegistryReturnsSameRuntimePerRepository() {
        let url = URL(fileURLWithPath: "/tmp/registry-repo-\(UUID().uuidString)")
        let first = RepositoryRuntimeRegistry.runtime(for: url)
        let second = RepositoryRuntimeRegistry.runtime(for: url)
        XCTAssertTrue(first === second)
        XCTAssertEqual(first.repositoryURL, url.standardizedFileURL)
    }

    func testChangeSetMapping() {
        XCTAssertEqual(RefreshChangeSet.from(scope: .none, operationName: "anything"), .none)
        let files = RefreshChangeSet.from(scope: .filesOnly(paths: ["a.txt"]), operationName: "暂存")
        XCTAssertEqual(files.domains, [.files, .staging])
        XCTAssertEqual(files.paths, ["a.txt"])

        let commit = RefreshChangeSet.from(scope: .full, operationName: "提交")
        XCTAssertEqual(commit.domains, [.files, .staging, .head, .history])
        let push = RefreshChangeSet.from(scope: .full, operationName: "Push")
        XCTAssertTrue(push.domains.contains(.refs) && push.domains.contains(.history))
        let branch = RefreshChangeSet.from(scope: .full, operationName: "切换分支")
        XCTAssertTrue(branch.domains.contains(.head) && branch.domains.contains(.refs))
        let tag = RefreshChangeSet.from(scope: .full, operationName: "Create Tag")
        XCTAssertEqual(tag.domains, [.refs, .history])
        let remote = RefreshChangeSet.from(scope: .full, operationName: "Remove Remote")
        XCTAssertEqual(remote.domains, [.refs])
        // Wide families and unknowns fall back to full.
        XCTAssertTrue(RefreshChangeSet.from(scope: .full, operationName: "Merge branch").isFull)
        XCTAssertTrue(RefreshChangeSet.from(scope: .full, operationName: "变基").isFull)
        XCTAssertTrue(RefreshChangeSet.from(scope: .full, operationName: "Something Else").isFull)

        let merged = files.union(commit)
        XCTAssertEqual(merged.domains, [.files, .staging, .head, .history])
        XCTAssertNil(merged.paths, "union with an all-paths set widens to all paths")
    }
}

/// One-shot async gate for holding work in flight.
private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
