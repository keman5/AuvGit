import XCTest
@testable import GitCore

/// Regression tests for workspace/commit audit #4 (findings H1-H4, M2-M5,
/// M8-M9, L1-L3, L7-L8 at the GitCore layer).
final class AuditFix4WorkspaceTests: XCTestCase {
    private func makeRepo() async throws -> (URL, GitRepository) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("audit4-" + UUID().uuidString)
        let repo = try await GitRepository.initialize(at: root)
        for (key, value) in [("user.name", "Audit"), ("user.email", "audit@example.invalid"),
                             ("commit.gpgsign", "false"), ("core.autocrlf", "false"),
                             ("core.hooksPath", root.appendingPathComponent("no-hooks").path)] {
            _ = try await repo.workflowRead(["config", key, value])
        }
        return (root, repo)
    }

    private func write(_ root: URL, _ path: String, _ value: String) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(value.utf8).write(to: file)
    }

    /// Creates a merge conflict on `path` and leaves the merge in progress.
    private func conflictedRepo(path: String = "conflict.txt",
                                base: Data = Data("base\n".utf8),
                                ours: Data = Data("ours\n".utf8),
                                theirs: Data? = Data("theirs\n".utf8)) async throws -> (URL, GitRepository) {
        let (root, repo) = try await makeRepo()
        try base.write(to: root.appendingPathComponent(path))
        try await repo.stage(paths: [path]); try await repo.commit(message: "Base")
        _ = try await repo.workflowRead(["switch", "-c", "incoming"])
        if let theirs { try theirs.write(to: root.appendingPathComponent(path)) }
        else { try FileManager.default.removeItem(at: root.appendingPathComponent(path)) }
        try await repo.stage(paths: [path]); try await repo.commit(message: "Theirs")
        _ = try await repo.workflowRead(["switch", "-"])
        try ours.write(to: root.appendingPathComponent(path))
        try await repo.stage(paths: [path]); try await repo.commit(message: "Ours")
        _ = try await GitProcess.run(at: root, arguments: ["merge", "incoming"], allowedCodes: [1])
        let status = try await repo.status()
        XCTAssertTrue(status.contains { $0.path == path && $0.isConflict }, "fixture must conflict: \(status)")
        return (root, repo)
    }

    // H1
    func testPermanentDeleteDirectoryRequiresExplicitOptIn() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "dir/inner.txt", "inner")
        try write(root, "file.txt", "file")
        let classified = try repo.workspaceDeleteTargets(paths: ["dir", "file.txt"])
        XCTAssertEqual(classified.directories, ["dir"])
        XCTAssertEqual(classified.files, ["file.txt"])
        XCTAssertThrowsError(try repo.permanentlyDeleteWorkspaceFile(path: "dir"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("dir/inner.txt").path))
        try repo.permanentlyDeleteWorkspaceFile(path: "dir", allowDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("dir").path))
    }

    func testTrashRestoreRecreatesMissingParentDirectory() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "a/b/file.txt", "content")
        let trashed = try repo.trashWorkspaceFile(path: "a/b/file.txt")
        defer { try? FileManager.default.removeItem(at: trashed.trashURL) }
        try FileManager.default.removeItem(at: root.appendingPathComponent("a"))
        try repo.restoreWorkspaceFile(trashed)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a/b/file.txt"), encoding: .utf8), "content")
    }

    // H2
    func testBatchResolvePreflightRejectsWholeBatchBeforeMutating() async throws {
        let (root, repo) = try await conflictedRepo(path: "text.txt")
        defer { try? FileManager.default.removeItem(at: root) }
        // Add a second, binary conflict on the same merge.
        try Data([0, 1, 2]).write(to: root.appendingPathComponent("binary.bin"))
        // Simulate the binary conflict stages directly in the index.
        let blob = try await GitProcess.run(at: root, arguments: ["hash-object", "-w", "binary.bin"]).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let indexInfo = "100644 \(blob) 1\tbinary.bin\n100644 \(blob) 2\tbinary.bin\n100644 \(blob) 3\tbinary.bin\n"
        let temp = root.appendingPathComponent("index-info")
        try Data(indexInfo.utf8).write(to: temp)
        _ = try await GitProcess.run(at: root, arguments: ["update-index", "--index-info"], inputFile: temp)
        let before = try String(contentsOf: root.appendingPathComponent("text.txt"), encoding: .utf8)
        do {
            try await repo.resolveConflicts(paths: ["text.txt", "binary.bin"], side: .oursThenTheirs)
            XCTFail("binary both-sides resolution must be rejected in preflight")
        } catch { }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("text.txt"), encoding: .utf8), before,
                       "text file must not be mutated when preflight fails")
        let status = try await repo.status()
        XCTAssertTrue(status.contains { $0.path == "text.txt" && $0.isConflict })
    }

    func testResolveMissingSideDeletesAndStages() async throws {
        let (root, repo) = try await conflictedRepo(theirs: nil)
        defer { try? FileManager.default.removeItem(at: root) }
        try await repo.resolveConflicts(paths: ["conflict.txt"], side: .theirs)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("conflict.txt").path))
        let status = try await repo.status()
        XCTAssertFalse(status.contains(where: \.isConflict))
        XCTAssertTrue(status.contains { $0.path == "conflict.txt" && $0.isStaged })
    }

    // H3
    func testCommitRejectedDuringRebaseCherryPickRevert() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "file.txt", "base")
        try await repo.stage(paths: ["file.txt"]); try await repo.commit(message: "Base")
        let head = try await repo.workflowRevision("HEAD")
        try write(root, "file.txt", "changed")
        try await repo.stage(paths: ["file.txt"])
        for (marker, expected) in [("CHERRY_PICK_HEAD", RepositoryOperationState.cherryPick),
                                   ("REVERT_HEAD", .revert),
                                   ("sequencer", .cherryPick)] {
            let markerURL = root.appendingPathComponent(".git/" + marker)
            try Data(head.utf8).write(to: markerURL)
            let state = try await repo.operationState()
            XCTAssertEqual(state, expected, marker)
            do {
                try await repo.commit(message: "Must not commit")
                XCTFail("commit during \(marker) must be rejected")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Continue"), error.localizedDescription)
            }
            let after = try await repo.workflowRevision("HEAD")
            XCTAssertEqual(after, head)
            try FileManager.default.removeItem(at: markerURL)
        }
        let rebaseDir = root.appendingPathComponent(".git/rebase-merge")
        try FileManager.default.createDirectory(at: rebaseDir, withIntermediateDirectories: true)
        let state = try await repo.operationState()
        XCTAssertEqual(state, .rebase)
        await audit4AssertThrows(try await repo.commit(message: "Must not commit"))
        try FileManager.default.removeItem(at: rebaseDir)
    }

    // H3 narrowing: an interactive rebase stopped at `edit` is finished by
    // amending HEAD and then Continue; only that amend is allowed through.
    func testAmendAllowedOnlyAtRebaseEditStop() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "file.txt", "base")
        try await repo.stage(paths: ["file.txt"]); try await repo.commit(message: "Base")
        let head = try await repo.workflowRevision("HEAD")
        try write(root, "file.txt", "changed")
        try await repo.stage(paths: ["file.txt"])
        let rebaseDir = root.appendingPathComponent(".git/rebase-merge")
        try FileManager.default.createDirectory(at: rebaseDir, withIntermediateDirectories: true)
        // Conflict/break stop (no amend marker): amend stays rejected.
        let stoppedForEdit = try await repo.rebaseStoppedForEdit()
        XCTAssertFalse(stoppedForEdit)
        await audit4AssertThrows(try await repo.commit(message: "Amend conflict stop", amend: true))
        // Edit stop: ordinary commit still rejected, amend goes through.
        try Data(head.utf8).write(to: rebaseDir.appendingPathComponent("amend"))
        let editStop = try await repo.rebaseStoppedForEdit()
        XCTAssertTrue(editStop)
        await audit4AssertThrows(try await repo.commit(message: "Ordinary commit at edit stop"))
        try await repo.commit(message: "Edited at rebase stop", amend: true)
        let subject = try await repo.workflowRead(["show", "-s", "--format=%s", "HEAD"])
        XCTAssertEqual(subject.trimmingCharacters(in: .newlines), "Edited at rebase stop")
        let content = try await repo.workflowRead(["show", "HEAD:file.txt"])
        XCTAssertEqual(content, "changed")
        try FileManager.default.removeItem(at: rebaseDir)
    }

    func testAmendRejectedDuringMergeButMergeCommitAllowed() async throws {
        let (root, repo) = try await conflictedRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try await repo.resolveConflicts(paths: ["conflict.txt"], side: .ours)
        let head = try await repo.workflowRevision("HEAD")
        await audit4AssertThrows(try await repo.commit(message: "Amend merge", amend: true))
        let afterAmend = try await repo.workflowRevision("HEAD")
        XCTAssertEqual(afterAmend, head)
        try await repo.commit(message: "Merge incoming")
        let parents = try await repo.workflowRead(["rev-list", "--parents", "-n", "1", "HEAD"])
        XCTAssertEqual(parents.split(separator: " ").count, 3, "merge commit keeps both parents")
    }

    // M2
    func testDiscardAbortsWhenWorktreeChangedAfterConfirmationFingerprint() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "file.txt", "base")
        try await repo.stage(paths: ["file.txt"]); try await repo.commit(message: "Base")
        try write(root, "file.txt", "confirmed change")
        let fingerprint = try repo.workspaceTargetFingerprint(paths: ["file.txt"])
        try write(root, "file.txt", "external edit after confirmation, longer")
        do {
            try await repo.discardWorkspace(paths: ["file.txt"], expectedFingerprint: fingerprint)
            XCTFail("changed target must abort the discard")
        } catch { }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("file.txt"), encoding: .utf8),
                       "external edit after confirmation, longer")
    }

    func testDeleteAbortsOnChangedTarget() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "file.txt", "confirmed")
        let fingerprint = try repo.workspaceTargetFingerprint(paths: ["file.txt"])
        try write(root, "file.txt", "changed after confirmation")
        XCTAssertThrowsError(try repo.verifyWorkspaceTargets(paths: ["file.txt"], fingerprint: fingerprint))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("file.txt").path))
    }

    // M4 + M9
    func testDiscardOrdinaryFilesSucceedsWhileConflictDiscardRejectedDuringMerge() async throws {
        let (root, repo) = try await conflictedRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "normal.txt", "base")
        try await repo.stage(paths: ["normal.txt"])
        try write(root, "normal.txt", "worktree change")
        do {
            try await repo.discardWorkspace(paths: ["conflict.txt", "normal.txt"])
            XCTFail("conflict discard during merge must be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Completed"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("conflict.txt"), error.localizedDescription)
        }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("normal.txt"), encoding: .utf8), "base",
                       "ordinary file discarded despite conflict rejection")
        let status = try await repo.status()
        XCTAssertTrue(status.contains { $0.path == "conflict.txt" && $0.isConflict })
    }

    func testIgnoreBatchPreflightWritesNothingOnFailure() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "present.txt", "x")
        XCTAssertThrowsError(try repo.ignoreWorkspacePaths(["present.txt", "missing.txt"]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".gitignore").path),
                       "failed batch must not write .gitignore")
        try repo.ignoreWorkspacePaths(["present.txt"])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(".gitignore"), encoding: .utf8), "/present.txt\n")
    }

    // M5
    func testUnstageRejectsConflictedPaths() async throws {
        let (root, repo) = try await conflictedRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try await repo.workflowRead(["ls-files", "-u"])
        await audit4AssertThrows(try await repo.unstage(paths: ["conflict.txt"]))
        let after = try await repo.workflowRead(["ls-files", "-u"])
        XCTAssertEqual(after, before, "unmerged stages must survive a rejected unstage")
    }

    // M8
    func testDiscardUntrackedMovesFileOutOfWorkspace() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "tracked.txt", "base")
        try await repo.stage(paths: ["tracked.txt"]); try await repo.commit(message: "Base")
        try write(root, "untracked.txt", "keep me recoverable")
        try await repo.discardWorkspace(paths: ["untracked.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("untracked.txt").path))
        let status = try await repo.status()
        XCTAssertTrue(status.isEmpty)
    }

    // L1
    func testCaseOnlyRenameAndMissingParentDirectories() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "File.txt", "content")
        try repo.renameWorkspaceFile(path: "File.txt", destination: "file.txt")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("file.txt"), encoding: .utf8), "content")
        try repo.renameWorkspaceFile(path: "file.txt", destination: "new/deep/file.txt")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("new/deep/file.txt"), encoding: .utf8), "content")
    }

    func testSymlinkLeafRenameDoesNotFollowTarget() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "target.txt", "target")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"),
                                                   withDestinationURL: root.appendingPathComponent("target.txt"))
        try repo.renameWorkspaceFile(path: "link", destination: "renamed-link")
        let attrs = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("renamed-link").path)
        XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeSymbolicLink)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("target.txt"), encoding: .utf8), "target")
    }

    // L2
    func testPartialStageNewExecutableFilePreservesMode() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "base.txt", "base")
        try await repo.stage(paths: ["base.txt"]); try await repo.commit(message: "Base")
        try write(root, "script.sh", "#!/bin/sh\necho one\necho two\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: root.appendingPathComponent("script.sh").path)
        let partial = try await repo.partialStaging(path: "script.sh", unstage: false)
        XCTAssertNil(partial.unavailableReason)
        let selected = partial.hunks.flatMap(\.lines).filter { $0.text.hasPrefix("+") && $0.text != "+echo two" }
        try await repo.applyPartialStaging(partial, selectedLines: Set(selected.map(\.id)))
        let listing = try await repo.workflowRead(["ls-files", "--stage", "--", "script.sh"])
        XCTAssertTrue(listing.hasPrefix("100755 "), "new executable must keep its mode, got: \(listing)")
    }

    func testPartialUnstageRenameWithCarriageReturnInPath() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = (1...20).map { "line\($0)\n" }.joined()
        try write(root, "old.txt", base)
        try await repo.stage(paths: ["old.txt"]); try await repo.commit(message: "Base")
        let renamed = "new\rname.txt"
        try FileManager.default.moveItem(at: root.appendingPathComponent("old.txt"),
                                         to: root.appendingPathComponent(renamed))
        try write(root, renamed, base + "selected\n")
        try await repo.stage(paths: ["old.txt", renamed])
        let partial = try await repo.partialStaging(path: renamed, unstage: true)
        XCTAssertNil(partial.unavailableReason)
        let selected = try XCTUnwrap(partial.hunks.flatMap(\.lines).first { $0.text == "-selected" })
        try await repo.applyPartialStaging(partial, selectedLines: [selected.id])
        let state = try await repo.fileComparison(path: renamed)
        XCTAssertEqual(state.index.text, base)
    }

    // L3
    func testPrepareRenameIdentityRejectsSymlinkMode() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "target.txt", "target")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"),
                                                   withDestinationURL: root.appendingPathComponent("target.txt"))
        try await repo.stage(paths: ["target.txt", "link"]); try await repo.commit(message: "Base")
        try FileManager.default.removeItem(at: root.appendingPathComponent("link"))
        try write(root, "new.txt", "target")
        let snapshot = try await repo.fileComparison(path: "new.txt")
        await audit4AssertThrows(
            try await repo.prepareRenameIdentity(path: "new.txt", originalPath: "link", expected: snapshot))
        let listing = try await repo.workflowRead(["ls-files", "--stage", "--", "new.txt"])
        XCTAssertTrue(listing.isEmpty)
    }

    // L7
    func testIgnorePreservesGitignorePermissions() async throws {
        let (root, repo) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, ".gitignore", "# existing\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: root.appendingPathComponent(".gitignore").path)
        try write(root, "secret.txt", "x")
        try repo.ignoreWorkspacePaths(["secret.txt"])
        let attrs = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(".gitignore").path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertTrue(try String(contentsOf: root.appendingPathComponent(".gitignore"), encoding: .utf8).contains("/secret.txt"))
    }

    // L8
    func testManagedURLRejectsSymlinkedParentAfterSwap() async throws {
        let (root, repo) = try await makeRepo()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("audit4-outside-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        try write(outside, "victim.txt", "outside")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("escape"),
                                                   withDestinationURL: outside)
        XCTAssertThrowsError(try repo.permanentlyDeleteWorkspaceFile(path: "escape/victim.txt"))
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("victim.txt"), encoding: .utf8), "outside")
    }
}

func audit4AssertThrows<T>(_ expression: @autoclosure () async throws -> T,
                                 file: StaticString = #filePath, line: UInt = #line) async {
    do {
        _ = try await expression()
        XCTFail("Expected error", file: file, line: line)
    } catch { }
}
