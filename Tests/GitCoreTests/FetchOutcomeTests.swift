import XCTest
@testable import GitCore

final class FetchOutcomeTests: XCTestCase {
    private func fixture() async throws -> (root: URL, producer: URL, repository: GitRepository) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let remote = root.appendingPathComponent("remote.git"), producer = root.appendingPathComponent("producer")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", "--initial-branch=dev", remote.path])
        _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, producer.path])
        _ = try await GitProcess.run(at: producer, arguments: ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--allow-empty", "-m", "base"])
        _ = try await GitProcess.run(at: producer, arguments: ["push", "origin", "HEAD"])
        let local = root.appendingPathComponent("local")
        _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, local.path])
        _ = try await GitProcess.run(at: local, arguments: ["branch", "-m", "main"])
        return (root, producer, GitRepository(url: local))
    }

    func testFetchAllReportsDeletedUpstreamEvenWhenStaleTrackingRefIsRetained() async throws {
        let key = "auvgit.network.fetchPrune", previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        defer { if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await GitProcess.run(at: f.producer, arguments: ["push", "origin", "HEAD:refs/heads/main"])
        _ = try await GitProcess.run(at: f.producer, arguments: ["config", "--file", f.root.appendingPathComponent("remote.git/config").path, "receive.denyDeleteCurrent", "ignore"])
        _ = try await GitProcess.run(at: f.producer, arguments: ["push", "origin", ":refs/heads/dev"])
        let head = try await f.repository.workflowRevision("HEAD")
        try Data("keep my draft".utf8).write(to: f.repository.url.appendingPathComponent("draft"))
        let outcome = try await f.repository.fetchAllRemoteBranches(remote: "origin")
        XCTAssertEqual(outcome.addedBranches, ["origin/main"])
        let missing = try XCTUnwrap(outcome.missingUpstream)
        XCTAssertEqual(missing.localBranch, "main")
        XCTAssertEqual(missing.remote, "origin")
        XCTAssertEqual(missing.mergeRef, "refs/heads/dev")
        XCTAssertEqual(missing.availableBranches, ["origin/main"])
        let stale = try await f.repository.workflowRevision("refs/remotes/origin/dev")
        XCTAssertEqual(stale, head)
        let repeated = try await f.repository.fetchAllRemoteBranches(remote: "origin")
        XCTAssertTrue(repeated.addedBranches.isEmpty)
        XCTAssertNotNil(repeated.missingUpstream, "Repeated successful fetches must not hide a broken upstream")
        let unchanged = try await f.repository.workflowRead(["config", "--get", "branch.main.merge"])
        XCTAssertEqual(unchanged.trimmingCharacters(in: .newlines), "refs/heads/dev")
        try await f.repository.repairUpstream(missing, trackingBranch: "origin/main")
        let repaired = try await f.repository.workflowRead(["config", "--get", "branch.main.merge"])
        XCTAssertEqual(repaired.trimmingCharacters(in: .newlines), "refs/heads/main")
        let after = try await f.repository.workflowRevision("HEAD")
        XCTAssertEqual(after, head)
        XCTAssertEqual(try String(contentsOf: f.repository.url.appendingPathComponent("draft"), encoding: .utf8), "keep my draft")
    }

    func testFetchAllPrunesDeletedTrackingRefsWhenEnabledAndRejectsStaleRepair() async throws {
        let key = "auvgit.network.fetchPrune", previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer { if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await GitProcess.run(at: f.producer, arguments: ["push", "origin", "HEAD:refs/heads/main"])
        _ = try await GitProcess.run(at: f.producer, arguments: ["--git-dir=" + f.root.appendingPathComponent("remote.git").path, "symbolic-ref", "HEAD", "refs/heads/main"])
        _ = try await GitProcess.run(at: f.producer, arguments: ["push", "origin", ":refs/heads/dev"])
        let outcome = try await f.repository.fetchAllRemoteBranches(remote: "origin")
        XCTAssertEqual(outcome.prunedBranches, ["origin/dev"])
        let missing = try XCTUnwrap(outcome.missingUpstream)
        _ = try await GitProcess.run(at: f.repository.url, arguments: ["config", "branch.main.merge", "refs/heads/main"])
        do { try await f.repository.repairUpstream(missing, trackingBranch: "origin/main"); XCTFail("Stale repair accepted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("upstream changed")) }
    }

    func testFetchingAnotherRemoteDoesNotReportAnUncheckedUpstreamAsMissing() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await GitProcess.run(at: f.repository.url, arguments: ["remote", "add", "other", f.root.appendingPathComponent("remote.git").path])
        _ = try await GitProcess.run(at: f.repository.url, arguments: ["config", "branch.main.merge", "refs/heads/not-there"])
        let outcome = try await f.repository.fetchAllRemoteBranches(remote: "other")
        XCTAssertNil(outcome.missingUpstream)
        XCTAssertNil(outcome.upstreamCheckFailure)
    }

    func testUpstreamVerificationFailureIsReportedWithoutChangingSuccessfulFetchToFailure() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let snapshot = try await f.repository.fetchTrackingSnapshot()
        _ = try await GitProcess.run(at: f.repository.url, arguments: ["remote", "set-url", "origin", f.root.appendingPathComponent("missing.git").path])
        let outcome = try await f.repository.fetchOutcome(before: snapshot)
        XCTAssertNotNil(outcome.upstreamCheckFailure)
        XCTAssertNil(outcome.missingUpstream)
    }

    func testOrdinaryFetchReportsUpdatesThenExplicitlyReportsNoChanges() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await GitProcess.run(at: f.producer, arguments: ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--allow-empty", "-m", "next"])
        _ = try await GitProcess.run(at: f.producer, arguments: ["push", "origin", "HEAD"])
        let first = try await f.repository.runNetwork(.fetch, progress: { _ in })
        let changed = try XCTUnwrap(first.fetchOutcome)
        XCTAssertEqual(changed.updatedBranches, ["origin/dev"])
        XCTAssertNil(changed.missingUpstream, "A local rename alone must not invalidate a live upstream")
        let second = try await f.repository.runNetwork(.fetch, progress: { _ in })
        let unchanged = try XCTUnwrap(second.fetchOutcome)
        XCTAssertTrue(unchanged.addedBranches.isEmpty)
        XCTAssertTrue(unchanged.updatedBranches.isEmpty)
        XCTAssertTrue(unchanged.prunedBranches.isEmpty)
        XCTAssertNil(unchanged.missingUpstream)
    }

    func testFailedFetchDoesNotReturnSuccessOrRewriteTracking() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await GitProcess.run(at: f.repository.url, arguments: ["remote", "set-url", "origin", f.root.appendingPathComponent("missing.git").path])
        do { _ = try await f.repository.fetchAllRemoteBranches(remote: "origin"); XCTFail("Expected transport failure") }
        catch { XCTAssertTrue(error is GitError) }
        let merge = try await f.repository.workflowRead(["config", "--get", "branch.main.merge"])
        XCTAssertEqual(merge.trimmingCharacters(in: .newlines), "refs/heads/dev")
    }

    func testExplicitCredentialsStayWithinFetchEndpoint() async throws {
        for fetchAllHeads in [false, true] {
            for remoteChanges in [false, true] {
                let fixture = try await fixture()
                defer { try? FileManager.default.removeItem(at: fixture.root) }
                let repository = fixture.repository
                _ = try await repository.workflowRead(["remote", "set-url", "origin", "ssh://git@original.example.invalid:2222/fixture.git"])
                let key = fixture.root.appendingPathComponent("fixture-key")
                try Data("fixture".utf8).write(to: key)
                let wrapper = fixture.root.appendingPathComponent("git-wrapper")
                if remoteChanges { try Data().write(to: repository.url.appendingPathComponent(".git/change-url")) }
                try """
                #!/bin/sh
                for arg in "$@"; do
                  case "$arg" in
                    fetch)
                      case "$GIT_SSH_COMMAND" in */auvgit-ssh-*/ssh.sh*) ;; *) exit 0 ;; esac
                      printf '%s\\n' "$GIT_SSH_COMMAND" > .git/fetch-ssh-command
                      if [ -f .git/change-url ]; then
                        /usr/bin/git remote set-url origin ssh://git@replacement.example.invalid:2222/fixture.git || exit $?
                      fi
                      exit 0 ;;
                    ls-remote)
                      printf '%s\\n' "$GIT_SSH_COMMAND" > .git/probe-ssh-command
                      exit 0 ;;
                  esac
                done
                exec /usr/bin/git "$@"
                """.write(to: wrapper, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
                let preference = "auvgit.git.executablePath", previous = UserDefaults.standard.object(forKey: preference)
                UserDefaults.standard.set(wrapper.path, forKey: preference)
                defer {
                    if let previous { UserDefaults.standard.set(previous, forKey: preference) }
                    else { UserDefaults.standard.removeObject(forKey: preference) }
                }
                let credential = NetworkCredential.ssh(username: "git", privateKey: key, passphrase: "fixture")
                let outcome: FetchOperationOutcome
                if fetchAllHeads {
                    outcome = try await repository.fetchAllRemoteBranches(remote: "origin", credential: credential)
                } else {
                    let result = try await repository.runNetwork(.fetch, credential: credential, progress: { _ in })
                    outcome = try XCTUnwrap(result.fetchOutcome)
                }
                let fetchLease = try String(contentsOf: repository.url.appendingPathComponent(".git/fetch-ssh-command"), encoding: .utf8)
                let probe = repository.url.appendingPathComponent(".git/probe-ssh-command")
                if remoteChanges {
                    XCTAssertFalse(FileManager.default.fileExists(atPath: probe.path))
                    XCTAssertNotNil(outcome.upstreamCheckFailure)
                    XCTAssertNil(outcome.missingUpstream)
                } else {
                    XCTAssertEqual(try String(contentsOf: probe, encoding: .utf8), fetchLease)
                    XCTAssertNotNil(outcome.missingUpstream)
                }
                XCTAssertFalse(fetchLease.trimmingCharacters(in: .newlines).isEmpty)
                let launcher = fetchLease.trimmingCharacters(in: .whitespacesAndNewlines)
                XCTAssertFalse(FileManager.default.fileExists(atPath: String(launcher.dropFirst().dropLast())))
            }
        }
    }

    func testFetchAllKeepsExplicitSSHCredentialOffOtherRemotes() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let repository = f.repository
        _ = try await repository.workflowRead(["remote", "rename", "origin", "team=review"])
        _ = try await repository.workflowRead(["remote", "set-url", "team=review", "ssh://git@original.example.invalid/fixture.git"])
        _ = try await repository.workflowRead(["remote", "add", "other", f.root.appendingPathComponent("remote.git").path])
        _ = try await repository.workflowRead(["remote", "add", "ignored", f.root.appendingPathComponent("missing.git").path])
        _ = try await repository.workflowRead(["config", "remote.ignored.skipDefaultUpdate", "yes"])
        let key = f.root.appendingPathComponent("fixture-key")
        try Data("fixture".utf8).write(to: key)
        let wrapper = f.root.appendingPathComponent("git-wrapper")
        try """
        #!/bin/sh
        command=
        leased=no
        case "$GIT_SSH_COMMAND" in */auvgit-ssh-*/ssh.sh*) leased=yes ;; esac
        for arg in "$@"; do
          case "$arg" in
            fetch) command=fetch ;;
            --all)
              if [ "$command" = fetch ] && [ "$leased" = yes ]; then
                touch .git/unscoped-credential
                exit 0
              fi ;;
            team=review)
              if [ "$command" = fetch ] && [ "$leased" = yes ]; then
                touch .git/scoped-fetch
                exit 0
              fi ;;
            ls-remote) exit 0 ;;
          esac
        done
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let preference = "auvgit.git.executablePath", previous = UserDefaults.standard.object(forKey: preference)
        UserDefaults.standard.set(wrapper.path, forKey: preference)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: preference) }
            else { UserDefaults.standard.removeObject(forKey: preference) }
        }

        let credential = NetworkCredential.ssh(username: "git", privateKey: key, passphrase: "fixture")
        let result = try await repository.runNetwork(.fetch, credential: credential, progress: { _ in })
        let scopedFetch = repository.url.appendingPathComponent(".git/scoped-fetch")
        XCTAssertEqual(result.fetchOutcome?.addedBranches, ["other/dev"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: scopedFetch.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repository.url.appendingPathComponent(".git/unscoped-credential").path))

        try FileManager.default.removeItem(at: scopedFetch)
        _ = try await repository.workflowRead(["config", "remote.team=review.skipFetchAll", "yes"])
        let skipped = try await repository.runNetwork(.fetch, credential: credential, progress: { _ in })
        XCTAssertFalse(FileManager.default.fileExists(atPath: scopedFetch.path))
        XCTAssertNil(skipped.fetchOutcome?.missingUpstream)
    }
}
