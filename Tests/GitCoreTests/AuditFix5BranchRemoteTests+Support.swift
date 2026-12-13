import XCTest
import Darwin
@testable import GitCore

/// Shared fixtures.
extension AuditFix5BranchRemoteTests {
    func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("auvgit-fix5-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func configure(_ repo: GitRepository) async throws {
        for pair in [["user.name", "Test"], ["user.email", "test@example.invalid"],
                     ["commit.gpgsign", "false"]] {
            _ = try await GitProcess.run(at: repo.url, arguments: ["config"] + pair)
        }
    }

    func setExecutable(_ path: String?) {
        let key = "auvgit.git.executablePath"
        if let path { UserDefaults.standard.set(path, forKey: key) }
        else { UserDefaults.standard.removeObject(forKey: key) }
    }

    func wrapper(in root: URL, script: String) throws -> URL {
        let url = root.appendingPathComponent("test-git")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// Producer + bare remote + clone, all on branch main with one commit.
    func remoteFixture() async throws -> (root: URL, remote: URL, producer: GitRepository, clone: GitRepository) {
        let root = try tempRoot()
        let remote = root.appendingPathComponent("remote.git")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", "-b", "main", remote.path])
        let producer = GitRepository(url: root.appendingPathComponent("producer"))
        _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, producer.url.path])
        try await configure(producer)
        try "base\n".write(to: producer.url.appendingPathComponent("shared"), atomically: true, encoding: .utf8)
        _ = try await GitProcess.run(at: producer.url, arguments: ["add", "--all"])
        try await producer.commit(message: "base")
        _ = try await GitProcess.run(at: producer.url, arguments: ["push", "-u", "origin", "main"])
        let clone = GitRepository(url: root.appendingPathComponent("clone"))
        _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, clone.url.path])
        try await configure(clone)
        return (root, remote, producer, clone)
    }
}
