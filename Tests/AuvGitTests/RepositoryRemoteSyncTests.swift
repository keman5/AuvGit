import Combine
import XCTest
@testable import AuvGit
@testable import GitCore

@MainActor
final class RepositoryRemoteSyncTests: XCTestCase {
    func testCancellingImmediateFetchKeepsTheProjectQueuedForRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = root.appendingPathComponent("remote.git")
        let local = root.appendingPathComponent("local")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", "-b", "main", remote.path])
        _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, local.path])
        let wrapper = root.appendingPathComponent("test-git")
        try """
        #!/bin/sh
        for arg in "$@"; do
            if [ "$arg" = ls-remote ]; then
                if mkdir .git/first-request 2>/dev/null; then sleep 10; fi
                touch .git/fetch-completed
            fi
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

        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        store.openRepositories = [local.path]
        store.refreshRecentRepositoryStates(addedPaths: [local.path])
        let started = local.appendingPathComponent(".git/first-request")
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !FileManager.default.fileExists(atPath: started.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path))
        await store.cancelBackgroundRepositorySync()
        XCTAssertNil(store.nextRemoteSync[local.path])

        store.refreshRecentRepositoryStates()
        let recovered = ContinuousClock.now.advanced(by: .seconds(3))
        while store.nextRemoteSync[local.path] == nil, ContinuousClock.now < recovered {
            try await Task.sleep(for: .milliseconds(10))
        }
        await store.cancelBackgroundRepositorySync()
        XCTAssertTrue(FileManager.default.fileExists(atPath: local.appendingPathComponent(".git/fetch-completed").path))
        XCTAssertNotNil(store.nextRemoteSync[local.path])
    }

    func testMainWindowCommitAndPushRefreshAlreadyOpenLogWithoutBackgroundPolling() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = root.appendingPathComponent("remote.git")
        let local = root.appendingPathComponent("local")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", "-b", "main", remote.path])
        _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, local.path])
        for arguments in [
            ["config", "user.name", "Test"], ["config", "user.email", "test@example.invalid"],
            ["config", "commit.gpgSign", "false"],
            ["commit", "--allow-empty", "-m", "base"], ["push", "-u", "origin", "main"]
        ] {
            _ = try await GitProcess.run(at: local, arguments: arguments)
        }
        let main = RepositoryStore()
        let log = RepositoryStore(persistsSession: false, usesCheckedHistoryScope: true)
        defer { log.closeTransientSession() }
        for store in [main, log] {
            store.setApplicationActive(false)
            store.repository = GitRepository(url: local)
            store.repositoryURL = store.repository?.url
            await store.refresh()
        }
        let repository = try XCTUnwrap(main.repository)
        let base = try await repository.workflowRevision("HEAD")
        XCTAssertEqual(log.commits.first?.hash, base)
        XCTAssertEqual(log.localUnpushedCommitHashes, [])

        // Receive the same repository notification as the Log window without opening a window.
        var logRefresh: Task<Void, Never>?
        let observation = NotificationCenter.default.publisher(for: .auvGitWorktreeChanged).sink { event in
            guard let url = event.object as? URL, RepositoryLocation.matches(url, local) else { return }
            logRefresh = Task { await log.refreshAfterRepositoryChange(at: url) }
        }
        defer { observation.cancel() }
        func waitForLogRefresh(_ action: String) async throws {
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline && logRefresh == nil {
                try await Task.sleep(for: .milliseconds(15))
            }
            let refresh = try XCTUnwrap(logRefresh, "\(action) must notify the already open Log window")
            await refresh.value
            logRefresh = nil
        }

        try Data("local change".utf8).write(to: local.appendingPathComponent("change.txt"))
        try await repository.stage(paths: ["change.txt"])
        await main.refresh()
        main.commitMessage = "Outgoing local commit"
        XCTAssertTrue(main.canCommit)
        main.commit()
        try await waitForLogRefresh("Commit")

        let outgoing = try await repository.workflowRevision("HEAD")
        let upstream = try await repository.workflowRevision("@{upstream}")
        XCTAssertNotEqual(outgoing, base)
        XCTAssertEqual(upstream, base)
        XCTAssertEqual(log.commits.first?.hash, outgoing)
        XCTAssertEqual(log.localUnpushedCommitHashes, [outgoing])
        log.selectedCommit = outgoing

        XCTAssertTrue(main.operation("Push") { try await $0.push() })
        try await waitForLogRefresh("Push")
        let published = try await GitProcess.run(at: root, arguments: ["--git-dir", remote.path, "rev-parse", "refs/heads/main"]).text
        XCTAssertEqual(published.trimmingCharacters(in: .newlines), outgoing)
        XCTAssertNil(main.error, main.operationLog.filter { $0.error != nil }.prefix(4).map { $0.command }.joined(separator: "\n"))
        XCTAssertEqual(main.localUnpushedCommitHashes, [])
        XCTAssertEqual(log.localUnpushedCommitHashes, [])
        XCTAssertEqual(log.selectedCommit, outgoing)
    }

    func testConfiguredRemoteSurvivesOpeningAndRefreshWithoutTrackingRefs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitProcess.run(at: root, arguments: ["init", "-b", "main"])
        // An empty local remote has no tracking refs to discover or fetch.
        let remote = root.appendingPathComponent("remote.git")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", remote.path])
        _ = try await GitProcess.run(at: root, arguments: ["remote", "add", "origin", remote.path])
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        await store.open(root)
        await store.cancelBackgroundRepositorySync()
        XCTAssertNotNil(store.repository)
        XCTAssertFalse(store.branches.contains(where: \.isRemote))
        XCTAssertEqual(store.remoteNames, ["origin"], "Opening copies the prepared remote configuration into the visible store")
        _ = try await GitProcess.run(at: root, arguments: ["remote", "add", "upstream", remote.path])
        await store.refreshIfChanged()
        XCTAssertEqual(store.remoteNames, ["origin", "upstream"], "Config-only changes must invalidate metadata")
        _ = try await GitProcess.run(at: root, arguments: ["remote", "remove", "origin"])
        await store.refreshIfChanged()
        XCTAssertEqual(store.remoteNames, ["upstream"])
    }

    func testSlowRemotePublishesKnownUpdatesFirstAndFinishesWhenAppLosesFocus() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = root.appendingPathComponent("remote.git"), producer = root.appendingPathComponent("producer")
        let slow = root.appendingPathComponent("slow"), ready = root.appendingPathComponent("ready")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", remote.path])
        _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, producer.path])
        for args in [["config", "user.name", "Test"], ["config", "user.email", "test@example.invalid"],
                     ["commit", "--allow-empty", "-m", "base"], ["push", "origin", "HEAD"]] {
            _ = try await GitProcess.run(at: producer, arguments: args)
        }
        for path in [slow, ready] { _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, path.path]) }
        _ = try await GitProcess.run(at: producer, arguments: ["commit", "--allow-empty", "-m", "incoming"])
        _ = try await GitProcess.run(at: producer, arguments: ["push", "origin", "HEAD"])
        _ = try await GitProcess.run(at: ready, arguments: ["fetch", "origin"])
        let wrapper = root.appendingPathComponent("test-git"), started = root.appendingPathComponent("started")
        let resume = root.appendingPathComponent("resume")
        try """
        #!/bin/sh
        for arg in "$@"; do
            if [ "$arg" = "ls-remote" ] && [ "${PWD##*/}" = slow ]; then
                touch '\(started.path)'
                while [ ! -f '\(resume.path)' ]; do sleep 0.02; done
            fi
        done
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let key = "auvgit.git.executablePath", previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(wrapper.path, forKey: key)
        defer { if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        store.sidebarState.recentPaths = [slow.path, ready.path]
        store.refreshRecentRepositoryStates(addedPaths: [slow.path, ready.path])
        let deadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: started.path), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path))
        XCTAssertEqual(store.sidebarState.checkingRemotePath, slow.path)
        XCTAssertEqual(store.sidebarState.syncStates[ready.path]?.behind, 1,
            "A project with known incoming commits must appear before any slow remote check completes")
        store.setApplicationActive(false)
        try Data().write(to: resume)
        let completed = Date().addingTimeInterval(5)
        while store.sidebarState.remoteChecks[ready.path] == nil, Date() < completed {
            try await Task.sleep(for: .milliseconds(10))
        }
        await store.cancelBackgroundRepositorySync()
        XCTAssertEqual(store.sidebarState.syncStates[slow.path]?.behind, 1, "Fetch must update the sidebar even after losing focus")
        XCTAssertEqual(store.sidebarState.syncStates[ready.path]?.behind, 1)
        XCTAssertEqual(store.sidebarState.remoteChecks[slow.path]?.succeeded, true)
        XCTAssertEqual(store.sidebarState.remoteChecks[ready.path]?.succeeded, true, "An unchanged remote still shows that it was checked")
        XCTAssertNil(store.sidebarState.checkingRemotePath)
    }
}
