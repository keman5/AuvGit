import XCTest
@testable import GitCore

final class FileComparisonTests: XCTestCase {
    func testStoredRevisionIdentityIgnoresDisplayAndChecksEachStorageField() {
        let bytes = Data("original".utf8)
        func revision(exists: Bool = true, data: Data? = nil, mode: String = "100644", oid: String = "blob") -> FileRevisionContent {
            FileRevisionContent(data: data ?? bytes, text: "different display", exists: exists,
                isBinary: false, unavailableReason: "display only", gitMode: mode, objectID: oid)
        }
        let stored = FileRevisionContent(data: bytes, text: "original", exists: true, isBinary: false,
            unavailableReason: nil, gitMode: "100644", objectID: "blob")
        XCTAssertTrue(stored.matchesStoredRevision(revision()))
        XCTAssertFalse(stored.matchesStoredRevision(revision(exists: false)))
        XCTAssertFalse(stored.matchesStoredRevision(revision(data: Data("changed".utf8))))
        XCTAssertFalse(stored.matchesStoredRevision(revision(mode: "100755")))
        XCTAssertFalse(stored.matchesStoredRevision(revision(oid: "other blob")))
        XCTAssertFalse(stored.matchesStoredRevision(nil))
    }

    private func fixture() async throws -> (URL, GitRepository) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "Test"], ["config", "user.email", "test@example.invalid"], ["config", "core.autocrlf", "false"]] {
            _ = try await GitProcess.run(at: url, arguments: args)
        }
        return (url, GitRepository(url: url))
    }
    func testThreeRevisionsSavingAndExternalChanges() async throws {
        let (url, repo) = try await fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let path = "[literal] name\n.txt", file = url.appendingPathComponent(path)
        try Data("head\n".utf8).write(to: file)
        try await repo.stage(paths: [path]); try await repo.commit(message: "Initial")
        try Data("index\n".utf8).write(to: file); try await repo.stage(paths: [path])
        try Data("disk\n".utf8).write(to: file)
        let snapshot = try await repo.fileComparison(path: path)
        XCTAssertEqual(snapshot.head.text, "head\n"); XCTAssertEqual(snapshot.index.text, "index\n"); XCTAssertEqual(snapshot.worktree.text, "disk\n")
        let saved = try await repo.saveWorktree(path: path, text: "saved", expected: snapshot.worktree)
        XCTAssertEqual(saved.text, "saved")
        let after = try await repo.fileComparison(path: path)
        XCTAssertEqual(after.index.text, "index\n")
        try Data("external".utf8).write(to: file)
        do { _ = try await repo.saveWorktree(path: path, text: "overwrite", expected: saved); XCTFail("Must detect external writes") } catch { }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "external")
    }
    func testExecutableOnlyChangeSurvivesDisplayAndTextFilters() async throws {
        let (root, repo) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitProcess.run(at: root, arguments: ["config", "core.filemode", "true"])
        let path = "script"
        let file = root.appendingPathComponent(path)
        try Data("unchanged\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try await repo.stage(paths: [path])
        try await repo.commit(message: "Initial")
        let before = try await repo.fileComparison(path: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)

        let workspace = try await repo.displayDiff(target: .worktree(path: path, untracked: false))
        let workspaceDiff = DiffParser.parse(workspace.text)
        let change = try XCTUnwrap(workspaceDiff.modeChanges.first)
        XCTAssertEqual(change.oldMode, "100644")
        XCTAssertEqual(change.newMode, "100755")
        XCTAssertTrue(workspaceDiff.hunks.isEmpty)
        XCTAssertEqual(DiffParser.parse(ComparisonRules(ignoreCase: true).filteringPatch(workspace.text)).modeChanges, [change])
        let after = try await repo.fileComparison(path: path)
        XCTAssertEqual(before.worktree.data, after.worktree.data)
        XCTAssertEqual(after.index.modeChange(to: after.worktree), change)

        try await repo.stage(paths: [path])
        let staged = try await repo.displayDiff(target: .staged(path: path))
        XCTAssertEqual(DiffParser.parse(staged.text).modeChanges, [change])
        let historical = try await repo.displayDiff(target: .between(from: .commit(try await repo.workflowRevision("HEAD")), to: .index, path: path))
        XCTAssertEqual(DiffParser.parse(historical.text).modeChanges, [change])
    }

    func testWorktreeWritesRequireReloadAfterAnExternalExecutableBitChange() async throws {
        let (root, repo) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "script"
        let file = root.appendingPathComponent(path)
        let original = Data("#!/bin/sh\n".utf8)
        try original.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try await repo.stage(paths: [path])
        try await repo.commit(message: "Initial")
        let expected = try await repo.fileComparison(path: path)
        let format = ComparisonTextFormat(encoding: .utf8BOM, lineEnding: .crlf)
        let draft = "#!/bin/sh\ntrue\n"

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        do {
            _ = try await repo.saveWorktree(path: path, text: draft, expected: expected.worktree)
            XCTFail("Saving should reject the outdated file mode")
        } catch is GitError {}
        XCTAssertEqual(try Data(contentsOf: file), original)

        try original.write(to: file)
        do {
            _ = try await repo.convertWorktree(path: path, text: draft, format: format, expected: expected.worktree)
            XCTFail("Converting should reject the outdated file mode")
        } catch is GitError {}
        XCTAssertEqual(try Data(contentsOf: file), original)

        try original.write(to: file)
        do {
            try await repo.markResolved(path: path, expected: expected.worktree)
            XCTFail("Staging should reject the outdated file mode")
        } catch is GitError {}
        let unchanged = try await repo.fileComparison(path: path)
        XCTAssertEqual(unchanged.index.gitMode, expected.index.gitMode)
        XCTAssertEqual(unchanged.worktree.gitMode, "100755")

        let saved = try await repo.saveWorktree(path: path, text: draft, expected: unchanged.worktree)
        XCTAssertEqual(saved.gitMode, "100755")
        XCTAssertEqual(saved.data, Data(draft.utf8))
    }

    func testUnbornDeletedBinarySymlinkAndEncoding() async throws {
        let (url, repo) = try await fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let file = url.appendingPathComponent("text")
        let bytes = Data([0xef, 0xbb, 0xbf]) + Data("one\r\ntwo\r\n".utf8)
        try bytes.write(to: file)
        let initial = try await repo.fileComparison(path: "text")
        XCTAssertFalse(initial.head.exists); XCTAssertFalse(initial.index.exists)
        XCTAssertEqual(initial.worktree.text, "one\ntwo\n")
        _ = try await repo.saveWorktree(path: "text", text: "three\nfour", expected: initial.worktree)
        XCTAssertEqual(try Data(contentsOf: file), Data([0xef, 0xbb, 0xbf]) + Data("three\r\nfour".utf8))
        try await repo.stage(paths: ["text"]); try await repo.commit(message: "Initial")
        try FileManager.default.removeItem(at: file)
        let deleted = try await repo.fileComparison(path: "text")
        XCTAssertTrue(deleted.head.exists); XCTAssertTrue(deleted.index.exists); XCTAssertFalse(deleted.worktree.exists)
        try Data([1, 0, 2]).write(to: url.appendingPathComponent("binary"))
        let binary = try await repo.fileComparison(path: "binary")
        XCTAssertTrue(binary.worktree.isBinary); XCTAssertFalse(binary.worktree.isEditable)
        try Data([0xff, 0xfe, 0x61]).write(to: url.appendingPathComponent("invalid"))
        let invalid = try await repo.fileComparison(path: "invalid")
        XCTAssertFalse(invalid.worktree.isEditable)
        try FileManager.default.createSymbolicLink(at: url.appendingPathComponent("link"), withDestinationURL: url.appendingPathComponent("binary"))
        let link = try await repo.fileComparison(path: "link")
        XCTAssertFalse(link.worktree.isEditable)
        try FileManager.default.createSymbolicLink(at: url.appendingPathComponent("parent"), withDestinationURL: url)
        do { _ = try await repo.fileComparison(path: "parent/binary"); XCTFail("Must reject symlink parents") } catch { }
        do { _ = try await repo.fileComparison(path: ".git/config"); XCTFail("Must reject git internals") } catch { }
    }
    func testRenameLargeFilePermissionsAndModePreservation() async throws {
        let (url, repo) = try await fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let old = url.appendingPathComponent("old"), renamed = url.appendingPathComponent("new")
        try Data("original\n".utf8).write(to: old)
        try await repo.stage(paths: ["old"]); try await repo.commit(message: "Initial")
        try FileManager.default.moveItem(at: old, to: renamed)
        try await repo.stage(paths: ["old", "new"])
        let snapshot = try await repo.fileComparison(path: "new")
        XCTAssertEqual(snapshot.head.text, "original\n")
        let staged = try await repo.comparisonPreview(target: .staged(path: "new"))
        let headStream = try await repo.streamingContent(path: "new", revision: .head)
        let indexStream = try await repo.streamingContent(path: "new", revision: .index)
        let headPage = try await headStream.page()
        let indexPage = try await indexStream.page()
        XCTAssertEqual(snapshot.head.data, staged.head.data)
        XCTAssertEqual(headPage.text, staged.head.text)
        XCTAssertEqual(indexPage.text, staged.worktree.text)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: renamed.path)
        let executable = try await repo.fileComparison(path: "new")
        _ = try await repo.saveWorktree(path: "new", text: "edited\n", expected: executable.worktree)
        let attributes = try FileManager.default.attributesOfItem(atPath: renamed.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: renamed.path)
        let readOnly = try await repo.fileComparison(path: "new")
        XCTAssertFalse(readOnly.worktree.isEditable)
        do { _ = try await repo.saveWorktree(path: "new", text: "fail", expected: readOnly.worktree); XCTFail("Must reject read-only files") } catch { }
        try Data(repeating: 65, count: 2 * 1024 * 1024 + 1).write(to: url.appendingPathComponent("large"))
        let large = try await repo.fileComparison(path: "large")
        XCTAssertFalse(large.worktree.isEditable); XCTAssertNotNil(large.worktree.unavailableReason)
    }
    func testMixedLineEndingsAreReadOnly() async throws {
        let (url, repo) = try await fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let file = url.appendingPathComponent("mixed")
        let bytes = Data("first\r\nsecond\nthird\r\n".utf8)
        try bytes.write(to: file)
        let snapshot = try await repo.fileComparison(path: "mixed")
        XCTAssertEqual(snapshot.worktree.text, "first\nsecond\nthird\n")
        XCTAssertFalse(snapshot.worktree.isEditable)
        XCTAssertEqual(snapshot.worktree.unavailableReason, "Files with mixed line endings are read-only.")
        do {
            _ = try await repo.saveWorktree(path: "mixed", text: "changed\n", expected: snapshot.worktree)
            XCTFail("Must preserve mixed endings by refusing text-editor saves")
        } catch { }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }
    func testConflictStagesAndExplicitResolution() async throws {
        let (url, repo) = try await fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let file = url.appendingPathComponent("conflict")
        try Data("base\n".utf8).write(to: file); try await repo.stage(paths: ["conflict"]); try await repo.commit(message: "Base")
        _ = try await GitProcess.run(at: url, arguments: ["checkout", "-b", "other"])
        try Data("theirs\n".utf8).write(to: file); try await repo.stage(paths: ["conflict"]); try await repo.commit(message: "Other")
        _ = try await GitProcess.run(at: url, arguments: ["checkout", "main"])
        try Data("ours\n".utf8).write(to: file); try await repo.stage(paths: ["conflict"]); try await repo.commit(message: "Main")
        _ = try await GitProcess.run(at: url, arguments: ["merge", "other"], allowedCodes: [1])
        let conflict = try await repo.fileComparison(path: "conflict")
        XCTAssertTrue(conflict.isConflict); XCTAssertEqual(conflict.base?.text, "base\n"); XCTAssertEqual(conflict.ours?.text, "ours\n"); XCTAssertEqual(conflict.theirs?.text, "theirs\n")
        do { try await repo.markResolved(path: "conflict", expected: conflict.worktree); XCTFail("Must reject markers") } catch { }
        let resolved = try await repo.saveWorktree(path: "conflict", text: "merged\n", expected: conflict.worktree)
        let beforeStage = try await repo.fileComparison(path: "conflict")
        XCTAssertTrue(beforeStage.isConflict)
        try await repo.markResolved(path: "conflict", expected: resolved)
        let afterStage = try await repo.fileComparison(path: "conflict")
        XCTAssertFalse(afterStage.isConflict); XCTAssertEqual(afterStage.index.text, "merged\n")
    }
}
