import XCTest
import Darwin
@testable import GitCore

/// Push, restore and branch maintenance.
extension AuditFix5BranchRemoteTests {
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
