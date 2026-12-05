import XCTest
@testable import GitCore

/// Exercises the actual Repository Tools dispatch routes against disposable repositories.
final class RepositoryWorkflowRouteAuditTests: XCTestCase {
    private func repository(at path: URL) async throws -> GitRepository {
        let repository = try await GitRepository.initialize(at: path)
        for (key, value) in [("user.name", "Route Audit"), ("user.email", "route-audit@example.test"),
                             ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null")] {
            _ = try await repository.workflowRead(["config", "--local", key, value])
        }
        _ = try await repository.workflowRead(["branch", "-M", "main"])
        return repository
    }

    private func commit(_ repository: GitRepository, file: String, text: String, message: String) async throws -> String {
        try text.write(to: repository.url.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try await repository.stage(paths: [file])
        try await repository.commit(message: message)
        return try await repository.workflowRevision("HEAD")
    }

    func testInspectionAndPushPreviewRoutesReadActualGitStateWithoutWriting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Read-Routes-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await repository(at: root.appendingPathComponent("repository"))
        let base = try await commit(repository, file: "tracked.txt", text: "base line\n", message: "route base")
        let remote = root.appendingPathComponent("remote.git")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", remote.path])
        _ = try await repository.workflowRead(["remote", "add", "origin", remote.path])
        _ = try await repository.workflowRead(["push", "-u", "origin", "main"])
        let tip = try await commit(repository, file: "tracked.txt", text: "changed line\n", message: "route tip")
        try await repository.createManagedTag(name: "route-v1", revision: tip, message: "route annotation", signed: false)
        let originalStatus = try await repository.status()

        let comparison = try await repository.advancedOperation(.compare, first: base, second: tip)
        XCTAssertTrue(comparison.contains("-base line"))
        XCTAssertTrue(comparison.contains("+changed line"))
        let blame = try await repository.advancedOperation(.blame, first: "tracked.txt", second: tip)
        XCTAssertTrue(blame.contains("Route Audit"))
        XCTAssertTrue(blame.contains("changed line"))
        let reflog = try await repository.advancedOperation(.reflog, first: "", second: "")
        XCTAssertTrue(reflog.contains("route tip"))
        let tags = try await repository.advancedOperation(.tags, first: "", second: "")
        XCTAssertTrue(tags.contains("route-v1"))
        XCTAssertTrue(tags.contains("route annotation"))
        let preview = try await repository.advancedOperation(.pushPreview, first: "", second: "")
        XCTAssertTrue(preview.contains("refs/heads/main"))

        let remoteHead = try await GitProcess.run(at: root, arguments: ["--git-dir=" + remote.path, "rev-parse", "refs/heads/main"])
        XCTAssertEqual(remoteHead.text.trimmingCharacters(in: .newlines), base, "Dry run must not publish the local tip")
        let afterHead = try await repository.workflowRevision("HEAD")
        let afterStatus = try await repository.status()
        XCTAssertEqual(afterHead, tip)
        XCTAssertEqual(afterStatus, originalStatus)
    }

    func testInteractiveRebaseRouteExecutesTheEditedPlan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Rebase-Route-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await repository(at: root)
        let base = try await commit(repository, file: "base.txt", text: "base\n", message: "base")
        let retained = try await commit(repository, file: "retained.txt", text: "keep\n", message: "keep this commit")
        let dropped = try await commit(repository, file: "dropped.txt", text: "drop\n", message: "drop this commit")
        let plan = "pick \(retained) keep this commit\ndrop \(dropped) drop this commit\n"
        _ = try await repository.advancedOperation(.interactiveRebase, first: base, second: plan)
        let history = try await repository.log()
        let status = try await repository.status()
        XCTAssertEqual(history.map(\.subject), ["keep this commit", "base"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("retained.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("dropped.txt").path))
        XCTAssertTrue(status.isEmpty)
    }

    func testFetchTagsRetrievesAnnotatedObjectAndLeavesLocalHeadUnchanged() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Fetch-Tags-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let publisher = try await repository(at: root.appendingPathComponent("publisher"))
        _ = try await commit(publisher, file: "published.txt", text: "published\n", message: "published")
        let remote = root.appendingPathComponent("remote.git")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", remote.path])
        _ = try await publisher.workflowRead(["remote", "add", "origin", remote.path])
        try await publisher.createManagedTag(name: "fetched-v1", revision: "HEAD", message: "fetched annotation", signed: false)
        _ = try await publisher.workflowRead(["push", "origin", "main", "refs/tags/fetched-v1"])
        let expectedTags = try await publisher.managedTags()
        let expected = try XCTUnwrap(expectedTags.first)

        let receiver = try await repository(at: root.appendingPathComponent("receiver"))
        let originalHead = try await commit(receiver, file: "local.txt", text: "local\n", message: "local")
        _ = try await receiver.workflowRead(["remote", "add", "origin", remote.path])
        _ = try await receiver.fetchTags(remote: "origin")
        let fetchedTags = try await receiver.managedTags()
        let fetched = try XCTUnwrap(fetchedTags.first { $0.name == "fetched-v1" })
        let afterHead = try await receiver.workflowRevision("HEAD")
        let status = try await receiver.status()
        XCTAssertEqual(fetched.objectHash, expected.objectHash)
        XCTAssertEqual(fetched.commitHash, expected.commitHash)
        XCTAssertEqual(fetched.message, "fetched annotation")
        XCTAssertEqual(afterHead, originalHead)
        XCTAssertTrue(status.isEmpty)
    }

    func testSubmoduleUpdateRouteRepopulatesADeinitializedWorktree() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Submodule-Route-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let child = try await repository(at: root.appendingPathComponent("child"))
        let childHead = try await commit(child, file: "child.txt", text: "child content\n", message: "child")
        let parent = try await repository(at: root.appendingPathComponent("parent"))
        _ = try await parent.workflowRead(["config", "--local", "protocol.file.allow", "always"])
        _ = try await commit(parent, file: "base.txt", text: "parent\n", message: "parent")
        _ = try await GitProcess.run(at: parent.url, arguments: ["-c", "protocol.file.allow=always", "submodule", "add", "--", child.url.path, "modules/child"])
        try await parent.commit(message: "add submodule")
        _ = try await parent.workflowRead(["submodule", "deinit", "--force", "--", "modules/child"])
        let childFile = parent.url.appendingPathComponent("modules/child/child.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: childFile.path))
        let before = try await parent.advancedOperation(.submodules, first: "", second: "")
        XCTAssertTrue(before.contains("-" + childHead))

        _ = try await parent.advancedOperation(.submoduleUpdate, first: "", second: "")
        let after = try await parent.advancedOperation(.submodules, first: "", second: "")
        let status = try await parent.status()
        XCTAssertTrue(after.contains(" " + childHead))
        XCTAssertEqual(try String(contentsOf: childFile, encoding: .utf8), "child content\n")
        XCTAssertTrue(status.isEmpty)
    }
}
