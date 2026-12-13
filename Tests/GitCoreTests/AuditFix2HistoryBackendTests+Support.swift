import XCTest
@testable import GitCore

/// Shared fixtures.
extension AuditFix2HistoryBackendTests {
    func fixture() async throws -> (URL, GitRepository) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("audit2-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "Tester"],
                     ["config", "user.email", "tester@example.invalid"], ["config", "commit.gpgsign", "false"]] {
            _ = try await GitProcess.run(at: root, arguments: args)
        }
        return (root, GitRepository(url: root))
    }

    func commit(_ repo: GitRepository, _ path: String, _ content: String, _ message: String) async throws -> String {
        try content.write(to: repo.url.appendingPathComponent(path), atomically: true, encoding: .utf8)
        try await repo.stage(paths: [path]); try await repo.commit(message: message)
        return try await repo.workflowRevision("HEAD")
    }

    func emptyCommit(_ repo: GitRepository, _ message: String) async throws -> String {
        _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", message])
        return try await repo.workflowRevision("HEAD")
    }
}
