import XCTest
@testable import GitCore

final class RepositoryWorkflowCoverageTests: XCTestCase {
    private func repository(at root: URL) async throws -> GitRepository {
        let repo = try await GitRepository.initialize(at: root)
        for (key, value) in [
            ("user.name", "Workflow Coverage"),
            ("user.email", "workflow-coverage@example.test"),
            ("commit.gpgsign", "false"),
            ("core.hooksPath", "/dev/null"),
            ("protocol.file.allow", "always")
        ] {
            _ = try await repo.workflowRead(["config", "--local", key, value])
        }
        _ = try await repo.workflowRead(["branch", "-M", "main"])
        return repo
    }

    private func commit(_ repo: GitRepository, _ message: String, file: String? = nil, contents: String = "") async throws -> String {
        if let file {
            try contents.write(to: repo.url.appendingPathComponent(file), atomically: true, encoding: .utf8)
            try await repo.stage(paths: [file])
        }
        _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", message])
        return try await repo.workflowRevision("HEAD")
    }

    func testRepositoryToolsSubmoduleFlowAndLocalGitConfiguration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Workflow-Coverage-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await repository(at: root.appendingPathComponent("parent"))
        let base = try await commit(repo, "base")
        _ = try await repo.workflowRead(["branch", "develop"])

        let flow = try await repo.advancedOperation(.flowStart, first: "audit", second: "develop")
        XCTAssertTrue(flow.isEmpty || flow.contains("feature/audit"))
        let currentBranch = try await repo.currentBranch()
        let flowHead = try await repo.workflowRevision("HEAD")
        XCTAssertEqual(currentBranch, "feature/audit")
        XCTAssertEqual(flowHead, base)

        let child = try await repository(at: root.appendingPathComponent("child"))
        _ = try await commit(child, "child base", file: "child.txt", contents: "child\n")
        _ = try await repo.advancedOperation(.submoduleAdd, first: child.url.path, second: "modules/child")
        let status = try await repo.advancedOperation(.submodules, first: "", second: "")
        XCTAssertTrue(status.contains("modules/child"))
        _ = try await repo.advancedOperation(.submoduleUpdate, first: "", second: "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("parent/modules/child/child.txt").path))

        _ = try await repo.advancedOperation(.commitTemplate, first: ".gitmessage", second: "")
        _ = try await repo.advancedOperation(.signingKey, first: "coverage-test-key", second: "")
        _ = try await repo.advancedOperation(.signingEnable, first: "true", second: "")
        let template = try await repo.workflowRead(["config", "--local", "--get", "commit.template"])
        let signingKey = try await repo.workflowRead(["config", "--local", "--get", "user.signingkey"])
        let signingEnabled = try await repo.workflowRead(["config", "--local", "--get", "commit.gpgsign"])
        XCTAssertEqual(template.trimmingCharacters(in: .whitespacesAndNewlines), ".gitmessage")
        XCTAssertEqual(signingKey.trimmingCharacters(in: .whitespacesAndNewlines), "coverage-test-key")
        XCTAssertEqual(signingEnabled.trimmingCharacters(in: .whitespacesAndNewlines), "true")
        _ = try await repo.advancedOperation(.signingEnable, first: "false", second: "")
        let signingDisabled = try await repo.workflowRead(["config", "--local", "--get", "commit.gpgsign"])
        XCTAssertEqual(signingDisabled.trimmingCharacters(in: .whitespacesAndNewlines), "false")

        let lfsProbe = try await GitProcess.run(at: repo.url, arguments: ["lfs", "version"], allowedCodes: [0, 1, 127])
        if lfsProbe.code == 0 {
            _ = try await repo.advancedOperation(.lfsStatus, first: "", second: "")
            _ = try await repo.advancedOperation(.lfsInstall, first: "", second: "")
            _ = try await repo.advancedOperation(.lfsTrack, first: "*.bin", second: "")
            let attributes = try String(contentsOf: repo.url.appendingPathComponent(".gitattributes"), encoding: .utf8)
            XCTAssertTrue(attributes.contains("*.bin filter=lfs"))
        } else {
            let before = try await repo.status()
            for operation in [RepositoryWorkflow.lfsStatus, .lfsInstall, .lfsTrack] {
                do {
                    _ = try await repo.advancedOperation(operation, first: "*.bin", second: "")
                    XCTFail("Git LFS operation unexpectedly succeeded without git-lfs: \(operation)")
                } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
            }
            let after = try await repo.status()
            XCTAssertEqual(after, before, "Unavailable LFS commands must leave the repository unchanged")
        }
    }

    func testCherryPickContinueAndAbortThroughRepositoryToolsOperations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Cherry-Continue-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await conflictFixture(at: root)
        let main = try await repo.workflowRevision("main")
        let source = try await repo.workflowRevision("side")

        let abortStart = try await GitProcess.run(at: repo.url, arguments: ["cherry-pick", source], allowedCodes: [0, 1])
        XCTAssertNotEqual(abortStart.code, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".git/CHERRY_PICK_HEAD").path))
        _ = try await repo.advancedOperation(.cherryAbort, first: "", second: "")
        let afterAbort = try await repo.workflowRevision("HEAD")
        XCTAssertEqual(afterAbort, main)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".git/CHERRY_PICK_HEAD").path))

        let continueStart = try await GitProcess.run(at: repo.url, arguments: ["cherry-pick", source], allowedCodes: [0, 1])
        XCTAssertNotEqual(continueStart.code, 0)
        try "resolved cherry\n".write(to: root.appendingPathComponent("conflict.txt"), atomically: true, encoding: .utf8)
        _ = try await repo.workflowRead(["add", "--", "conflict.txt"])
        _ = try await repo.advancedOperation(.cherryContinue, first: "", second: "")
        let afterContinue = try await repo.workflowRevision("HEAD")
        XCTAssertNotEqual(afterContinue, main)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".git/CHERRY_PICK_HEAD").path))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("conflict.txt"), encoding: .utf8), "resolved cherry\n")
    }

    func testRevertContinueAndAbortThroughRepositoryToolsOperations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Revert-Continue-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await conflictFixture(at: root)
        let main = try await repo.workflowRevision("main")
        let source = try await repo.workflowRevision("side")

        let abortStart = try await GitProcess.run(at: repo.url, arguments: ["revert", "--no-edit", source], allowedCodes: [0, 1])
        XCTAssertNotEqual(abortStart.code, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".git/REVERT_HEAD").path))
        _ = try await repo.advancedOperation(.revertAbort, first: "", second: "")
        let afterAbort = try await repo.workflowRevision("HEAD")
        XCTAssertEqual(afterAbort, main)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".git/REVERT_HEAD").path))

        let continueStart = try await GitProcess.run(at: repo.url, arguments: ["revert", "--no-edit", source], allowedCodes: [0, 1])
        XCTAssertNotEqual(continueStart.code, 0)
        try "resolved revert\n".write(to: root.appendingPathComponent("conflict.txt"), atomically: true, encoding: .utf8)
        _ = try await repo.workflowRead(["add", "--", "conflict.txt"])
        _ = try await repo.advancedOperation(.revertContinue, first: "", second: "")
        let afterContinue = try await repo.workflowRevision("HEAD")
        XCTAssertNotEqual(afterContinue, main)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".git/REVERT_HEAD").path))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("conflict.txt"), encoding: .utf8), "resolved revert\n")
    }

    func testSignedCommitAndSignedTagWithTemporarySSHKey() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Signed-Operations-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await repository(at: root.appendingPathComponent("repo"))
        let key = root.appendingPathComponent("signing-key")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let keygen = Process()
        keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        keygen.arguments = ["-q", "-t", "ed25519", "-N", "", "-C", "workflow-coverage@example.test", "-f", key.path]
        let output = Pipe()
        keygen.standardOutput = output
        keygen.standardError = output
        try keygen.run()
        keygen.waitUntilExit()
        guard keygen.terminationStatus == 0 else {
            throw XCTSkip("ssh-keygen is unavailable for isolated signing verification")
        }
        let publicKey = try String(contentsOf: URL(fileURLWithPath: key.path + ".pub"), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace)
        XCTAssertGreaterThanOrEqual(publicKey.count, 2)
        let allowedSigners = root.appendingPathComponent("allowed_signers")
        try "workflow-coverage@example.test \(publicKey[0]) \(publicKey[1])\n".write(to: allowedSigners, atomically: true, encoding: .utf8)
        _ = try await repo.workflowRead(["config", "--local", "gpg.format", "ssh"])
        _ = try await repo.workflowRead(["config", "--local", "user.signingkey", key.path])
        _ = try await repo.workflowRead(["config", "--local", "gpg.ssh.allowedSignersFile", allowedSigners.path])
        _ = try await repo.advancedOperation(.signingEnable, first: "true", second: "")
        _ = try await commit(repo, "signed commit", file: "signed.txt", contents: "signed\n")
        _ = try await repo.workflowRead(["verify-commit", "HEAD"])
        try await repo.createManagedTag(name: "signed-v1", revision: "HEAD", message: "signed release", signed: true)
        _ = try await repo.workflowRead(["verify-tag", "signed-v1"])
        let tags = try await repo.managedTags()
        XCTAssertEqual(tags.first(where: { $0.name == "signed-v1" })?.message, "signed release")
    }

    func testRepositoryToolsRemoteTrackingTagAndStashRenameActions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Remote-Tools-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bare = root.appendingPathComponent("origin.git")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", bare.path])
        let repo = try await repository(at: root.appendingPathComponent("repo"))
        _ = try await commit(repo, "base", file: "tracked.txt", contents: "base\n")
        _ = try await repo.workflowRead(["remote", "add", "origin", bare.path])
        _ = try await repo.workflowRead(["push", "-u", "origin", "main"])
        _ = try await repo.workflowRead(["branch", "remote-topic"])
        _ = try await repo.workflowRead(["push", "origin", "remote-topic"])
        _ = try await repo.workflowRead(["fetch", "origin"])

        _ = try await repo.advancedOperation(.trackingBranch, first: "tracking-copy", second: "refs/remotes/origin/remote-topic")
        let currentBranch = try await repo.currentBranch()
        let trackedUpstream = try await repo.workflowRead(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"])
        XCTAssertEqual(currentBranch, "tracking-copy")
        XCTAssertEqual(trackedUpstream.trimmingCharacters(in: .whitespacesAndNewlines), "origin/remote-topic")
        _ = try await repo.advancedOperation(.upstream, first: "origin/main", second: "")
        let changedUpstream = try await repo.workflowRead(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"])
        XCTAssertEqual(changedUpstream.trimmingCharacters(in: .whitespacesAndNewlines), "origin/main")

        _ = try await repo.advancedOperation(.annotatedTag, first: "tools-v1", second: "tools annotation")
        let createdTags = try await repo.managedTags()
        XCTAssertEqual(createdTags.first(where: { $0.name == "tools-v1" })?.message, "tools annotation")
        _ = try await repo.advancedOperation(.tagDelete, first: "tools-v1", second: "")
        let deletedTags = try await repo.managedTags()
        XCTAssertFalse(deletedTags.contains { $0.name == "tools-v1" })

        try "stash change\n".write(to: repo.url.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        _ = try await repo.workflowRead(["stash", "push", "--message", "before tools rename"])
        _ = try await repo.advancedOperation(.stashRename, first: "stash@{0}", second: "renamed by tools")
        let stashes = try await repo.stashes()
        XCTAssertEqual(stashes.first?.subject, "renamed by tools")
    }

    func testRepositoryToolsMixedAndHardResetApplyExpectedGitSemantics() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Reset-Tools-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await repository(at: root)
        let base = try await commit(repo, "base", file: "tracked.txt", contents: "base\n")
        try "second\n".write(to: root.appendingPathComponent("second.txt"), atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["second.txt"])
        _ = try await repo.commit(message: "second")

        _ = try await repo.advancedOperation(.resetMixed, first: base, second: "")
        let mixedHead = try await repo.workflowRevision("HEAD")
        let mixedStatus = try await repo.status()
        XCTAssertEqual(mixedHead, base)
        XCTAssertTrue(mixedStatus.contains { $0.path == "second.txt" && $0.isUntracked })

        try await repo.stage(paths: ["second.txt"])
        _ = try await repo.commit(message: "second again")
        try "dirty after commit\n".write(to: root.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        _ = try await repo.advancedOperation(.resetHard, first: base, second: "")
        let hardHead = try await repo.workflowRevision("HEAD")
        let hardStatus = try await repo.status()
        XCTAssertEqual(hardHead, base)
        XCTAssertTrue(hardStatus.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("second.txt").path))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("tracked.txt"), encoding: .utf8), "base\n")
    }

    private func conflictFixture(at root: URL) async throws -> GitRepository {
        let repo = try await repository(at: root)
        _ = try await commit(repo, "base", file: "conflict.txt", contents: "base\n")
        _ = try await repo.workflowRead(["switch", "-c", "side"])
        _ = try await commit(repo, "side change", file: "conflict.txt", contents: "side\n")
        _ = try await repo.workflowRead(["switch", "main"])
        _ = try await commit(repo, "main change", file: "conflict.txt", contents: "main\n")
        return repo
    }
}
