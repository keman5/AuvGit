import XCTest
@testable import GitCore

final class GitRepositoryTests: XCTestCase {
    func testStageDirectoryReplacedBySymlinkOrFileWithoutFollowingTarget() async throws {
        for replacement in ["symlink", "broken-symlink", "file"] {
            for stageReplacement in [false, true] {
                let (url, repo) = try await fixture()
                defer { try? FileManager.default.removeItem(at: url) }
                let folder = url.appendingPathComponent("profiles")
                let destination = url.appendingPathComponent("new-profiles")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                try "old".write(to: folder.appendingPathComponent("theme.json"), atomically: true, encoding: .utf8)
                try "sibling".write(to: folder.appendingPathComponent("other.json"), atomically: true, encoding: .utf8)
                try "target".write(to: destination.appendingPathComponent("theme.json"), atomically: true, encoding: .utf8)
                try await repo.stage(paths: ["profiles"]); try await repo.commit(message: "Base")
                try FileManager.default.removeItem(at: folder)
                if replacement == "file" {
                    try "replacement".write(to: folder, atomically: true, encoding: .utf8)
                } else {
                    try FileManager.default.createSymbolicLink(atPath: folder.path,
                        withDestinationPath: replacement == "symlink" ? "new-profiles" : "missing-profiles")
                }
                let paths = stageReplacement ? ["profiles", "profiles/theme.json", "profiles/other.json"] : ["profiles/theme.json"]
                try await repo.stage(paths: paths)
                let staged = try await GitProcess.run(at: url, arguments: ["diff", "--cached", "--name-only", "-z"])
                let expected = stageReplacement ? ["profiles", "profiles/other.json", "profiles/theme.json"] : ["profiles/theme.json"]
                XCTAssertEqual(Set(staged.text.split(separator: "\0").map(String.init)), Set(expected))
                XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("theme.json"), encoding: .utf8), "target")
                if stageReplacement { try await repo.stage(paths: paths) }
            }
        }
    }

    func testCreateBranchAtCommitSwitchesWhenRequestedAndPreservesDraft() async throws {
        let (url, repo) = try await fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        try "base".write(to: url.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["file"]); try await repo.commit(message: "Base")
        try "draft".write(to: url.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try await repo.createBranch(name: "feature/new", startPoint: "HEAD", switchAfterCreation: true)
        let branch = try await repo.currentBranch()
        XCTAssertEqual(branch, "feature/new")
        XCTAssertEqual(try String(contentsOf: url.appendingPathComponent("file"), encoding: .utf8), "draft")
    }

    func testFirstPushUsesChosenRemoteBranchAndSetsUpstreamOnlyOnSuccess() async throws {
        let (url, repo) = try await fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let remote = url.appendingPathComponent("target.git")
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        _ = try await GitProcess.run(at: remote, arguments: ["init", "--bare"])
        _ = try await GitProcess.run(at: url, arguments: ["remote", "add", "chosen", remote.path])
        try "base".write(to: url.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["file"]); try await repo.commit(message: "Base")
        let pending = try await repo.firstPushRequest()
        let request = try XCTUnwrap(pending)
        XCTAssertEqual(request.branch, "main")
        XCTAssertEqual(request.remotes, ["chosen"])
        try await repo.pushFirstBranch(request, remote: "chosen", remoteBranch: "review/new")
        let branches = try await repo.branches()
        XCTAssertEqual(branches.first { $0.isCurrent }?.upstream, "chosen/review/new")
        let advertised = try await GitProcess.run(at: remote, arguments: ["--git-dir=" + remote.path, "rev-parse", "refs/heads/review/new"])
        XCTAssertEqual(advertised.text.trimmingCharacters(in: .newlines), request.commit)
        let next = try await repo.firstPushRequest()
        XCTAssertNil(next)
    }

    func testFirstPushRejectsChangedHeadWithoutCreatingRemoteBranch() async throws {
        let (url, repo) = try await fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await GitProcess.run(at: url, arguments: ["remote", "add", "origin", "/unused-remote"])
        try "base".write(to: url.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["file"]); try await repo.commit(message: "Base")
        let pending = try await repo.firstPushRequest()
        let request = try XCTUnwrap(pending)
        try await repo.createBranch(name: "different")
        do { try await repo.pushFirstBranch(request, remote: "origin", remoteBranch: "main"); XCTFail("Stale selection must not push") }
        catch { XCTAssertTrue(error.localizedDescription.contains("changed")) }
        let branches = try await repo.branches()
        XCTAssertNil(branches.first { $0.isCurrent }?.upstream)
    }

    func testCreateBranchSwitchRefusalRetainsBranchAndUncommittedChanges() async throws {
        let (url, repo) = try await fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let file = url.appendingPathComponent("file")
        try "base".write(to: file, atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["file"]); try await repo.commit(message: "Base")
        let base = try await repo.workflowRevision("HEAD")
        try "new".write(to: file, atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["file"]); try await repo.commit(message: "New")
        try "draft".write(to: file, atomically: true, encoding: .utf8)
        do { try await repo.createBranch(name: "created", startPoint: base, switchAfterCreation: true); XCTFail("Switch must refuse overwrite") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Branch created: created")) }
        let current = try await repo.currentBranch()
        let created = try await repo.workflowRevision("refs/heads/created")
        XCTAssertEqual(current, "main")
        XCTAssertEqual(created, base)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "draft")
    }

    func testRejectedFirstPushLeavesUpstreamUnsetAndMissingUpstreamOffersSelection() async throws {
        let (url, repo) = try await fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await GitProcess.run(at: url, arguments: ["remote", "add", "origin", url.appendingPathComponent("missing.git").path])
        try "base".write(to: url.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["file"]); try await repo.commit(message: "Base")
        let pending = try await repo.firstPushRequest()
        let request = try XCTUnwrap(pending)
        do { try await repo.pushFirstBranch(request, remote: "origin", remoteBranch: "new"); XCTFail("Unavailable remote must fail") } catch { }
        let branches = try await repo.branches()
        XCTAssertNil(branches.first { $0.isCurrent }?.upstream)
        _ = try await GitProcess.run(at: url, arguments: ["config", "branch.main.remote", "origin"])
        _ = try await GitProcess.run(at: url, arguments: ["config", "branch.main.merge", "refs/heads/deleted"])
        let missing = try await repo.firstPushRequest()
        XCTAssertNotNil(missing)
    }

    func testBranchTrackingMetadataAndConfigOnlyRefresh() async throws {
        let (url, repo) = try await fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await GitProcess.run(at: url, arguments: ["config", "commit.gpgsign", "false"])
        try "base\n".write(to: url.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["tracked.txt"]); try await repo.commit(message: "Initial")
        _ = try await GitProcess.run(at: url, arguments: ["remote", "add", "origin", "/unused-local-remote"])
        _ = try await GitProcess.run(at: url, arguments: ["update-ref", "refs/remotes/origin/main", "HEAD"])
        _ = try await GitProcess.run(at: url, arguments: ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"])
        let before = try await repo.changeState(files: [])
        try await repo.setUpstream(branch: "main", remoteBranch: "refs/remotes/origin/main")
        let tracked = try await repo.branches()
        XCTAssertEqual(tracked.first { !$0.isRemote }?.upstream, "origin/main")
        XCTAssertTrue(tracked.filter(\.isRemote).allSatisfy { $0.upstream == nil })
        XCTAssertFalse(tracked.contains { $0.name == "origin/HEAD" })
        let after = try await repo.changeState(files: [])
        XCTAssertNotEqual(before.history, after.history)
        try await repo.setUpstream(branch: "main", remoteBranch: nil)
        let untracked = try await repo.branches()
        XCTAssertNil(untracked.first { !$0.isRemote }?.upstream)
        let cleared = try await repo.changeState(files: [])
        XCTAssertEqual(before.history, cleared.history)
        let old = Data(#"{"name":"main","isCurrent":true,"isRemote":false}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(GitBranch.self, from: old).upstream)
        XCTAssertEqual(try JSONDecoder().decode(GitBranch.self, from: JSONEncoder().encode(tracked[0])), tracked[0])
    }

    func fixture() async throws -> (URL, GitRepository) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        _ = try await GitProcess.run(at: url, arguments: ["init", "-b", "main"])
        _ = try await GitProcess.run(at: url, arguments: ["config", "user.name", "Test"])
        _ = try await GitProcess.run(at: url, arguments: ["config", "user.email", "test@example.invalid"])
        return (url, try await GitRepository.open(url))
    }
}
