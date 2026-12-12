import XCTest
@testable import GitCore

final class AuditFix2HistoryBackendTests: XCTestCase {
    private func fixture() async throws -> (URL, GitRepository) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("audit2-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "Tester"],
                     ["config", "user.email", "tester@example.invalid"], ["config", "commit.gpgsign", "false"]] {
            _ = try await GitProcess.run(at: root, arguments: args)
        }
        return (root, GitRepository(url: root))
    }
    private func commit(_ repo: GitRepository, _ path: String, _ content: String, _ message: String) async throws -> String {
        try content.write(to: repo.url.appendingPathComponent(path), atomically: true, encoding: .utf8)
        try await repo.stage(paths: [path]); try await repo.commit(message: message)
        return try await repo.workflowRevision("HEAD")
    }
    private func emptyCommit(_ repo: GitRepository, _ message: String) async throws -> String {
        _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", message])
        return try await repo.workflowRevision("HEAD")
    }

    // H1
    func testCommitFilesRejectsOptionLikeHash() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await commit(repo, "a.txt", "a\n", "one")
        let target = root.appendingPathComponent("pwned")
        for bad in ["--output=" + target.path, "--all", "HEAD~1..HEAD", "--index"] {
            do { _ = try await repo.commitFiles(hash: bad); XCTFail("accepted \(bad)") } catch {}
            do { _ = try await repo.commitLineStats(hash: bad); XCTFail("accepted \(bad)") } catch {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
    func testApplyStashRejectsNonStashRef() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let head = try await commit(repo, "a.txt", "a\n", "one")
        try "pending\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await repo.stash(message: "pending")
        for bad in ["--index", head, "main"] {
            do { try await repo.applyStash(ref: bad); XCTFail("accepted \(bad)") } catch {}
        }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "a\n")
    }

    // H2 + M3
    func testStashUnionPaginationDoesNotRetraverseAndGraphParentsAreTrimmed() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<5 { _ = try await emptyCommit(repo, "c\(i)") }
        try "untracked\n".write(to: root.appendingPathComponent("u.txt"), atomically: true, encoding: .utf8)
        _ = try await repo.workflowRead(["stash", "push", "--include-untracked", "-m", "pending"])
        let stash = try await repo.stashes()[0]
        let before = await repo.unionTraversalCount
        var rows: [GitCommit] = []
        for page in 0..<3 {
            rows += try await repo.log(limit: 2, skip: page * 2, refs: ["HEAD"], stashHashes: [stash.hash])
        }
        let after = await repo.unionTraversalCount
        XCTAssertEqual(after - before, 1)
        XCTAssertEqual(Set(rows.map(\.hash)).count, rows.count)
        let stashRow = try XCTUnwrap(rows.first { $0.hash == stash.hash })
        XCTAssertEqual(stashRow.parents.count, 3)
        XCTAssertEqual(stashRow.graphParents, [stashRow.parents[0]])
        XCTAssertFalse(CommitGraph(commits: rows).frontier.contains(stashRow.parents[1]))
        XCTAssertFalse(CommitGraph(commits: rows).frontier.contains(stashRow.parents[2]))
    }

    // H4 + M16 (blame)
    func testBlameParserAcceptsSha256HeaderAndDoesNotCarryAuthor() {
        let hash = String(repeating: "a", count: 64)
        let text = "\(hash) 1 1 1\nauthor Ann\nauthor-mail <ann@example.invalid>\nauthor-time 1700000000\nfilename f\n\tcode\n"
            + "garbage header\n\torphan\n"
        let lines = HistoryInspectionParser.blame(text)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].hash, hash)
        XCTAssertEqual(lines[0].author, "Ann")
        XCTAssertEqual(lines[0].line, 1)
    }
    func testReflogParserKeepsRowWithUnparseableDateAndNewlineAction() {
        let hash = String(repeating: "b", count: 40)
        let text = [hash, "HEAD@{not-a-date}", "Ann", "ann@example.invalid", "commit: one\ntwo"]
            .joined(separator: "\u{1F}") + "\0"
        let entries = HistoryInspectionParser.reflog(text)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].date, .distantPast)
        XCTAssertEqual(entries[0].action, "commit: one\ntwo")
    }

    // H5
    func testRecyclableExcludesStashIndexAndUntrackedParents() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await commit(repo, "a.txt", "a\n", "base")
        for name in ["older", "latest"] {
            try name.write(to: root.appendingPathComponent("u.txt"), atomically: true, encoding: .utf8)
            _ = try await repo.workflowRead(["stash", "push", "--include-untracked", "-m", name])
        }
        let recyclable = try await repo.recyclableCommitHashes()
        let rows = try await repo.log(refs: [], includeRecyclable: true)
        XCTAssertFalse(rows.contains { $0.subject.hasPrefix("index on ") || $0.subject.hasPrefix("untracked files on ") })
        for stash in try await repo.stashes() {
            let parents = try await repo.workflowRead(["show", "-s", "--format=%P", stash.hash])
                .split(separator: " ").map(String.init)
            for pseudo in parents.dropFirst() { XCTAssertFalse(recyclable.contains(pseudo)) }
            XCTAssertFalse(recyclable.contains(stash.hash))
        }
    }

    // H6 + L3
    func testLogRejectsCommitMessageContainingNUL() async throws {
        // git refuses the malformed object unless --literally is passed, and
        // its %B expansion then truncates the message at the NUL, so a real
        // log stream never shifts. The rejection guard therefore lives in
        // the parser and is exercised directly with a shifted stream: one
        // well-formed record whose body contains an extra NUL field.
        let hash = String(repeating: "a", count: 40)
        let fields = [hash, "", "T", "1700000000", "subject", "subject", "tail",
                      "", "t@example.invalid", "T", "t@example.invalid", "1700000000"]
        let shifted = Data((fields.joined(separator: "\0") + "\0").utf8)
        XCTAssertThrowsError(try GitRepository.parseHistoryLog(shifted))
        // The same record without the stray field parses normally.
        var wellFormed = fields; wellFormed.remove(at: 6)
        let rows = try GitRepository.parseHistoryLog(Data((wellFormed.joined(separator: "\0") + "\0").utf8))
        XCTAssertEqual(rows.map(\.hash), [hash])
        XCTAssertEqual(rows.first?.subject, "subject")

        // End to end, a literally-created NUL commit must not shift rows:
        // git truncates at the NUL and both commits keep their own fields.
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let base = try await commit(repo, "a.txt", "a\n", "base")
        let tree = try await repo.workflowRead(["show", "-s", "--format=%T", base])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var object = Data("tree \(tree)\nparent \(base)\nauthor T <t@example.invalid> 1700000000 +0000\ncommitter T <t@example.invalid> 1700000000 +0000\n\nsubject".utf8)
        object.append(0); object.append(Data("tail\n".utf8))
        let input = root.appendingPathComponent("object-input")
        try object.write(to: input)
        let nulHash = try await GitProcess.run(at: root, arguments: ["hash-object", "-t", "commit", "-w", "--literally", "--stdin"], inputFile: input)
            .text.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await repo.workflowRead(["update-ref", "refs/heads/nul", nulHash])
        let log = try await repo.log(ref: "refs/heads/nul")
        XCTAssertEqual(log.map(\.subject), ["subject", "base"])
        XCTAssertEqual(log.map(\.hash), [nulHash, base])
    }
    func testLogIgnoresShowSignatureConfigAndAppliesMailmap() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try "Mapped Name <mapped@example.invalid> Tester <tester@example.invalid>\n"
            .write(to: root.appendingPathComponent(".mailmap"), atomically: true, encoding: .utf8)
        _ = try await commit(repo, ".mailmap", try String(contentsOf: root.appendingPathComponent(".mailmap"), encoding: .utf8), "base")
        _ = try await repo.workflowRead(["config", "log.showSignature", "true"])
        let rows = try await repo.log()
        XCTAssertEqual(rows.first?.author, "Mapped Name")
        XCTAssertEqual(rows.first?.authorEmail, "mapped@example.invalid")
        XCTAssertGreaterThan(rows.first?.committedDate.timeIntervalSince1970 ?? 0, 0)
    }

    // M1 (grafts identity)
    func testHistoryIdentityIncludesGrafts() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await emptyCommit(repo, "base")
        let before = try await repo.historyReferenceState().identity
        let grafts = root.appendingPathComponent(".git/info/grafts")
        try "# grafts\n".write(to: grafts, atomically: true, encoding: .utf8)
        let after = try await repo.historyReferenceState().identity
        XCTAssertNotEqual(before, after)
    }

    // M2
    func testFileHistoryAuthorMatchesEmailAndAmbiguousQueriesThrow() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await commit(repo, "a.txt", "a\n", "one")
        let byEmail = try await repo.log(path: "a.txt", author: "tester@example")
        XCTAssertEqual(byEmail.count, 1)
        do { _ = try await repo.log(ref: "HEAD", refs: ["HEAD"]); XCTFail() } catch {}
        do { _ = try await repo.log(stashHashes: ["HEAD"], incomingOnly: true); XCTFail() } catch {}
        do { _ = try await repo.log(path: ".GIT/config"); XCTFail() } catch {}
    }

    // M4
    func testProjectedRefLabelAppearsOnce() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await emptyCommit(repo, "root")
        _ = try await repo.workflowRead(["checkout", "-b", "side"])
        let a = try await emptyCommit(repo, "a")
        _ = try await repo.workflowRead(["checkout", "main"])
        let b = try await emptyCommit(repo, "b")
        _ = try await repo.workflowRead(["merge", "--no-ff", "--no-edit", "side"])
        let visible = try await repo.log(refs: [a, b])
        let projected = try await repo.projectedHistory(visible)
        let labels = projected.flatMap(\.refs).filter { $0 == "refs/heads/main~" }
        XCTAssertEqual(labels.count, 1)
    }

    // M5
    func testSignatureStatusesSkipsMissingAndMalformed() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let head = try await emptyCommit(repo, "base")
        let missing = String(repeating: "0", count: 39) + "1"
        let statuses = try await repo.historySignatureStatuses([missing, "not-a-hash", head])
        XCTAssertEqual(statuses[head], "N")
        XCTAssertEqual(statuses[missing], "N")
        XCTAssertNil(statuses["not-a-hash"])
    }

    // M6 + L6
    func testBranchAndStashIDsAreStable() {
        let local = GitBranch(name: "origin/main", isCurrent: false, isRemote: false)
        let remote = GitBranch(name: "origin/main", isCurrent: false, isRemote: true)
        XCTAssertNotEqual(local.id, remote.id)
        let stash = GitStash(ref: "stash@{1}", subject: "x", hash: "abc")
        XCTAssertEqual(stash.id, "abc")
    }
    func testBranchesSurviveNewlineInWorktreePath() async throws {
        let (root, repo) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await emptyCommit(repo, "base")
        let worktree = root.deletingLastPathComponent().appendingPathComponent("wt\nline-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: worktree) }
        _ = try await repo.workflowRead(["worktree", "add", "-b", "topic", worktree.path])
        let branches = try await repo.branches()
        let topic = try XCTUnwrap(branches.first { $0.name == "topic" })
        XCTAssertTrue(topic.worktreePath?.contains("\n") == true)
        XCTAssertTrue(branches.contains { $0.name == "main" && $0.isCurrent })
    }

    // M7
    func testCanonicalTagBranchCollisionIsAmbiguous() {
        let branches = [GitBranch(name: "v1", isCurrent: false, isRemote: false)]
        XCTAssertNil(HistoryReference.canonical("v1", branches: branches, tags: ["v1"]))
        XCTAssertEqual(HistoryReference.canonical("v2", branches: branches, tags: ["v2"]), "refs/tags/v2")
    }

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
