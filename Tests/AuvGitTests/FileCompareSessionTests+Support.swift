import XCTest
@testable import GitCore
@testable import AuvGit

/// Shared fixtures.
extension FileCompareSessionTests {
    func fixture() async throws -> (URL, GitRepository) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("auvgit-session-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repository = GitRepository(url: root)
        for args in [
            ["init", "-b", "main"], ["config", "user.name", "Session Fixture"],
            ["config", "user.email", "session@example.invalid"], ["config", "commit.gpgsign", "false"],
            ["config", "core.hooksPath", root.appendingPathComponent("disabled-hooks").path],
            ["config", "core.autocrlf", "false"], ["config", "rerere.enabled", "false"],
            ["config", "merge.conflictStyle", "diff3"]
        ] { _ = try await GitProcess.run(at: root, arguments: args) }
        func write(_ choice: String) throws {
            let text = (1...3).map { section in
                "section \(section)\n\(choice) \(section)\n" + (0..<10).map { "unchanged \(section).\($0)\n" }.joined()
            }.joined()
            try Data(text.utf8).write(to: root.appendingPathComponent(path))
        }
        try write("base")
        try await repository.stage(paths: [path]); try await repository.commit(message: "Base")
        _ = try await GitProcess.run(at: root, arguments: ["switch", "-c", "incoming"])
        try write("theirs")
        try await repository.stage(paths: [path]); try await repository.commit(message: "Incoming")
        _ = try await GitProcess.run(at: root, arguments: ["switch", "main"])
        try write("ours")
        try await repository.stage(paths: [path]); try await repository.commit(message: "Local")
        _ = try await GitProcess.run(at: root, arguments: ["merge", "incoming"], allowedCodes: [1])
        return (root, repository)
    }

    func retainedSources(_ session: FileCompareSession, _ original: FileComparisonSnapshot, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(session.snapshot?.isConflict == true, file: file, line: line)
        XCTAssertEqual(session.snapshot?.head.data, original.head.data, file: file, line: line)
        XCTAssertEqual(session.snapshot?.index.data, original.index.data, file: file, line: line)
        XCTAssertEqual(session.snapshot?.worktree.data, original.worktree.data, file: file, line: line)
        XCTAssertEqual(session.snapshot?.base?.data, original.base?.data, file: file, line: line)
        XCTAssertEqual(session.snapshot?.ours?.data, original.ours?.data, file: file, line: line)
        XCTAssertEqual(session.snapshot?.theirs?.data, original.theirs?.data, file: file, line: line)
    }

    func useRefreshFailingGit(at root: URL, afterWrite: String, afterCommand: String? = nil) throws -> () -> Void {
        let wrapper = root.appendingPathComponent(".git/refresh-test-git")
        let markIndexWrite = afterCommand.map { pattern in """
        case " $* " in
          \(pattern))
            /usr/bin/git "$@" || exit $?
            touch .git/index-write-complete
            exit 0 ;;
        esac
        """ } ?? ""
        try """
        #!/bin/sh
        \(markIndexWrite)
        if test ! -f .git/refresh-enabled && \(afterWrite); then
          for arg in "$@"; do
            case "$arg" in status|diff) printf 'comparison refresh unavailable\\n' >&2; exit 1 ;; esac
          done
        fi
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let defaults = UserDefaults.standard
        let key = "auvgit.git.executablePath"
        let previous = defaults.object(forKey: key)
        defaults.set(wrapper.path, forKey: key)
        return {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
    }
}
