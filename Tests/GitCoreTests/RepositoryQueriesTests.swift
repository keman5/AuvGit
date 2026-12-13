import XCTest
@testable import GitCore

final class RepositoryQueriesTests: XCTestCase {
    private func makeRepository() async throws -> (GitRepository, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repo = try await GitRepository.initialize(at: root)
        for (key, value) in [("user.name", "Query Tester"), ("user.email", "query@example.invalid"),
                             ("commit.gpgsign", "false")] {
            _ = try await repo.workflowRead(["config", key, value])
        }
        return (repo, root)
    }

    private func commit(_ repo: GitRepository, _ message: String) async throws {
        _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", message])
    }

    func testRemoteNamesAndTagObjectTypes() async throws {
        let (repo, root) = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let emptyRemotes = try await repo.remoteNames()
        XCTAssertEqual(emptyRemotes, [])
        _ = try await repo.workflowRead(["remote", "add", "origin", "https://example.invalid/repo.git"])
        _ = try await repo.workflowRead(["remote", "add", "upstream", "https://example.invalid/other.git"])
        let remotes = try await repo.remoteNames()
        XCTAssertEqual(remotes, ["origin", "upstream"])

        try await commit(repo, "Base")
        _ = try await repo.workflowRead(["tag", "light"])
        _ = try await repo.workflowRead(["tag", "-a", "v1", "-m", "release"])
        try "blob\n".write(to: root.appendingPathComponent("blob.txt"), atomically: true, encoding: .utf8)
        let blob = try await repo.workflowRead(["hash-object", "-w", "--", "blob.txt"])
            .trimmingCharacters(in: .newlines)
        _ = try await repo.workflowRead(["tag", "blobtag", blob])
        let types = try await repo.tagObjectTypes()
        XCTAssertEqual(types, ["light": "commit", "v1": "tag", "blobtag": "blob"])
    }

    func testCommitMessagesAndUserIdentity() async throws {
        let (repo, root) = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        try await commit(repo, "First subject\n\nBody line")
        try await commit(repo, "Second subject")
        let head = try await repo.headCommitMessage()
        XCTAssertEqual(head, "Second subject\n\n")
        let first = try await repo.commitMessage(revision: "HEAD~1")
        XCTAssertEqual(first, "First subject\n\nBody line\n\n")
        let identity = try await repo.userIdentity()
        XCTAssertEqual(identity, RepositoryUserIdentity(name: "Query Tester", email: "query@example.invalid"))
        await XCTAssertThrowsErrorAsync(try await repo.commitMessage(revision: "--output=/tmp/pwned"))
        await XCTAssertThrowsErrorAsync(try await repo.commitMessage(revision: "no-such-revision"))
    }

    func testGitDirectoryAndGitPath() async throws {
        let (repo, root) = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        try await commit(repo, "Base")
        let directory = try await repo.gitDirectoryURL()
        XCTAssertEqual(directory.resolvingSymlinksInPath(),
                       root.appendingPathComponent(".git").resolvingSymlinksInPath())
        let marker = try await repo.gitPath("MERGE_HEAD")
        XCTAssertEqual(marker.lastPathComponent, "MERGE_HEAD")
        XCTAssertEqual(marker.deletingLastPathComponent().resolvingSymlinksInPath(),
                       directory.resolvingSymlinksInPath())
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let nested = try await repo.gitPath("rebase-merge")
        XCTAssertEqual(nested.lastPathComponent, "rebase-merge")
        for invalid in ["", "-x", "/etc/passwd", "../escape", "a/../../escape", "line\nbreak"] {
            await XCTAssertThrowsErrorAsync(try await repo.gitPath(invalid))
        }
    }

    func testUpstreamRefAndUnpushedCommits() async throws {
        let (repo, root) = try await makeRepository()
        let bare = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: bare) }
        try await commit(repo, "Base")
        let noUpstream = try await repo.upstreamRef()
        XCTAssertNil(noUpstream)

        _ = try await repo.workflowRead(["init", "--bare", bare.path])
        _ = try await repo.workflowRead(["remote", "add", "origin", bare.path])
        _ = try await repo.workflowRead(["branch", "-M", "main"])
        _ = try await repo.workflowRead(["push", "-u", "origin", "main"])
        let upstream = try await repo.upstreamRef()
        XCTAssertEqual(upstream, "origin/main")
        let noneUnpushed = try await repo.unpushedCommits()
        XCTAssertEqual(noneUnpushed, [])

        try await commit(repo, "Outgoing one")
        try await commit(repo, "Outgoing two")
        let unpushed = try await repo.unpushedCommits(limit: 8)
        XCTAssertEqual(unpushed.map(\.subject), ["Outgoing two", "Outgoing one"])
        XCTAssertEqual(unpushed.map(\.author), ["Query Tester", "Query Tester"])
        XCTAssertTrue(unpushed.allSatisfy { $0.hash.count >= 40 && $0.shortHash == String($0.hash.prefix(8)) })
        XCTAssertTrue(unpushed.allSatisfy { $0.date.timeIntervalSince1970 > 0 })
        let limited = try await repo.unpushedCommits(limit: 1)
        XCTAssertEqual(limited.map(\.subject), ["Outgoing two"])
        let zero = try await repo.unpushedCommits(limit: 0)
        XCTAssertEqual(zero, [])
    }

    func testRebaseRangeCommits() async throws {
        let (repo, root) = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        try await commit(repo, "Base")
        try await commit(repo, "Middle")
        try await commit(repo, "Tip")
        let range = try await repo.rebaseRangeCommits(base: "HEAD~2", head: "HEAD")
        XCTAssertEqual(range.map(\.subject), ["Tip", "Middle"])
        XCTAssertEqual(range.map(\.author), ["Query Tester", "Query Tester"])
        let empty = try await repo.rebaseRangeCommits(base: "HEAD", head: "HEAD")
        XCTAssertEqual(empty, [])
        await XCTAssertThrowsErrorAsync(try await repo.rebaseRangeCommits(base: "--all", head: "HEAD"))
        await XCTAssertThrowsErrorAsync(try await repo.rebaseRangeCommits(base: "HEAD", head: "missing"))
    }

    func testStashFileDiff() async throws {
        let (repo, root) = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file.txt")
        try "base\n".write(to: file, atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["file.txt"])
        try await repo.commit(message: "Base")
        try "changed\n".write(to: file, atomically: true, encoding: .utf8)
        try "untracked\n".write(to: root.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try await repo.stash(message: "wip")
        let stash = try await repo.stashes().first
        let hash = try XCTUnwrap(stash).hash

        let tracked = try await repo.stashFileDiff(hash: hash, path: "file.txt", untracked: false)
        XCTAssertTrue(tracked.contains("-base"), tracked)
        XCTAssertTrue(tracked.contains("+changed"), tracked)
        let untracked = try await repo.stashFileDiff(hash: hash, path: "notes.txt", untracked: true)
        XCTAssertTrue(untracked.contains("+untracked"), untracked)
        await XCTAssertThrowsErrorAsync(try await repo.stashFileDiff(hash: "--all", path: "file.txt", untracked: false))
        await XCTAssertThrowsErrorAsync(try await repo.stashFileDiff(hash: hash, path: "", untracked: false))
    }
}

/// `XCTAssertThrowsError` does not accept async expressions.
private func XCTAssertThrowsErrorAsync<T>(_ expression: @autoclosure () async throws -> T,
                                         file: StaticString = #filePath, line: UInt = #line) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error", file: file, line: line)
    } catch {}
}
