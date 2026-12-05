import XCTest
@testable import GitCore
@testable import AuvGit

final class RepositoryToolsConfirmationTests: XCTestCase {
    private func repository(at root: URL) async throws -> GitRepository {
        let repo = try await GitRepository.initialize(at: root)
        _ = try await repo.workflowRead(["config", "user.name", "Confirmation Coverage"])
        _ = try await repo.workflowRead(["config", "user.email", "confirmation-coverage@example.test"])
        _ = try await repo.workflowRead(["config", "commit.gpgsign", "false"])
        _ = try await repo.workflowRead(["branch", "-M", "main"])
        return repo
    }

    func testForcePushConfirmationPinsRemoteHashAcrossTrackingRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-ForcePush-Confirmation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = root.appendingPathComponent("remote.git")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", "-b", "main", remote.path])
        let local = try await repository(at: root.appendingPathComponent("local"))
        _ = try await local.workflowRead(["remote", "add", "origin", remote.path])
        _ = try await local.workflowRead(["commit", "--allow-empty", "-m", "base"])
        _ = try await local.workflowRead(["push", "-u", "origin", "main"])
        let other = try await GitRepository.clone(source: remote.path, destination: root.appendingPathComponent("other"))
        for (key, value) in [("user.name", "Confirmation Coverage"), ("user.email", "confirmation@example.test"), ("commit.gpgsign", "false")] {
            _ = try await other.workflowRead(["config", key, value])
        }
        _ = try await local.workflowRead(["commit", "--allow-empty", "-m", "local"])
        _ = try await other.workflowRead(["commit", "--allow-empty", "-m", "remote"])
        _ = try await other.workflowRead(["push", "origin", "main"])
        _ = try await local.workflowRead(["fetch", "origin"])
        let captured = try await RepositoryToolsConfirmationRequest.capture(repository: local, operation: .forcePush, first: "", second: "")
        let preview = try XCTUnwrap(captured.forcePushPreview)
        _ = try await other.workflowRead(["commit", "--allow-empty", "-m", "advanced after confirmation"])
        _ = try await other.workflowRead(["push", "origin", "main"])
        _ = try await local.workflowRead(["fetch", "origin"])
        let advanced = try await other.workflowRevision("HEAD")
        XCTAssertNotEqual(preview.remoteCommit, advanced)
        do {
            try await captured.perform(on: local)
            XCTFail("Tools must reject remote advances even after tracking refs refresh")
        } catch { XCTAssertTrue(error.localizedDescription.contains("stale info")) }
        let retained = try await GitProcess.run(at: root, arguments: ["--git-dir=" + remote.path, "rev-parse", "refs/heads/main"]).text.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(retained, advanced)
        let refreshed = try await RepositoryToolsConfirmationRequest.capture(repository: local, operation: .forcePush, first: "", second: "")
        try await refreshed.perform(on: local)
        let pushed = try await GitProcess.run(at: root, arguments: ["--git-dir=" + remote.path, "rev-parse", "refs/heads/main"]).text.trimmingCharacters(in: .whitespacesAndNewlines)
        let localHead = try await local.workflowRevision("HEAD")
        XCTAssertEqual(pushed, localHead)
    }

    func testTagDeleteConfirmationRejectsReplacementObject() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Tag-Confirmation-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await repository(at: root)
        _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", "base"])
        try await repo.createManagedTag(name: "reviewed", revision: "HEAD", message: "original annotation", signed: false)
        let captured = try await RepositoryToolsConfirmationRequest.capture(repository: repo, operation: .tagDelete, first: "reviewed", second: "")
        let original = try XCTUnwrap(captured.tag)
        _ = try await repo.workflowRead(["tag", "-f", "-a", "reviewed", "-m", "replacement annotation"])
        let before = try await repo.managedTags()
        XCTAssertNotEqual(before.first?.objectHash, original.objectHash)
        XCTAssertEqual(before.first?.commitHash, original.commitHash)
        do {
            try await captured.perform(on: repo)
            XCTFail("Tools must preserve replacement tag objects, even on the same commit")
        } catch { XCTAssertTrue(error.localizedDescription.contains("local tag changed")) }
        let retained = try await repo.managedTags()
        XCTAssertEqual(retained.first?.objectHash, before.first?.objectHash)
        let refreshed = try await RepositoryToolsConfirmationRequest.capture(repository: repo, operation: .tagDelete, first: "reviewed", second: "")
        try await refreshed.perform(on: repo)
        let remaining = try await repo.managedTags()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testStashRenameConfirmationRejectsRenumberedObject() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Stash-Confirmation-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await repository(at: root)
        let file = root.appendingPathComponent("tracked.txt")
        try "base\n".write(to: file, atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["tracked.txt"])
        try await repo.commit(message: "base")
        try "first stash\n".write(to: file, atomically: true, encoding: .utf8)
        try await repo.stash(message: "selected stash")
        let captured = try await RepositoryToolsConfirmationRequest.capture(repository: repo, operation: .stashRename, first: "stash@{0}", second: "renamed")
        let selectedStash = try XCTUnwrap(captured.stash)

        try "second stash\n".write(to: file, atomically: true, encoding: .utf8)
        try await repo.stash(message: "newer stash")
        let beforeConfirm = try await repo.stashes()
        XCTAssertNotEqual(beforeConfirm.first?.hash, selectedStash.hash)
        do {
            try await captured.perform(on: repo)
            XCTFail("A stash confirmation must not rename a different object at the same index")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Stash selection changed"))
        }
        let afterConfirm = try await repo.stashes()
        XCTAssertEqual(afterConfirm, beforeConfirm)
        XCTAssertEqual(afterConfirm.first?.subject, "On main: newer stash")
        XCTAssertEqual(afterConfirm.last?.subject, "On main: selected stash")
    }

    func testResetConfirmationUsesCapturedCommitWhenTargetBranchMoves() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Reset-Confirmation-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await repository(at: root)
        _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", "base"])
        _ = try await repo.workflowRead(["branch", "target"])
        _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", "target one"])
        _ = try await repo.workflowRead(["switch", "main"])
        _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", "main one"])
        let captured = try await RepositoryToolsConfirmationRequest.capture(repository: repo, operation: .resetHard, first: "target", second: "")
        let capturedTarget = try XCTUnwrap(captured.resetContext?.targetCommit)

        _ = try await repo.workflowRead(["switch", "target"])
        _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", "target two"])
        _ = try await repo.workflowRead(["switch", "main"])
        let movedTarget = try await repo.workflowRevision("target")
        XCTAssertNotEqual(movedTarget, capturedTarget)
        let headBefore = try await repo.workflowRevision("HEAD")
        try await captured.perform(on: repo)
        let headAfter = try await repo.workflowRevision("HEAD")
        XCTAssertNotEqual(headBefore, capturedTarget)
        XCTAssertEqual(headAfter, capturedTarget, "Confirmation must reset to the captured object, not the moved branch")
    }
}
