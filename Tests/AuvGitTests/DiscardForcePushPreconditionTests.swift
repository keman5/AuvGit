import XCTest
@testable import AuvGit
@testable import GitCore

/// Phase 7a leftovers, logic layer only (no GUI): the discard confirmation
/// fingerprint re-check wired in `MainWindow+FileActions` as an
/// `OperationPipeline` precondition, and `ForcePushLeaseGuard` rejecting a
/// confirmed force-push preview whose cached pin moved after confirmation.
@MainActor
final class DiscardForcePushPreconditionTests: XCTestCase {
    private func makeRepository() async throws -> GitRepository {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for arguments in [["init", "-b", "main"],
                          ["config", "user.name", "Fixture"],
                          ["config", "user.email", "fixture@example.invalid"],
                          ["config", "commit.gpgsign", "false"],
                          ["config", "core.hooksPath", "/dev/null"]] {
            _ = try await GitProcess.run(at: root, arguments: arguments)
        }
        return GitRepository(url: root)
    }

    private func write(_ repository: GitRepository, _ name: String, _ text: String) throws {
        try text.write(to: repository.url.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func read(_ repository: GitRepository, _ name: String) throws -> String {
        try String(contentsOf: repository.url.appendingPathComponent(name), encoding: .utf8)
    }

    /// The exact intent shape `MainWindow+FileActions` builds for discard:
    /// fingerprint precondition, then the guarded discard as the body.
    private func discardIntent(targets: [String], fingerprint: String?) -> OperationIntent {
        OperationIntent(
            name: "Discard",
            refreshScope: .filesOnly(paths: targets),
            precondition: { repository in
                try repository.verifyWorkspaceTargets(paths: targets, fingerprint: fingerprint)
            }) { repository in
            try await repository.discardWorkspace(paths: targets, expectedFingerprint: fingerprint)
        }
    }

    func testDiscardPreconditionAbortsWhenFingerprintChangedAfterConfirmation() async throws {
        let repository = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: repository.url) }
        try write(repository, "file.txt", "base\n")
        try await repository.stage(paths: ["file.txt"])
        try await repository.commit(message: "Base")
        try write(repository, "file.txt", "confirmed change\n")
        // Fingerprint taken when the confirmation dialog is shown...
        let fingerprint = try repository.workspaceTargetFingerprint(paths: ["file.txt"])
        // ...then an external edit lands while the dialog is open.
        try write(repository, "file.txt", "external edit after confirmation, longer\n")

        let outcome = await OperationPipeline.execute(
            discardIntent(targets: ["file.txt"], fingerprint: fingerprint), on: repository)

        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.failureKind, .preconditionFailed)
        XCTAssertEqual(outcome.stage, .precondition)
        XCTAssertTrue(outcome.failure?.localizedDescription
            .contains("changed since this was confirmed") == true,
            outcome.failure?.localizedDescription ?? "no failure")
        // The body never ran: the external edit is not swept into the discard.
        XCTAssertEqual(try read(repository, "file.txt"), "external edit after confirmation, longer\n")
    }

    func testDiscardPreconditionAllowsUnchangedFingerprint() async throws {
        let repository = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: repository.url) }
        try write(repository, "file.txt", "base\n")
        try await repository.stage(paths: ["file.txt"])
        try await repository.commit(message: "Base")
        try write(repository, "file.txt", "confirmed change\n")
        let fingerprint = try repository.workspaceTargetFingerprint(paths: ["file.txt"])

        let outcome = await OperationPipeline.execute(
            discardIntent(targets: ["file.txt"], fingerprint: fingerprint), on: repository)

        XCTAssertTrue(outcome.succeeded, outcome.failure?.localizedDescription ?? "")
        XCTAssertNil(outcome.failureKind)
        XCTAssertEqual(try read(repository, "file.txt"), "base\n")
    }

    /// A repository whose cached force-push preview pins local HEAD against
    /// a tracking ref one commit ahead — no network involved.
    private func forcePushFixture() async throws -> (GitRepository, ForcePushPreview) {
        let repository = try await makeRepository()
        for arguments in [["commit", "--allow-empty", "-m", "local"],
                          ["commit", "--allow-empty", "-m", "remote"],
                          ["update-ref", "refs/remotes/origin/main", "HEAD"],
                          ["update-ref", "refs/heads/main", "HEAD~1"],
                          ["remote", "add", "origin", "https://example.invalid/fixture.git"],
                          ["config", "branch.main.remote", "origin"],
                          ["config", "branch.main.merge", "refs/heads/main"]] {
            _ = try await GitProcess.run(at: repository.url, arguments: arguments)
        }
        let preview = try await repository.cachedForcePushPreview()
        return (repository, try XCTUnwrap(preview, "cached preview must pin the lease"))
    }

    func testForcePushLeaseGuardPreconditionAllowsUnchangedPin() async throws {
        let (repository, preview) = try await forcePushFixture()
        defer { try? FileManager.default.removeItem(at: repository.url) }
        XCTAssertEqual(preview.remote, "origin")
        XCTAssertEqual(preview.remoteBranch, "refs/heads/main")
        try await ForcePushLeaseGuard.precondition(repository: repository, preview: preview)
    }

    func testForcePushLeaseGuardPreconditionRejectsChangedRemotePin() async throws {
        let (repository, preview) = try await forcePushFixture()
        defer { try? FileManager.default.removeItem(at: repository.url) }
        // The remote advances and the tracking cache learns about it after
        // the user confirmed the old pin.
        let tree = try await GitProcess.run(at: repository.url, arguments: ["rev-parse", "HEAD^{tree}"])
            .text.trimmingCharacters(in: .whitespacesAndNewlines)
        let advanced = try await GitProcess.run(at: repository.url, arguments: [
            "commit-tree", tree, "-p", "refs/remotes/origin/main", "-m", "advanced",
        ]).text.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await GitProcess.run(at: repository.url,
                                     arguments: ["update-ref", "refs/remotes/origin/main", advanced])
        let current = try await repository.cachedForcePushPreview()
        XCTAssertEqual(current?.remoteCommit, advanced)
        XCTAssertEqual(current?.localCommit, preview.localCommit)

        do {
            try await ForcePushLeaseGuard.precondition(repository: repository, preview: preview)
            XCTFail("a moved remote pin must abort before the push executes")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("changed after confirmation"),
                          error.localizedDescription)
        }
    }

    func testForcePushLeaseGuardPreconditionRejectsChangedLocalPin() async throws {
        let (repository, preview) = try await forcePushFixture()
        defer { try? FileManager.default.removeItem(at: repository.url) }
        // A new local commit after confirmation moves the local side of the pin.
        _ = try await GitProcess.run(at: repository.url,
                                     arguments: ["commit", "--allow-empty", "-m", "later local"])
        let current = try await repository.cachedForcePushPreview()
        XCTAssertNotEqual(current?.localCommit, preview.localCommit)
        XCTAssertEqual(current?.remoteCommit, preview.remoteCommit)

        do {
            try await ForcePushLeaseGuard.precondition(repository: repository, preview: preview)
            XCTFail("a moved local pin must abort before the push executes")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("changed after confirmation"),
                          error.localizedDescription)
        }
    }

    func testForcePushLeaseGuardVerifyRejectsSurvivingPinAndAllowsMovedPin() async throws {
        let (repository, preview) = try await forcePushFixture()
        defer { try? FileManager.default.removeItem(at: repository.url) }
        // The exact confirmed pin surviving execution means the push did
        // not take effect.
        do {
            try await ForcePushLeaseGuard.verify(repository: repository, preview: preview)
            XCTFail("a surviving pin must fail verification")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("changed after confirmation"),
                          error.localizedDescription)
        }
        // A successful push moves the tracking ref to the local commit; the
        // cached preview disappears and verification passes.
        _ = try await GitProcess.run(at: repository.url, arguments: [
            "update-ref", "refs/remotes/origin/main", preview.localCommit,
        ])
        let current = try await repository.cachedForcePushPreview()
        XCTAssertNil(current)
        try await ForcePushLeaseGuard.verify(repository: repository, preview: preview)
    }
}
