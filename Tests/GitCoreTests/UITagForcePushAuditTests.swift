import XCTest
@testable import GitCore

/// Regression coverage for immutable confirmations used by tag UI routes.
final class UITagForcePushAuditTests: XCTestCase {
    private struct Fixture { let root: URL; let remote: URL; let local: GitRepository; let other: GitRepository; let base: String }
    private func git(_ repo: GitRepository, _ args: [String]) async throws -> String {
        try await repo.workflowRead(args).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func commit(_ repo: GitRepository, _ text: String) async throws -> String {
        try text.write(to: repo.url.appendingPathComponent("fixture.txt"), atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["fixture.txt"])
        try await repo.commit(message: text)
        return try await git(repo, ["rev-parse", "HEAD"])
    }
    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-UIRouteAudit-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let remote = root.appendingPathComponent("remote.git")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", "-b", "main", remote.path])
        let local = try await GitRepository.clone(source: remote.path, destination: root.appendingPathComponent("local"))
        for (key, value) in [("user.name", "UI Audit"), ("user.email", "ui-audit@example.invalid"), ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null")] {
            _ = try await git(local, ["config", key, value])
        }
        let base = try await commit(local, "base")
        _ = try await git(local, ["push", "-u", "origin", "main"])
        let other = try await GitRepository.clone(source: remote.path, destination: root.appendingPathComponent("other"))
        for (key, value) in [("user.name", "UI Audit"), ("user.email", "ui-audit@example.invalid"), ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null")] {
            _ = try await git(other, ["config", key, value])
        }
        return Fixture(root: root, remote: remote, local: local, other: other, base: base)
    }
    private func remoteTag(_ f: Fixture, remote: URL? = nil) async throws -> String {
        try await GitProcess.run(at: f.root, arguments: ["--git-dir=" + (remote ?? f.remote).path, "rev-parse", "--verify", "refs/tags/reviewed"]).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func assertRejected(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await operation(); XCTFail("Stale confirmation must be rejected", file: file, line: line) }
        catch {}
    }
    private func assertNoRemoteTag(_ f: Fixture, remote: URL? = nil) async throws {
        let result = try await GitProcess.run(at: f.root, arguments: ["--git-dir=" + (remote ?? f.remote).path, "show-ref", "--verify", "refs/tags/reviewed"], allowedCodes: [0, 128])
        XCTAssertNotEqual(result.code, 0)
    }
    func testTagPushRejectsChangedLocalObjectAfterPreview() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.local.createManagedTag(name: "reviewed", revision: f.base, message: "first annotation", signed: false)
        let preview = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: false)
        // Same commit, different annotated tag object must still invalidate approval.
        _ = try await git(f.local, ["tag", "-f", "-a", "-m", "replacement annotation", "reviewed", f.base])
        await assertRejected { _ = try await f.local.synchronizeTag(preview) }
        try await assertNoRemoteTag(f)
    }
    func testTagPushRejectsChangedRemoteURLAfterPreview() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.local.createManagedTag(name: "reviewed", revision: f.base, message: "", signed: false)
        let preview = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: false)
        let replacement = f.root.appendingPathComponent("replacement.git")
        _ = try await GitProcess.run(at: f.root, arguments: ["init", "--bare", replacement.path])
        _ = try await git(f.local, ["remote", "set-url", "--push", "origin", replacement.path])
        await assertRejected { _ = try await f.local.synchronizeTag(preview) }
        try await assertNoRemoteTag(f)
        try await assertNoRemoteTag(f, remote: replacement)
    }
    func testLocalTagDeleteRejectsReplacementObjectAfterConfirmation() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.local.createManagedTag(name: "reviewed", revision: f.base, message: "original annotation", signed: false)
        let captured = try await git(f.local, ["rev-parse", "refs/tags/reviewed"])
        _ = try await git(f.local, ["tag", "-f", "-a", "-m", "replacement annotation", "reviewed", f.base])
        let replacement = try await git(f.local, ["rev-parse", "refs/tags/reviewed"])
        XCTAssertNotEqual(captured, replacement)
        await assertRejected { try await f.local.deleteManagedTag(name: "reviewed", expectedObjectHash: captured) }
        let retained = try await git(f.local, ["rev-parse", "refs/tags/reviewed"])
        XCTAssertEqual(retained, replacement)
        try await f.local.deleteManagedTag(name: "reviewed", expectedObjectHash: replacement)
        let remaining = try await f.local.managedTags()
        XCTAssertFalse(remaining.contains { $0.name == "reviewed" })
    }
    func testTagDeleteRejectsNewRemoteObjectAfterPreview() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.local.createManagedTag(name: "reviewed", revision: f.base, message: "", signed: false)
        let push = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: false)
        _ = try await f.local.synchronizeTag(push)
        let preview = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: true)
        let changed = try await commit(f.other, "new-remote-tag")
        _ = try await git(f.other, ["tag", "reviewed", changed])
        _ = try await git(f.other, ["push", "--force", "origin", "refs/tags/reviewed"])
        await assertRejected { _ = try await f.local.synchronizeTag(preview) }
        let retained = try await remoteTag(f)
        XCTAssertEqual(retained, changed)
        // A fresh preview deletes the remote object even when local tag points elsewhere.
        let fresh = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: true)
        _ = try await f.local.synchronizeTag(fresh)
        try await assertNoRemoteTag(f)
    }
    func testTagDeletionRejectsChangedRemoteAndMultiplePushDestinations() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.local.createManagedTag(name: "reviewed", revision: f.base, message: "", signed: false)
        let push = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: false)
        _ = try await f.local.synchronizeTag(push)
        let deletion = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: true)
        let replacement = f.root.appendingPathComponent("replacement.git")
        _ = try await GitProcess.run(at: f.root, arguments: ["init", "--bare", replacement.path])
        _ = try await git(f.local, ["remote", "set-url", "origin", replacement.path])
        await assertRejected { _ = try await f.local.synchronizeTag(deletion) }
        let retained = try await remoteTag(f)
        XCTAssertEqual(retained, f.base)
        _ = try await git(f.local, ["remote", "set-url", "--add", "--push", "origin", f.remote.path])
        _ = try await git(f.local, ["remote", "set-url", "--add", "--push", "origin", replacement.path])
        await assertRejected { _ = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: false) }
    }
    func testFreshTagPushAndDeleteConfirmationsSucceedWithoutFollowingOtherTags() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.local.createManagedTag(name: "reviewed", revision: f.base, message: "annotation", signed: false)
        try await f.local.createManagedTag(name: "unreviewed", revision: f.base, message: "other annotation", signed: false)
        _ = try await git(f.local, ["config", "push.followTags", "true"])
        let preview = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: false)
        try await assertNoRemoteTag(f)
        _ = try await f.local.synchronizeTag(preview)
        let published = try await remoteTag(f)
        let local = try await git(f.local, ["rev-parse", "refs/tags/reviewed"])
        XCTAssertEqual(published, local)
        let others = try await git(f.local, ["ls-remote", "--refs", "origin", "refs/tags/unreviewed"])
        XCTAssertTrue(others.isEmpty)
        let deletion = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: true)
        _ = try await f.local.synchronizeTag(deletion)
        try await assertNoRemoteTag(f)
    }

    func testLegacyTagExecutionRequiresConfirmedPreview() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.local.createManagedTag(name: "reviewed", revision: f.base, message: "", signed: false)
        let push = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: false)
        _ = try await f.local.synchronizeTag(push)
        _ = try await f.local.synchronizeTag(name: "reviewed", remote: "origin", delete: true, preview: true)
        let replacement = try await commit(f.other, "replacement")
        _ = try await git(f.other, ["tag", "reviewed", replacement])
        _ = try await git(f.other, ["push", "--force", "origin", "refs/tags/reviewed"])
        do {
            _ = try await f.local.synchronizeTag(name: "reviewed", remote: "origin", delete: true, preview: false)
            XCTFail("The legacy API must not delete a replacement tag")
        } catch { XCTAssertTrue(error.localizedDescription.contains("confirmed preview")) }
        let retained = try await remoteTag(f)
        XCTAssertEqual(retained, replacement)
    }

    func testTagPushHonorsRemoteTransportAndRejectsChanges() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.local.createManagedTag(name: "reviewed", revision: f.base, message: "", signed: false)
        _ = try await git(f.local, ["config", "remote.origin.receivepack", "/usr/bin/false"])
        await assertRejected { _ = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: false) }
        try await assertNoRemoteTag(f)
        let receiver = f.root.appendingPathComponent("receive-pack")
        try "#!/bin/sh\nexec git-receive-pack \"$@\"\n".write(to: receiver, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: receiver.path)
        _ = try await git(f.local, ["config", "remote.origin.receivepack", receiver.path])
        let preview = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: false)
        _ = try await git(f.local, ["config", "remote.origin.proxy", "http://127.0.0.1:9876"])
        await assertRejected { _ = try await f.local.synchronizeTag(preview) }
        try await assertNoRemoteTag(f)
        _ = try await git(f.local, ["config", "--unset", "remote.origin.proxy"])
        _ = try await f.local.synchronizeTag(preview)
        let published = try await remoteTag(f)
        XCTAssertEqual(published, f.base)
    }

    func testTagConfirmationRejectsOtherRepositoryAndDeletedLocalTag() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.local.createManagedTag(name: "reviewed", revision: f.base, message: "", signed: false)
        let preview = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: false)
        try await f.other.createManagedTag(name: "reviewed", revision: f.base, message: "", signed: false)
        await assertRejected { _ = try await f.other.synchronizeTag(preview) }
        try await f.local.deleteManagedTag(name: "reviewed", expectedObjectHash: f.base)
        await assertRejected { _ = try await f.local.synchronizeTag(preview) }
        try await assertNoRemoteTag(f)
    }
    func testRemoteDeletionRequiresAnExistingRemoteTag() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.local.createManagedTag(name: "reviewed", revision: f.base, message: "", signed: false)
        await assertRejected { _ = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: true) }
        await assertRejected { try await f.local.deleteManagedTag(name: "reviewed", expectedObjectHash: "HEAD") }
        let retained = try await git(f.local, ["rev-parse", "refs/tags/reviewed"])
        XCTAssertEqual(retained, f.base)
    }

    func testRemoteDeletionBindsAnnotatedObjectInsteadOfPeeledCommit() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.local.createManagedTag(name: "reviewed", revision: f.base, message: "original", signed: false)
        let push = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: false)
        _ = try await f.local.synchronizeTag(push)
        let deletion = try await f.local.prepareTagSynchronization(name: "reviewed", remote: "origin", delete: true)
        try await f.other.createManagedTag(name: "reviewed", revision: f.base, message: "replacement", signed: false)
        _ = try await git(f.other, ["push", "--force", "origin", "refs/tags/reviewed"])
        let replacement = try await git(f.other, ["rev-parse", "refs/tags/reviewed"])
        await assertRejected { _ = try await f.local.synchronizeTag(deletion) }
        let retained = try await remoteTag(f)
        XCTAssertEqual(retained, replacement)
    }

    func testToolsForcePushRequiresGuardedConfirmationAfterTrackingRefresh() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await commit(f.local, "local-only")
        _ = try await commit(f.other, "remote-diverged")
        _ = try await git(f.other, ["push", "origin", "main"])
        _ = try await git(f.local, ["fetch", "origin"])
        let guardedPreview = try await f.local.prepareForcePush()
        let advanced = try await commit(f.other, "remote-advanced")
        _ = try await git(f.other, ["push", "origin", "main"])
        _ = try await git(f.local, ["fetch", "origin"])
        do {
            _ = try await f.local.forcePush(guardedPreview, progress: { _ in })
            XCTFail("Dedicated guarded force-push must reject old remote value")
        } catch { XCTAssertTrue(error.localizedDescription.contains("stale info")) }
        let retained = try await GitProcess.run(at: f.root, arguments: ["--git-dir=" + f.remote.path, "rev-parse", "refs/heads/main"]).text.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(retained, advanced)
        do {
            _ = try await f.local.advancedOperation(.forcePush, first: "", second: "")
            XCTFail("Tools cannot execute an unbound force push")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Preview the push again")) }
        let pushed = try await GitProcess.run(at: f.root, arguments: ["--git-dir=" + f.remote.path, "rev-parse", "refs/heads/main"]).text.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(pushed, advanced)
    }
}
