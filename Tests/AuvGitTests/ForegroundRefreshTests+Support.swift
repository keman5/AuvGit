import XCTest
import Combine
import AppKit
@testable import AuvGit
@testable import GitCore

/// Shared fixtures.
extension ForegroundRefreshTests {
    func installBlockedStatus(_ root: URL, started: URL) throws -> Any? {
        let previous = UserDefaults.standard.object(forKey: "auvgit.git.executablePath")
        let wrapper = root.appendingPathComponent(".git/blocked-status-git")
        let quoted = "'" + started.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        try """
        #!/bin/sh
        for arg in "$@"; do
            if [ "$arg" = status ] && mkdir \(quoted) 2>/dev/null; then
                trap '' TERM
                sleep 30
            fi
        done
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        UserDefaults.standard.set(wrapper.path, forKey: "auvgit.git.executablePath")
        return previous
    }

    func fixture() async throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try await GitProcess.run(at: root, arguments: ["init", "-b", "main"])
        for (key, value) in [("user.name", "Fixture"), ("user.email", "fixture@example.invalid"), ("commit.gpgsign", "false")] {
            _ = try await GitProcess.run(at: root, arguments: ["config", key, value])
        }
        try "base\n".write(to: root.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        _ = try await GitProcess.run(at: root, arguments: ["add", "file.txt"])
        _ = try await GitProcess.run(at: root, arguments: ["commit", "-m", "Fixture"])
        return root
    }

    func installCountingGit(_ root: URL) throws -> Any? {
        let previous = UserDefaults.standard.object(forKey: "auvgit.git.executablePath")
        let wrapper = root.appendingPathComponent(".git/count-git")
        try """
        #!/bin/sh
        for arg in "$@"; do
            case "$arg" in
                status|for-each-ref|log) echo "$arg" >> .git/reads ;;
            esac
        done
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        UserDefaults.standard.set(wrapper.path, forKey: "auvgit.git.executablePath")
        return previous
    }

    func restoreGit(_ value: Any?) {
        if let value { UserDefaults.standard.set(value, forKey: "auvgit.git.executablePath") }
        else { UserDefaults.standard.removeObject(forKey: "auvgit.git.executablePath") }
    }
}
