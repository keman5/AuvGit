import XCTest
import Darwin
@testable import GitCore

final class AuditFix5BranchRemoteTests: XCTestCase {
    // H1
    func testExtTransportRejected() async throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        for source in ["ext::sh -c id", "fd::1", "custom::thing", "ftp://example.invalid/repo"] {
            let destination = root.appendingPathComponent("dest")
            do {
                _ = try await GitRepository.clone(source: source, destination: destination)
                XCTFail("Dangerous source accepted: \(source)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Invalid clone source"), "\(source): \(error)")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
        for source in ["git@github.com:a/b.git", "https://github.com/a/b.git",
                       "ssh://git@github.com/a/b.git", "/tmp/repo", "~/repo", "../repo", "./a:b"] {
            XCTAssertNoThrow(try GitRepository.validateCloneSource(source), source)
        }
        let repo = try await GitRepository.initialize(at: root.appendingPathComponent("repo"))
        do {
            _ = try await repo.advancedOperation(.remoteAdd, first: "evil", second: "ext::sh -c id")
            XCTFail("ext remote accepted")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Invalid clone source"))
        }
    }

    func testBackgroundFetchDoesNotExecuteExtRemoteOrConfigCommands() async throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root.appendingPathComponent("repo"))
        let marker = root.appendingPathComponent("marker")
        _ = try await repo.workflowRead(["remote", "add", "origin", "ext::sh -c 'touch \(marker.path)'"])
        do { try await repo.backgroundFetch(); XCTFail("ext remote must fail") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        _ = try await repo.workflowRead(["remote", "set-url", "origin", "ssh://git@127.0.0.1:1/repo"])
        _ = try await repo.workflowRead(["config", "core.sshCommand",
                                         "ssh -oProxyCommand=touch \(marker.path)"])
        do { try await repo.backgroundFetch(); XCTFail("unreachable ssh must fail") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                       "Repository core.sshCommand must be ignored in background")

        _ = try await repo.workflowRead(["remote", "set-url", "origin", "https://127.0.0.1:1/repo.git"])
        _ = try await repo.workflowRead(["config", "credential.helper", "!touch \(marker.path)"])
        do { try await repo.backgroundFetch(); XCTFail("unreachable https must fail") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                       "Repository credential.helper must not run in background")
    }

    // M4
    func testBackgroundFetchRespectsSingleBranchMappingAndPrunes() async throws {
        let key = "auvgit.network.fetchPrune", previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer { if let previous { UserDefaults.standard.set(previous, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) } }
        let f = try await remoteFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await GitProcess.run(at: f.producer.url, arguments: ["push", "origin", "HEAD:refs/heads/dev"])
        let single = GitRepository(url: f.root.appendingPathComponent("single"))
        _ = try await GitProcess.run(at: f.root, arguments: [
            "clone", "--single-branch", "--branch", "main", f.remote.path, single.url.path])
        try await single.backgroundFetch()
        let devTracking = try await GitProcess.run(at: single.url,
            arguments: ["rev-parse", "--verify", "refs/remotes/origin/dev"], allowedCodes: [0, 128])
        XCTAssertEqual(devTracking.code, 128, "Excluded branch must not be fetched in background")

        _ = try await f.clone.backgroundFetch()
        _ = try await GitProcess.run(at: f.producer.url, arguments: ["push", "origin", ":refs/heads/dev"])
        try await f.clone.backgroundFetch()
        let pruned = try await GitProcess.run(at: f.clone.url,
            arguments: ["rev-parse", "--verify", "refs/remotes/origin/dev"], allowedCodes: [0, 128])
        XCTAssertEqual(pruned.code, 128, "Deleted remote branch tracking record must be pruned")
    }

    func testBackgroundFetchRejectsLocalBranchDestination() async throws {
        let f = try await remoteFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let before = try await f.clone.workflowRevision("HEAD")
        _ = try await f.clone.workflowRead(["branch", "precious", before])
        _ = try await f.producer.workflowRead(["commit", "--allow-empty", "-m", "next"])
        _ = try await f.producer.workflowRead(["push", "origin", "main"])
        _ = try await f.clone.workflowRead(["config", "remote.origin.fetch", "+refs/heads/main:refs/heads/precious"])
        do {
            try await f.clone.backgroundFetch()
            XCTFail("Automatic fetch must reject writes to local branches")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("fetch mappings"), "\(error)")
        }
        let after = try await f.clone.workflowRevision("refs/heads/precious")
        XCTAssertEqual(after, before)
    }

    func testBackgroundFetchMapsRenamedTrackingRefsAndHonorsDisabledPruning() async throws {
        let preference = "auvgit.network.fetchPrune"
        let previous = UserDefaults.standard.object(forKey: preference)
        UserDefaults.standard.set(false, forKey: preference)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: preference) }
            else { UserDefaults.standard.removeObject(forKey: preference) }
        }
        let f = try await remoteFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await f.clone.workflowRead(["config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/mapped/*"])
        _ = try await f.producer.workflowRead(["push", "origin", "HEAD:refs/heads/dev"])
        let count = f.root.appendingPathComponent("fetch-count")
        let git = try wrapper(in: f.root, script: """
        #!/bin/sh
        for arg in "$@"; do
          if [ "$arg" = "fetch" ]; then echo fetch >> "\(count.path)"; fi
        done
        exec /usr/bin/git "$@"
        """)
        let oldExecutable = UserDefaults.standard.string(forKey: "auvgit.git.executablePath")
        setExecutable(git.path)
        defer { setExecutable(oldExecutable) }
        try await f.clone.backgroundFetch()
        let mapped = try await f.clone.workflowRevision("refs/remotes/origin/mapped/main")
        let main = try await f.producer.workflowRevision("main")
        XCTAssertEqual(mapped, main)
        _ = try await f.producer.workflowRead(["push", "origin", ":refs/heads/dev"])
        try await f.clone.backgroundFetch()
        try await f.clone.backgroundFetch()
        let calls = try String(contentsOf: count, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(calls.count, 1, "Deleted branches and renamed tracking refs must not cause repeated fetches")
        let retained = try await f.clone.workflowRevision("refs/remotes/origin/mapped/dev")
        XCTAssertEqual(retained, main)
        UserDefaults.standard.set(true, forKey: preference)
        try await f.clone.backgroundFetch()
        let deleted = try await GitProcess.run(at: f.clone.url, arguments: ["rev-parse", "--verify", "refs/remotes/origin/mapped/dev"], allowedCodes: [0, 128])
        XCTAssertEqual(deleted.code, 128)
    }

    func testForceDeletePreservesBranchesReservedByRebaseAndBisect() async throws {
        let f = try await remoteFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await f.clone.workflowRead(["checkout", "-b", "review"])
        _ = try await f.clone.workflowRead(["commit", "--allow-empty", "-m", "second"])
        _ = try await f.clone.workflowRead(["commit", "--allow-empty", "-m", "third"])
        let tip = try await f.clone.workflowRevision("review")
        _ = try await GitProcess.run(at: f.clone.url, arguments: ["rebase", "-i", "main"],
            environmentOverrides: ["GIT_SEQUENCE_EDITOR": "sed -i '' 's/^pick/edit/'"])
        // Captured confirmation predates the rebase; HEAD is now detached.
        do {
            try await f.clone.deleteBranch(name: "review", force: true, expectedHash: tip)
            XCTFail("A branch reserved by rebase must survive")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("in-progress operation"), "\(error)")
        }
        let stillPresent = try await f.clone.workflowRevision("review")
        XCTAssertEqual(stillPresent, tip)
        _ = try await f.clone.workflowRead(["rebase", "--abort"])
        _ = try await f.clone.workflowRead(["checkout", "main"])
        let linked = f.root.appendingPathComponent("linked")
        _ = try await f.clone.workflowRead(["worktree", "add", linked.path, "review"])
        _ = try await GitProcess.run(at: linked, arguments: ["bisect", "start", "review", "main"])
        do {
            try await f.clone.deleteBranch(name: "review", force: true, expectedHash: tip)
            XCTFail("A branch reserved by bisect in another worktree must survive")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("in-progress operation"), "\(error)")
        }
        _ = try await GitProcess.run(at: linked, arguments: ["bisect", "reset"])
        _ = try await GitProcess.run(at: linked, arguments: ["switch", "--detach"])
        try await f.clone.deleteBranch(name: "review", force: true, expectedHash: tip)
        let deleted = try await GitProcess.run(at: f.clone.url, arguments: ["rev-parse", "--verify", "refs/heads/review"], allowedCodes: [0, 128])
        XCTAssertEqual(deleted.code, 128)
    }

    // M2
    func testTagPushUsesStoredCredential() async throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root.appendingPathComponent("repo"))
        try await configure(repo)
        try "x\n".write(to: repo.url.appendingPathComponent("f"), atomically: true, encoding: .utf8)
        _ = try await GitProcess.run(at: repo.url, arguments: ["add", "--all"])
        try await repo.commit(message: "base")
        _ = try await repo.workflowRead(["remote", "add", "origin", "https://tags.example.invalid/repo.git"])
        try await repo.createManagedTag(name: "v1", revision: "HEAD", message: "", signed: false)
        let capture = root.appendingPathComponent("capture")
        let git = try wrapper(in: root, script: """
        #!/bin/sh
        for arg in "$@"; do
          if [ "$arg" = "push" ] || [ "$arg" = "fetch" ]; then
            printf '%s\\n' "$*" >> "\(capture.path)"
            exit 0
          fi
        done
        exec /usr/bin/git "$@"
        """)
        let previous = UserDefaults.standard.object(forKey: "auvgit.git.executablePath")
        setExecutable(git.path)
        defer { setExecutable(previous as? String) }
        let credential = NetworkCredential.https(username: "u", password: "secret")
        let preview = try await repo.prepareTagSynchronization(name: "v1", remote: "origin",
                                                               delete: false, credential: credential)
        _ = try await repo.synchronizeTag(preview, credential: credential)
        _ = try await repo.fetchTags(remote: "origin", credential: credential)
        let recorded = try String(contentsOf: capture, encoding: .utf8)
        XCTAssertTrue(recorded.contains("credential.https://tags.example.invalid.helper"), recorded)
        XCTAssertEqual(recorded.split(separator: "\n").count, 3, recorded)
    }

    func testFetchTagsWithSSHCredential() async throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root.appendingPathComponent("repo"))
        _ = try await repo.workflowRead(["remote", "add", "origin", "git@tags.example.invalid:repo.git"])
        let keyFile = root.appendingPathComponent("id_test")
        try Data("fixture".utf8).write(to: keyFile)
        let capture = root.appendingPathComponent("capture")
        let git = try wrapper(in: root, script: """
        #!/bin/sh
        for arg in "$@"; do
          if [ "$arg" = "fetch" ]; then
            printf '%s\\n' "$GIT_SSH_COMMAND" > "\(capture.path)"
            exit 0
          fi
        done
        exec /usr/bin/git "$@"
        """)
        let previous = UserDefaults.standard.object(forKey: "auvgit.git.executablePath")
        setExecutable(git.path)
        defer { setExecutable(previous as? String) }
        _ = try await repo.fetchTags(remote: "origin",
                                     credential: .ssh(username: "git", privateKey: keyFile, passphrase: nil))
        let recorded = try String(contentsOf: capture, encoding: .utf8)
        XCTAssertTrue(recorded.contains("auvgit-ssh-"), recorded)
    }
}
