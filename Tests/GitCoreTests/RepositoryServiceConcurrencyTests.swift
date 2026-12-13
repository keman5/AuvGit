import XCTest
@testable import GitCore

/// Actor-reentrancy consistency after the GitRepository service split:
/// concurrent reads, writes and cache-identity switches must never observe
/// a torn cache state or a result mixed from two ref states.
final class RepositoryServiceConcurrencyTests: XCTestCase {
    private func fixture(_ root: URL) async throws -> GitRepository {
        let repo = try await GitRepository.initialize(at: root)
        for args in [["config", "user.name", "Fixture"], ["config", "user.email", "test@example.invalid"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await repo.workflowRead(args)
        }
        return repo
    }

    private static func commit(_ repo: GitRepository, root: URL, file: String, text: String, message: String) async throws {
        try text.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try await repo.stage(paths: [file])
        try await repo.commit(message: message)
    }

    func testConcurrentReadsAgreeWithSequentialBaselineAndCacheStaysCoherent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await fixture(root)
        try await Self.commit(repo, root: root, file: "a.txt", text: "a1\n", message: "a1")
        try await Self.commit(repo, root: root, file: "b.txt", text: "b1\n", message: "b1")
        try await Self.commit(repo, root: root, file: "a.txt", text: "a2\n", message: "a2")
        _ = try await repo.workflowRead(["update-ref", "refs/remotes/origin/main", "HEAD~1"])

        let baselineFile = try await repo.log(path: "a.txt").map(\.subject)
        let baselineAll = try await repo.log().map(\.subject)
        let commits = try await repo.log()
        let baselineUnpushed = try await repo.graphUnpushedCommitHashes(in: commits)
        let baselineBranches = try await repo.branches().map(\.name)
        let baselineStatus = try await repo.status().map(\.path)
        let hashes = commits.map(\.hash)
        let baselineSignatures = try await repo.historySignatureStatuses(hashes)

        // 8 concurrent readers, each walking every read path across all
        // service actors. (Readers run their calls sequentially to bound
        // simultaneous git processes: the subprocess drain grace is
        // load-sensitive on a busy machine, which is unrelated to the
        // actor-reentrancy consistency under test.)
        let results = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    func labeled<T>(_ name: String, _ body: () async throws -> T) async throws -> T {
                        do { return try await body() } catch { throw GitError("\(name): \(error)") }
                    }
                    let file = try await labeled("log(path)") { try await repo.log(path: "a.txt") }
                    let all = try await labeled("log") { try await repo.log() }
                    let unpushed = try await labeled("unpushed") { try await repo.graphUnpushedCommitHashes(in: commits) }
                    let branches = try await labeled("branches") { try await repo.branches() }
                    let status = try await labeled("status") { try await repo.status() }
                    let signatures = try await labeled("signatures") { try await repo.historySignatureStatuses(hashes) }
                    let projected = try await labeled("projected") { try await repo.projectedHistory(commits) }
                    return file.map(\.subject) == baselineFile && all.map(\.subject) == baselineAll
                        && unpushed == baselineUnpushed && branches.map(\.name) == baselineBranches
                        && status.map(\.path) == baselineStatus && signatures == baselineSignatures
                        && projected.map(\.hash) == hashes
                }
            }
            var collected: [Bool] = []
            for try await value in group { collected.append(value) }
            return collected
        }
        XCTAssertEqual(results.count, 8)
        XCTAssertTrue(results.allSatisfy { $0 }, "Concurrent reads diverged from the sequential baseline")

        // The cache snapshot is observed in one actor turn: LRU order and
        // stored entries must describe exactly the same key set, under the
        // identity the live refs currently produce.
        let snapshot = await repo.historyCacheSnapshot()
        XCTAssertEqual(Set(snapshot.fileHistoryKeys), Set(snapshot.fileHistoryCachedKeys))
        XCTAssertLessThanOrEqual(snapshot.fileHistoryKeys.count, 8)
        let liveIdentity = try await repo.historyReferenceState().identity
        XCTAssertEqual(snapshot.fileHistoryIdentity, liveIdentity)
        XCTAssertEqual(snapshot.publicationIdentity, liveIdentity)
        XCTAssertEqual(snapshot.projectionIdentity, liveIdentity)
    }

    func testIdentitySwitchingUnderConcurrentReadsYieldsOnlyCoherentStates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await fixture(root)
        try await Self.commit(repo, root: root, file: "a.txt", text: "a1\n", message: "a1")
        try await Self.commit(repo, root: root, file: "a.txt", text: "a2\n", message: "a2")
        let commits = try await repo.log()
        let head = try await repo.workflowRevision("HEAD")
        let parent = try await repo.workflowRevision("HEAD~1")
        _ = try await repo.workflowRead(["update-ref", "refs/remotes/origin/main", parent])
        let unpublished = try await repo.graphUnpushedCommitHashes(in: commits)
        XCTAssertEqual(unpublished, [head])
        _ = try await repo.workflowRead(["update-ref", "refs/remotes/origin/main", head])
        let published = try await repo.graphUnpushedCommitHashes(in: commits)
        XCTAssertTrue(published.isEmpty)
        let oldFileHistory = try await repo.log(path: "a.txt").map(\.subject)

        // Flip the publication boundary and add a commit while reads run.
        // Every observation must be one whole state or the other, never a
        // mixture, and no read may throw because refs moved mid-traversal.
        async let writer: Void = {
            for index in 0..<12 {
                _ = try await repo.workflowRead(["update-ref", "refs/remotes/origin/main",
                                                 index.isMultiple(of: 2) ? parent : head])
            }
        }()
        let observed = try await withThrowingTaskGroup(of: Set<String>.self) { group in
            for _ in 0..<12 {
                group.addTask { try await repo.graphUnpushedCommitHashes(in: commits) }
            }
            var collected: [Set<String>] = []
            for try await value in group { collected.append(value) }
            return collected
        }
        try await writer
        for value in observed {
            XCTAssertTrue(value == unpublished || value == published,
                          "Torn publication state observed: \(value)")
        }

        async let committer: Void = Self.commit(repo, root: root, file: "a.txt", text: "a3\n", message: "a3")
        let histories = try await withThrowingTaskGroup(of: [String].self) { group in
            for _ in 0..<12 {
                group.addTask { try await repo.log(path: "a.txt").map(\.subject) }
            }
            var collected: [[String]] = []
            for try await value in group { collected.append(value) }
            return collected
        }
        try await committer
        let newFileHistory = try await repo.log(path: "a.txt").map(\.subject)
        XCTAssertEqual(newFileHistory, ["a3"] + oldFileHistory)
        for value in histories {
            XCTAssertTrue(value == oldFileHistory || value == newFileHistory,
                          "Torn file history observed: \(value)")
        }

        // After settling, the cache identity matches the live refs exactly.
        _ = try await repo.log(path: "a.txt")
        let snapshot = await repo.historyCacheSnapshot()
        let liveIdentity = try await repo.historyReferenceState().identity
        XCTAssertEqual(snapshot.fileHistoryIdentity, liveIdentity)
        XCTAssertEqual(Set(snapshot.fileHistoryKeys), Set(snapshot.fileHistoryCachedKeys))
    }

    func testConcurrentWritesAndReadsSettleConsistently() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await fixture(root)
        try await Self.commit(repo, root: root, file: "a.txt", text: "a1\n", message: "base")

        // One serialized writer (as the app-layer write queue provides)
        // against parallel readers in other domains.
        async let writer: Void = {
            for index in 0..<8 {
                _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", "write \(index)"])
            }
        }()
        let readCounts = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    async let subjects = repo.log()
                    async let branches = repo.branches()
                    async let file = repo.log(path: "a.txt")
                    let (allCommits, _, fileCommits) = try await (subjects, branches, file)
                    let all = allCommits.map(\.subject)
                    let fileSubjects = fileCommits.map(\.subject)
                    // File history is untouched by empty commits; the full
                    // log is always a prefix-consistent chain ending at base.
                    guard fileSubjects == ["base"], all.last == "base" else { return -1 }
                    return all.count
                }
            }
            var collected: [Int] = []
            for try await value in group { collected.append(value) }
            return collected
        }
        try await writer
        XCTAssertTrue(readCounts.allSatisfy { (1...9).contains($0) },
                      "Reader observed an impossible history length: \(readCounts)")
        let settled = try await repo.log().map(\.subject)
        XCTAssertEqual(settled.count, 9)
        XCTAssertEqual(settled.first, "write 7")
        XCTAssertEqual(settled.last, "base")
    }

    func testOpenWorktreeIfAvailablePreservesFacadeIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await fixture(root)
        try await Self.commit(repo, root: root, file: "a.txt", text: "a1\n", message: "base")
        let own = try await repo.worktrees().first { !$0.isBare }
        let opened = await repo.openWorktreeIfAvailable(try XCTUnwrap(own))
        XCTAssertTrue(opened === repo, "Same-worktree open must return the facade itself")
    }
}
