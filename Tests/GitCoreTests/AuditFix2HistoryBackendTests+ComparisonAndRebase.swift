import XCTest
@testable import GitCore

/// Comparison and rebase audit fixes.
extension AuditFix2HistoryBackendTests {
    // M8
    func testBetweenSameVirtualEndpointDiffIsEmpty() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await commit(repo, "a.txt", "a\n", "base")
        try "dirty\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        for endpoint in [HistoryEndpoint.index, .workingTree] {
            let diff = try await repo.diff(target: .between(from: endpoint, to: endpoint, path: "a.txt"))
            XCTAssertTrue(diff.isEmpty)
        }
    }

    // M9
    func testComparisonFilesWithNestedRepoAndRecreatedSymlink() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "target.txt")
        _ = try await commit(repo, "link", "", "base") // stages link; content write is a no-op for the symlink target check below
        let head = try await repo.workflowRevision("HEAD")
        let nested = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        _ = try await GitProcess.run(at: nested, arguments: ["init", "-b", "main"])
        _ = try await repo.workflowRead(["rm", "--cached", "--quiet", "link"])
        let files = try await repo.comparisonFiles(from: .commit(head), to: .workingTree)
        XCTAssertFalse(files.contains { $0.path.hasPrefix("nested") })
        XCTAssertFalse(files.contains { $0.path == "link" })
    }

    func testComparisonRenamePairingAmongEmptyFilesIsDeterministic() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await commit(repo, "a-empty", "", "base")
        _ = try await commit(repo, "b-empty", "", "second")
        let head = try await repo.workflowRevision("HEAD")
        try FileManager.default.removeItem(at: root.appendingPathComponent("a-empty"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("b-empty"))
        try "".write(to: root.appendingPathComponent("c-empty"), atomically: true, encoding: .utf8)
        try "".write(to: root.appendingPathComponent("d-empty"), atomically: true, encoding: .utf8)
        let files = try await repo.comparisonFiles(from: .commit(head), to: .workingTree)
        let renames = files.filter { $0.status.hasPrefix("R") }.sorted { $0.path < $1.path }
        XCTAssertEqual(renames.map(\.originalPath), ["a-empty", "b-empty"])
        XCTAssertEqual(renames.map(\.path), ["c-empty", "d-empty"])
    }

    // M10
    func testGraphCherryPickRejectsDirtyWorktreeAndRebaseRejectsBranchPlusSelected() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let base = try await commit(repo, "a.txt", "a\n", "base")
        let tip = try await commit(repo, "b.txt", "b\n", "tip")
        try "dirty\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        do {
            try await repo.executeHistoryGraphCommand(.cherryPick(commits: [tip], target: tip, expectedHead: tip))
            XCTFail()
        } catch {}
        do {
            try await repo.executeHistoryGraphCommand(.rebase(target: base, expectedHead: tip,
                branch: "refs/heads/main", expectedSource: tip, commits: [tip]))
            XCTFail()
        } catch {}
    }

    // M11 + M12 + L9
    func testValidateRebasePlanRejectsMultiLabelMergeAndHashReset() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let base = try await emptyCommit(repo, "base")
        let tip = try await emptyCommit(repo, "tip")
        for plan in ["label one\nlabel two\nmerge one two\npick \(tip)",
                     "reset \(base)\npick \(tip)",
                     "update-ref refs/heads/main\npick \(tip)"] {
            do { _ = try await repo.validateRebasePlan(base: base, plan: plan, allowExec: true); XCTFail(plan) } catch {}
        }
    }

    func testGeneratedPlanIgnoresInstructionFormatConfigAndExecSpacingPreserved() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let base = try await emptyCommit(repo, "base")
        let tip = try await emptyCommit(repo, "tip subject")
        _ = try await repo.workflowRead(["config", "rebase.instructionFormat", "%h CUSTOM %s"])
        _ = try await repo.workflowRead(["config", "rebase.autosquash", "true"])
        let plan = try await repo.generatedRebasePlan(onto: base)
        XCTAssertFalse(plan.todo.contains("CUSTOM"))
        XCTAssertTrue(plan.todo.contains(tip))
        let edited = "pick \(tip)\nexec /bin/echo \"a  b\" > spacing.txt\n"
        _ = try await repo.executeRebase(plan: plan, editedTodo: edited, messages: [:], allowExec: true)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("spacing.txt"), encoding: .utf8), "a  b\n")
    }

    func testRebasePlanIncludingRootCommit() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let rootCommit = try await emptyCommit(repo, "root subject")
        _ = try await emptyCommit(repo, "second")
        let plan = try await repo.generatedRebasePlan(onto: "")
        XCTAssertEqual(plan.base, "")
        XCTAssertTrue(plan.todo.contains(rootCommit))
        let lines = plan.todo.components(separatedBy: "\n")
        let rootLine = try XCTUnwrap(lines.firstIndex { $0.contains(rootCommit) })
        let edited = lines.map { $0.contains(rootCommit) ? $0.replacingOccurrences(of: "pick", with: "reword") : $0 }
            .joined(separator: "\n")
        _ = try await repo.executeRebase(plan: plan, editedTodo: edited, messages: [rootLine: "rewritten root"], allowExec: false)
        let subjects = try await repo.log().map(\.subject)
        XCTAssertEqual(subjects, ["second", "rewritten root"])
    }

    // H3
    func testConcurrentExecuteRebaseOnlyOneSucceeds() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let base = try await emptyCommit(repo, "base")
        _ = try await emptyCommit(repo, "tip")
        let plan = try await repo.generatedRebasePlan(onto: base)
        let results = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<2 {
                group.addTask { (try? await repo.executeRebase(plan: plan, editedTodo: plan.todo, messages: [:], allowExec: false)) != nil }
            }
            var collected: [Bool] = []
            for await value in group { collected.append(value) }
            return collected
        }
        XCTAssertEqual(results.filter { $0 }.count, 1)
    }

    // M13
    func testConvergingLaneSourceAndColorStableAndParentsDeduplicated() {
        func commit(_ hash: String, _ parents: [String]) -> GitCommit {
            GitCommit(hash: hash, parents: parents, author: "T", date: Date(), subject: hash, body: "", refs: [])
        }
        let graph = CommitGraph(commits: [commit("a", ["root", "root", "a"]), commit("b", ["root"]), commit("root", [])])
        // Below b's row the root lane is owned by b, the latest converging child.
        let below = graph.rows[2].segments.first { $0.lineageHash == "root" && $0.fromY == 0 }
        XCTAssertEqual(below?.sourceHash, "b")
        let rootColors = Set(graph.rows.flatMap(\.segments).filter { $0.lineageHash == "root" }.map(\.colorLane))
        XCTAssertEqual(rootColors.count, 1)
        XCTAssertEqual(graph.rows[0].segments.filter { $0.lineageHash == "root" && $0.fromY == 0.5 }.count, 1)
    }

    // M14
    func testCommitLineStatsRenameWithTabInFilename() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let weird = "1\t2\tfoo.txt"
        // Enough unchanged content for git's default rename similarity
        // threshold; a 3-line file with one line changed is below it and
        // legitimately reads as delete+add.
        let body = (0..<20).map { "line \($0) content here" }.joined(separator: "\n") + "\n"
        _ = try await commit(repo, weird, body, "base")
        try FileManager.default.moveItem(at: root.appendingPathComponent(weird),
                                         to: root.appendingPathComponent("renamed.txt"))
        try body.replacingOccurrences(of: "line 1 content", with: "line 1 changed")
            .write(to: root.appendingPathComponent("renamed.txt"), atomically: true, encoding: .utf8)
        _ = try await repo.workflowRead(["add", "-A"])
        try await repo.commit(message: "rename")
        _ = try await repo.workflowRead(["config", "diff.renames", "false"])
        let stats = try await repo.commitLineStats(hash: "HEAD")
        XCTAssertEqual(stats.additions, 1)
        XCTAssertEqual(stats.deletions, 1)
    }

    // M15
    func testComparisonRangeDeterministicAndOverlapLimits() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = try await emptyCommit(repo, "a")
        _ = try await repo.workflowRead(["checkout", "--orphan", "other"])
        _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", "b"])
        let b = try await repo.workflowRevision("HEAD")
        var ranges: [HistoryComparisonRange?] = []
        for _ in 0..<5 { ranges.append(try await repo.historyComparisonRange(ids: [a, b], orderedCommitIDs: [])) }
        XCTAssertTrue(ranges.allSatisfy { $0 == ranges[0] })
        do { _ = try await repo.historyOverlap(selected: a, candidates: Array(repeating: b, count: 81)); XCTFail() } catch {}
        let selfOverlap = try await repo.historyOverlap(selected: a, candidates: ["main"])
        XCTAssertTrue(selfOverlap.isEmpty)
    }

    // L2
    func testRemoteOnlyExcludesTaggedCommit() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let base = try await emptyCommit(repo, "base")
        _ = try await repo.workflowRead(["update-ref", "refs/remotes/origin/main", base])
        let remoteTip = try await emptyCommit(repo, "remote")
        _ = try await repo.workflowRead(["update-ref", "refs/remotes/origin/topic", remoteTip])
        _ = try await repo.workflowRead(["reset", "--hard", base])
        _ = try await repo.workflowRead(["tag", "rescued", remoteTip])
        let state = try await repo.historyReferenceState()
        let remoteOnly = try await repo.remoteOnlyCommitHashes(references: state)
        XCTAssertFalse(remoteOnly?.contains(remoteTip) == true)
    }

    // M17
    func testLossyEncodingFlag() {
        XCTAssertTrue(GitCommitFile(path: "bad\u{FFFD}name", status: "A").hasLossyEncoding)
        XCTAssertFalse(GitCommitFile(path: "fine.txt", status: "A").hasLossyEncoding)
    }
}
