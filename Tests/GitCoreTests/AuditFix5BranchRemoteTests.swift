import XCTest
import Darwin
@testable import GitCore

final class AuditFix5BranchRemoteTests: XCTestCase {
    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("auvgit-fix5-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func configure(_ repo: GitRepository) async throws {
        for pair in [["user.name", "Test"], ["user.email", "test@example.invalid"],
                     ["commit.gpgsign", "false"]] {
            _ = try await GitProcess.run(at: repo.url, arguments: ["config"] + pair)
        }
    }
    private func setExecutable(_ path: String?) {
        let key = "auvgit.git.executablePath"
        if let path { UserDefaults.standard.set(path, forKey: key) }
        else { UserDefaults.standard.removeObject(forKey: key) }
    }
    private func wrapper(in root: URL, script: String) throws -> URL {
        let url = root.appendingPathComponent("test-git")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
    /// Producer + bare remote + clone, all on branch main with one commit.
    private func remoteFixture() async throws -> (root: URL, remote: URL, producer: GitRepository, clone: GitRepository) {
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

    // M3
    func testFetchAllPartialFailureReportsOutcome() async throws {
        let f = try await remoteFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await f.clone.workflowRead(["remote", "add", "broken",
                                            f.root.appendingPathComponent("missing.git").path])
        _ = try await GitProcess.run(at: f.producer.url, arguments: ["commit", "--allow-empty", "-m", "next"])
        _ = try await GitProcess.run(at: f.producer.url, arguments: ["push", "origin", "main"])
        let result = try await f.clone.runNetwork(.fetch, progress: { _ in })
        XCTAssertEqual(result.failedRemotes, ["broken"])
        XCTAssertNotNil(result.fetchOutcome)
        XCTAssertTrue(result.output.contains("broken"), result.output)
        let tracking = try await f.clone.workflowRevision("refs/remotes/origin/main")
        let head = try await f.producer.workflowRevision("HEAD")
        XCTAssertEqual(tracking, head, "Successful remote must still be fetched")
    }

    func testFetchAllHTTPSCredentialScopedPerRemote() async throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root.appendingPathComponent("repo"))
        _ = try await repo.workflowRead(["remote", "add", "origin", "https://a.example.invalid/repo.git"])
        _ = try await repo.workflowRead(["remote", "add", "upstream", "https://b.example.invalid/repo.git"])
        let capture = root.appendingPathComponent("capture")
        let git = try wrapper(in: root, script: """
        #!/bin/sh
        for arg in "$@"; do
          if [ "$arg" = "fetch" ]; then
            printf '%s\\n' "$*" >> "\(capture.path)"
            exit 0
          fi
        done
        exec /usr/bin/git "$@"
        """)
        let previous = UserDefaults.standard.object(forKey: "auvgit.git.executablePath")
        setExecutable(git.path)
        defer { setExecutable(previous as? String) }
        _ = try await repo.runNetwork(.fetch, credentialsByRemote: [
            "origin": .https(username: "u", password: "one"),
            "upstream": .https(username: "u", password: "two")
        ], progress: { _ in })
        let lines = try String(contentsOf: capture, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2, "\(lines)")
        XCTAssertTrue(lines.contains { $0.contains("credential.https://a.example.invalid.helper") && $0.hasSuffix("origin") }, "\(lines)")
        XCTAssertTrue(lines.contains { $0.contains("credential.https://b.example.invalid.helper") && $0.hasSuffix("upstream") }, "\(lines)")
    }

    // M7
    func testPartialRestoreOutcome() async throws {
        let f = try await remoteFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try "local\n".write(to: f.clone.url.appendingPathComponent("shared"), atomically: true, encoding: .utf8)
        try "remote\n".write(to: f.producer.url.appendingPathComponent("shared"), atomically: true, encoding: .utf8)
        _ = try await GitProcess.run(at: f.producer.url, arguments: ["add", "--all"])
        try await f.producer.commit(message: "remote")
        _ = try await GitProcess.run(at: f.producer.url, arguments: ["push", "origin", "main"])
        let result = try await f.clone.runNetwork(.pull, progress: { _ in })
        let outcome = try XCTUnwrap(result.pullOutcome)
        XCTAssertTrue(outcome.partiallyRestored)
        XCTAssertFalse(outcome.changesRestored)
        XCTAssertNotNil(outcome.stashHash)
        XCTAssertFalse(outcome.conflicts.isEmpty)
        let stashes = try await f.clone.stashes()
        XCTAssertEqual(stashes.first?.hash, outcome.stashHash)
    }

    func testCancelAfterAutoStashReportsCancelledWithStash() async throws {
        let f = try await remoteFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try "local\n".write(to: f.clone.url.appendingPathComponent("shared"), atomically: true, encoding: .utf8)
        try "remote\n".write(to: f.producer.url.appendingPathComponent("shared"), atomically: true, encoding: .utf8)
        _ = try await GitProcess.run(at: f.producer.url, arguments: ["add", "--all"])
        try await f.producer.commit(message: "remote")
        _ = try await GitProcess.run(at: f.producer.url, arguments: ["push", "origin", "main"])
        let counter = f.clone.url.appendingPathComponent(".git/pull-count")
        let git = try wrapper(in: f.root, script: """
        #!/bin/sh
        for arg in "$@"; do
          if [ "$arg" = "pull" ]; then
            count=$(cat "\(counter.path)" 2>/dev/null || echo 0)
            count=$((count + 1)); echo "$count" > "\(counter.path)"
            if [ "$count" -ge 2 ]; then sleep 30; fi
          fi
        done
        exec /usr/bin/git "$@"
        """)
        let previous = UserDefaults.standard.object(forKey: "auvgit.git.executablePath")
        setExecutable(git.path)
        defer { setExecutable(previous as? String) }
        let task = Task { try await f.clone.runNetwork(.pull, progress: { _ in }) }
        for _ in 0..<200 {
            if let text = try? String(contentsOf: counter, encoding: .utf8),
               text.trimmingCharacters(in: .whitespacesAndNewlines) == "2" { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled pull must throw")
        } catch let failure as PullRecoveryFailure {
            XCTAssertTrue(failure.cancelled)
            let stashes = try await f.clone.stashes()
            XCTAssertEqual(stashes.first?.hash, failure.stashHash)
        }
    }

    // M8
    func testOversizedOutputTruncatesForNetworkWriteButFailsForRead() async throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("loud")
        try """
        #!/bin/sh
        /usr/bin/python3 -c 'import sys; sys.stderr.write("x" * 5000000); sys.stderr.write("TAIL-MARKER")'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let output = try await GitProcess.run(at: root, arguments: ["push"],
                                              executable: script.path, outputLimitPolicy: .truncateTail)
        XCTAssertTrue(output.truncated)
        XCTAssertTrue(output.error.contains("TAIL-MARKER"))
        XCTAssertTrue(output.error.contains("truncated"))

        let huge = root.appendingPathComponent("huge")
        try """
        #!/bin/sh
        /usr/bin/python3 -c 'import sys; sys.stdout.write("y" * 34000000)'
        """.write(to: huge, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: huge.path)
        do {
            _ = try await GitProcess.run(at: root, arguments: ["status"], executable: huge.path)
            XCTFail("Oversized read output must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("32 MB"))
        }
    }

    // M9 + L6
    func testFirstPushUsesPinnedEndpoint() async throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original.git")
        let replacement = root.appendingPathComponent("replacement.git")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", "-b", "main", original.path])
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", "-b", "main", replacement.path])
        let repo = try await GitRepository.initialize(at: root.appendingPathComponent("repo"))
        try await configure(repo)
        _ = try await GitProcess.run(at: repo.url, arguments: ["symbolic-ref", "HEAD", "refs/heads/main"])
        try "x\n".write(to: repo.url.appendingPathComponent("f"), atomically: true, encoding: .utf8)
        _ = try await GitProcess.run(at: repo.url, arguments: ["add", "--all"])
        try await repo.commit(message: "base")
        _ = try await repo.workflowRead(["remote", "add", "origin", original.path])
        let firstPush = try await repo.firstPushRequest()
        let request = try XCTUnwrap(firstPush)
        let git = try wrapper(in: root, script: """
        #!/bin/sh
        for arg in "$@"; do
          if [ "$arg" = "push" ]; then
            /usr/bin/git remote set-url --push origin "\(replacement.path)" || exit $?
          fi
        done
        exec /usr/bin/git "$@"
        """)
        let previous = UserDefaults.standard.object(forKey: "auvgit.git.executablePath")
        setExecutable(git.path)
        defer { setExecutable(previous as? String) }
        try await repo.pushFirstBranch(request, remote: "origin", remoteBranch: "main")
        setExecutable(previous as? String)
        let pushed = try await GitProcess.run(at: root, arguments: [
            "--git-dir=" + original.path, "rev-parse", "--verify", "refs/heads/main"], allowedCodes: [0, 128])
        XCTAssertEqual(pushed.code, 0, "Push must reach the pinned endpoint")
        let redirected = try await GitProcess.run(at: root, arguments: [
            "--git-dir=" + replacement.path, "rev-parse", "--verify", "refs/heads/main"], allowedCodes: [0, 128])
        XCTAssertEqual(redirected.code, 128, "Push must not follow a changed pushurl")
        let upstreamRemote = try await repo.workflowRead(["config", "--get", "branch.main.remote"])
        let upstreamMerge = try await repo.workflowRead(["config", "--get", "branch.main.merge"])
        XCTAssertEqual(upstreamRemote.trimmingCharacters(in: .newlines), "origin")
        XCTAssertEqual(upstreamMerge.trimmingCharacters(in: .newlines), "refs/heads/main")
        _ = try await repo.workflowRevision("refs/remotes/origin/main")
    }

    func testDeleteRemoteBranchPinnedEndpointAndOrdinaryPushDisablesRecurse() async throws {
        let f = try await remoteFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await GitProcess.run(at: f.producer.url, arguments: ["push", "origin", "HEAD:refs/heads/dev"])
        _ = try await GitProcess.run(at: f.clone.url, arguments: ["fetch", "origin"])
        let replacement = f.root.appendingPathComponent("replacement.git")
        _ = try await GitProcess.run(at: f.root, arguments: ["init", "--bare", "-b", "main", replacement.path])
        _ = try await GitProcess.run(at: f.root, arguments: [
            "--git-dir=" + replacement.path, "fetch", f.remote.path, "refs/heads/dev:refs/heads/dev"])
        let capture = f.root.appendingPathComponent("capture")
        let git = try wrapper(in: f.root, script: """
        #!/bin/sh
        for arg in "$@"; do
          if [ "$arg" = "push" ]; then
            printf '%s\\n' "$*" >> "\(capture.path)"
            /usr/bin/git remote set-url --push origin "\(replacement.path)" 2>/dev/null || true
          fi
        done
        exec /usr/bin/git "$@"
        """)
        let previous = UserDefaults.standard.object(forKey: "auvgit.git.executablePath")
        setExecutable(git.path)
        defer { setExecutable(previous as? String) }
        try await f.clone.deleteRemoteBranch(reference: "refs/remotes/origin/dev")
        let originalDev = try await GitProcess.run(at: f.root, arguments: [
            "--git-dir=" + f.remote.path, "rev-parse", "--verify", "refs/heads/dev"], allowedCodes: [0, 128])
        XCTAssertEqual(originalDev.code, 128)
        let replacementDev = try await GitProcess.run(at: f.root, arguments: [
            "--git-dir=" + replacement.path, "rev-parse", "--verify", "refs/heads/dev"], allowedCodes: [0, 128])
        XCTAssertEqual(replacementDev.code, 0, "Deletion must not follow a changed pushurl")
        let tracking = try await GitProcess.run(at: f.clone.url, arguments: [
            "rev-parse", "--verify", "refs/remotes/origin/dev"], allowedCodes: [0, 128])
        XCTAssertEqual(tracking.code, 128)

        _ = try await f.clone.runNetwork(.push, progress: { _ in })
        let recorded = try String(contentsOf: capture, encoding: .utf8)
        XCTAssertTrue(recorded.contains("--recurse-submodules=no"), recorded)
    }

    // L1
    func testForceDeleteRejectsMovedBranch() async throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root.appendingPathComponent("repo"))
        try await configure(repo)
        _ = try await GitProcess.run(at: repo.url, arguments: ["symbolic-ref", "HEAD", "refs/heads/main"])
        try "x\n".write(to: repo.url.appendingPathComponent("f"), atomically: true, encoding: .utf8)
        _ = try await GitProcess.run(at: repo.url, arguments: ["add", "--all"])
        try await repo.commit(message: "base")
        _ = try await GitProcess.run(at: repo.url, arguments: ["switch", "-c", "feature"])
        try "y\n".write(to: repo.url.appendingPathComponent("g"), atomically: true, encoding: .utf8)
        _ = try await GitProcess.run(at: repo.url, arguments: ["add", "--all"])
        try await repo.commit(message: "feature")
        let confirmed = try await repo.workflowRevision("HEAD")
        _ = try await GitProcess.run(at: repo.url, arguments: ["commit", "--allow-empty", "-m", "moved"])
        _ = try await GitProcess.run(at: repo.url, arguments: ["switch", "main"])
        do {
            try await repo.deleteBranch(name: "feature", force: true, expectedHash: confirmed)
            XCTFail("Moved branch must not be force-deleted")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("changed"))
        }
        _ = try await repo.workflowRevision("refs/heads/feature")
        let current = try await repo.workflowRevision("refs/heads/feature")
        _ = try await repo.workflowRead(["config", "branch.feature.remote", "origin"])
        try await repo.deleteBranch(name: "feature", force: true, expectedHash: current)
        let gone = try await GitProcess.run(at: repo.url, arguments: [
            "rev-parse", "--verify", "refs/heads/feature"], allowedCodes: [0, 128])
        XCTAssertEqual(gone.code, 128)
        let config = try await GitProcess.run(at: repo.url, arguments: [
            "config", "--get", "branch.feature.remote"], allowedCodes: [0, 1])
        XCTAssertEqual(config.code, 1, "Branch config section must be removed")
    }

    // L2
    func testDropPartialFailureReportsDeletedAndRenameRefusesSymlinkedReflog() async throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root.appendingPathComponent("repo"))
        try await configure(repo)
        try "base\n".write(to: repo.url.appendingPathComponent("f"), atomically: true, encoding: .utf8)
        _ = try await GitProcess.run(at: repo.url, arguments: ["add", "--all"])
        try await repo.commit(message: "base")
        for index in 0..<2 {
            try "change \(index)\n".write(to: repo.url.appendingPathComponent("f"),
                                          atomically: true, encoding: .utf8)
            try await repo.stash(message: "stash \(index)")
        }
        let selected = try await repo.stashes()
        XCTAssertEqual(selected.count, 2)
        let counter = root.appendingPathComponent("drop-count")
        let git = try wrapper(in: root, script: """
        #!/bin/sh
        if [ "$1" = "stash" ] && [ "$2" = "drop" ]; then
          count=$(cat "\(counter.path)" 2>/dev/null || echo 0)
          count=$((count + 1)); echo "$count" > "\(counter.path)"
          if [ "$count" -ge 2 ]; then echo "simulated drop failure" >&2; exit 1; fi
        fi
        exec /usr/bin/git "$@"
        """)
        // GitProcess prepends --no-pager/-c options; match on any argument pair.
        let git2 = try wrapper(in: root, script: """
        #!/bin/sh
        previous=""
        for arg in "$@"; do
          if [ "$previous" = "stash" ] && [ "$arg" = "drop" ]; then
            count=$(cat "\(counter.path)" 2>/dev/null || echo 0)
            count=$((count + 1)); echo "$count" > "\(counter.path)"
            if [ "$count" -ge 2 ]; then echo "simulated drop failure" >&2; exit 1; fi
          fi
          previous="$arg"
        done
        exec /usr/bin/git "$@"
        """)
        _ = git
        let previous = UserDefaults.standard.object(forKey: "auvgit.git.executablePath")
        setExecutable(git2.path)
        defer { setExecutable(previous as? String) }
        do {
            try await repo.dropStashes(selected)
            XCTFail("Second drop must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Already deleted"), error.localizedDescription)
        }
        setExecutable(previous as? String)
        let remaining = try await repo.stashes()
        XCTAssertEqual(remaining.count, 1)

        let log = repo.url.appendingPathComponent(".git/logs/refs/stash")
        let copy = root.appendingPathComponent("stash-log-copy")
        try FileManager.default.copyItem(at: log, to: copy)
        try FileManager.default.removeItem(at: log)
        try FileManager.default.createSymbolicLink(at: log, withDestinationURL: copy)
        do {
            _ = try await repo.renameStash(remaining[0], message: "renamed")
            XCTFail("Symlinked reflog must be refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("symbolic link"), error.localizedDescription)
        }
    }

    // L5
    func testCancelAfterExitReturnsSuccess() throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let cancellation = SubprocessCancellation()
        let pid = try Subprocess.start(executable: "/bin/sh", arguments: ["-c", "exit 0"],
                                       directory: root, environment: ProcessInfo.processInfo.environment,
                                       input: nil, cancellation: cancellation)
        Thread.sleep(forTimeInterval: 0.3)
        cancellation.cancel()
        let exit = try Subprocess.wait(for: pid, timeout: nil, cancellation: cancellation)
        XCTAssertEqual(exit.code, 0)
        XCTAssertEqual(exit.signal, 0)
    }

    // L8
    func testRepairUpstreamFetchesSelectedBranchFirst() async throws {
        let f = try await remoteFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await GitProcess.run(at: f.producer.url, arguments: ["commit", "--allow-empty", "-m", "dev tip"])
        _ = try await GitProcess.run(at: f.producer.url, arguments: ["push", "origin", "HEAD:refs/heads/dev"])
        // Mapping excludes dev and its tracking record is stale/absent.
        _ = try await f.clone.workflowRead(["config", "--replace-all", "remote.origin.fetch",
                                            "+refs/heads/main:refs/remotes/origin/main"])
        _ = try await f.clone.workflowRead(["config", "branch.main.merge", "refs/heads/gone"])
        let missing = MissingRemoteUpstream(localBranch: "main", remote: "origin",
                                            mergeRef: "refs/heads/gone",
                                            availableBranches: ["origin/dev"])
        try await f.clone.repairUpstream(missing, trackingBranch: "origin/dev")
        let tracking = try await f.clone.workflowRevision("refs/remotes/origin/dev")
        let devTip = try await f.producer.workflowRevision("HEAD")
        XCTAssertEqual(tracking, devTip)
        let merge = try await f.clone.workflowRead(["config", "--get", "branch.main.merge"])
        XCTAssertEqual(merge.trimmingCharacters(in: .newlines), "refs/heads/dev")
    }

    // L4 (GitCore part)
    func testSessionRepositoriesPruned() throws {
        var session = RepositorySession()
        session.openRepositories = ["/open"]
        session.activeRepository = "/open"
        session.repositories["/open"] = RepositoryViewState()
        session.repositories["relative"] = RepositoryViewState()
        for index in 0..<80 {
            session.repositories["/repo-\(index)"] = RepositoryViewState()
        }
        let decoded = try RepositorySession.decode(session.encoded())
        XCTAssertEqual(decoded.repositories.count, 50)
        XCTAssertNotNil(decoded.repositories["/open"])
        XCTAssertNil(decoded.repositories["relative"])
    }

    // M5 (GitCore part)
    func testHostKeyFingerprint() {
        // ssh-keyscan line for a known Ed25519 key blob.
        let line = "example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
        let fingerprint = SSHHostKeyTrust.fingerprint(forKeyscanLine: line)
        XCTAssertTrue(fingerprint?.hasPrefix("ssh-ed25519 SHA256:") == true, "\(fingerprint ?? "nil")")
        XCTAssertNil(SSHHostKeyTrust.fingerprint(forKeyscanLine: "garbage"))
    }
}
