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

    func testNewProjectFetchesImmediatelyWithBackgroundRefreshDisabled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = "preferences.backgroundRefresh", previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        defer { if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        let remote = root.appendingPathComponent("remote.git"), producer = root.appendingPathComponent("producer"), local = root.appendingPathComponent("local")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", remote.path])
        _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, producer.path])
        for args in [["config", "user.name", "Test"], ["config", "user.email", "test@example.invalid"], ["commit", "--allow-empty", "-m", "base"], ["push", "origin", "HEAD"]] {
            _ = try await GitProcess.run(at: producer, arguments: args)
        }
        _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, local.path])
        _ = try await GitProcess.run(at: producer, arguments: ["commit", "--allow-empty", "-m", "incoming"])
        _ = try await GitProcess.run(at: producer, arguments: ["push", "origin", "HEAD"])
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true)
        defer { store.closeTransientSession() }
        await store.open(local)
        for _ in 0..<300 {
            if store.sidebarState.syncStates[local.path]?.behind == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await store.cancelBackgroundRepositorySync()
        XCTAssertEqual(store.sidebarState.syncStates[local.path]?.behind, 1)
        XCTAssertEqual(store.commits.first?.subject, "incoming")
    }

    func testIncomingHistoryStaysAboveNewerLocalCommitsAcrossPages() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = root.appendingPathComponent("remote.git"), producer = root.appendingPathComponent("producer"), local = root.appendingPathComponent("local")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", remote.path])
        _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, producer.path])
        for args in [["config", "user.name", "Test"], ["config", "user.email", "test@example.invalid"], ["commit", "--allow-empty", "-m", "base"], ["push", "origin", "HEAD"]] {
            _ = try await GitProcess.run(at: producer, arguments: args)
        }
        _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, local.path])
        for index in 0..<26 {
            _ = try await GitProcess.run(at: producer, arguments: ["commit", "--allow-empty", "-m", "incoming-\(index)"], environmentOverrides: ["GIT_AUTHOR_DATE": "2020-01-01T12:00:00Z", "GIT_COMMITTER_DATE": "2020-01-01T12:00:00Z"])
        }
        _ = try await GitProcess.run(at: producer, arguments: ["push", "origin", "HEAD"])
        for args in [["config", "user.name", "Test"], ["config", "user.email", "test@example.invalid"], ["commit", "--allow-empty", "-m", "newer-local"]] {
            _ = try await GitProcess.run(at: local, arguments: args)
        }
        let repo = GitRepository(url: local)
        try await repo.backgroundFetch()
        let key = "preferences.historyPageSize", previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(25, forKey: key)
        defer { if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true)
        defer { store.closeTransientSession() }
        store.repository = repo; store.repositoryURL = repo.url
        await store.refresh()
        XCTAssertEqual(store.commits.first?.subject, "incoming-25")
        XCTAssertTrue(store.hasMore)
        await store.loadHistory(reset: false)
        XCTAssertEqual(store.commits.prefix(26).map(\.subject), (0..<26).reversed().map { "incoming-\($0)" })
        XCTAssertEqual(store.commits.dropFirst(26).map(\.subject), ["newer-local", "base"])
        XCTAssertEqual(Set(store.commits.map(\.hash)).count, store.commits.count)
        XCTAssertFalse(store.hasMore)
    }

    func testBackgroundSweepRefreshesActiveAndUnselectedProjectsWithoutChangingWorktree() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionKeys = ["repositorySession.v1", "repositorySession.v1.backup", "repositorySession.v1.corrupt"]
        let savedSession = sessionKeys.map { UserDefaults.standard.object(forKey: $0) }
        defer {
            for (key, value) in zip(sessionKeys, savedSession) {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        let key = "preferences.backgroundRefresh", previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer { if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        let remote = root.appendingPathComponent("remote.git"), producer = root.appendingPathComponent("producer")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", remote.path])
        _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, producer.path])
        _ = try await GitProcess.run(at: producer, arguments: ["config", "user.name", "Test"])
        _ = try await GitProcess.run(at: producer, arguments: ["config", "user.email", "test@example.com"])
        try "base\n".write(to: producer.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        _ = try await GitProcess.run(at: producer, arguments: ["add", "."])
        _ = try await GitProcess.run(at: producer, arguments: ["commit", "-m", "base"])
        _ = try await GitProcess.run(at: producer, arguments: ["push", "origin", "HEAD"])
        let paths = [root.appendingPathComponent("active"), root.appendingPathComponent("unselected")]
        for path in paths { _ = try await GitProcess.run(at: root, arguments: ["clone", remote.path, path.path]) }
        let heads = try await paths.asyncHeads()
        for path in paths { try "dirty\n".write(to: path.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8) }
        try "remote change\n".write(to: producer.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        _ = try await GitProcess.run(at: producer, arguments: ["commit", "-am", "remote change"])
        _ = try await GitProcess.run(at: producer, arguments: ["push", "origin", "HEAD"])
        let store = RepositoryStore()
        store.sidebarState.recentPaths = paths.map(\.path); store.openRepositories = [paths[0].path]
        store.repository = GitRepository(url: paths[0]); store.repositoryURL = store.repository?.url
        let projects = WorkspaceProjects(initial: store)
        defer { withExtendedLifetime(projects) {} }
        await store.open(paths[1])
        let selected = projects.active
        defer { selected.closeTransientSession() }
        await store.cancelBackgroundRepositorySync()
        store.nextRemoteSync = [:]
        store.refreshRecentRepositoryStates(now: Date().addingTimeInterval(30))
        for _ in 0..<500 {
            if paths.allSatisfy({ store.sidebarState.syncStates[$0.path]?.behind == 1 && selected.sidebarState.syncStates[$0.path]?.behind == 1 }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await store.cancelBackgroundRepositorySync()
        for path in paths {
            XCTAssertEqual(store.sidebarState.syncStates[path.path]?.behind, 1)
            XCTAssertEqual(store.sidebarState.changeCounts[path.path], 1)
            XCTAssertEqual(selected.sidebarState.syncStates[path.path]?.behind, 1, "Every project sidebar must receive fetched state")
            XCTAssertEqual(selected.sidebarState.changeCounts[path.path], 1)
            XCTAssertEqual(try String(contentsOf: path.appendingPathComponent("file.txt"), encoding: .utf8), "dirty\n")
            XCTAssertNotNil(store.nextRemoteSync[path.path])
        }
        let after = try await paths.asyncHeads()
        XCTAssertEqual(heads, after)
        XCTAssertFalse(store.isBusy)
        XCTAssertEqual(store.commits.first?.subject, "remote change", "A successful background fetch must put incoming commits at the top of active history")
        XCTAssertTrue(store.commits.contains { $0.subject == "base" })
        var dates = store.nextRemoteSync
        store.refreshRecentRepositoryStates(now: Date().addingTimeInterval(31))
        try await Task.sleep(nanoseconds: 200_000_000)
        await store.cancelBackgroundRepositorySync()
        XCTAssertEqual(store.nextRemoteSync, dates, "Local checks must not fetch before the per-project deadline")
        let busyProject = RepositoryStore(persistsSession: false)
        busyProject.repositoryURL = paths[0]
        busyProject.isBusy = true
        store.refreshRecentRepositoryStates(now: Date().addingTimeInterval(200))
        for _ in 0..<500 {
            if store.nextRemoteSync[paths[1].path] != dates[paths[1].path] { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await store.cancelBackgroundRepositorySync()
        XCTAssertEqual(store.nextRemoteSync[paths[0].path], dates[paths[0].path])
        XCTAssertNotEqual(store.nextRemoteSync[paths[1].path], dates[paths[1].path], "A busy project cannot starve other projects")
        busyProject.isBusy = false; busyProject.closeTransientSession()
        dates = store.nextRemoteSync
        let transient = RepositoryStore(persistsSession: false)
        transient.isBusy = true
        store.refreshRecentRepositoryStates(now: Date().addingTimeInterval(400))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(store.nextRemoteSync, dates, "Writes in a Log window must stop the main window sweep")
        transient.isBusy = false; transient.closeTransientSession()
        // One broken remote must back off without starving another valid remote.
        _ = try await GitProcess.run(at: paths[0], arguments: ["remote", "add", "aaa-broken", root.appendingPathComponent("missing.git").path])
        store.nextRemoteSync = [:]
        store.refreshRecentRepositoryStates(now: Date().addingTimeInterval(401))
        for _ in 0..<500 {
            if store.nextRemoteSync.count == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await store.cancelBackgroundRepositorySync()
        XCTAssertGreaterThan(store.nextRemoteSync[paths[0].path]!.timeIntervalSinceNow, 290)
        XCTAssertLessThan(store.nextRemoteSync[paths[1].path]!.timeIntervalSinceNow, 151)
        XCTAssertEqual(store.sidebarState.syncStates[paths[0].path]?.behind, 1)

        // A transient window joins the main window fetch before writing.
        let wrapper = root.appendingPathComponent("test-git"), started = root.appendingPathComponent("fetch-started")
        try """
        #!/bin/sh
        for arg in "$@"; do
            if [ "$arg" = "ls-remote" ]; then
                trap '' TERM
                touch '\(started.path)'
                sleep 30
            fi
        done
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let executableKey = "auvgit.git.executablePath", previousExecutable = UserDefaults.standard.object(forKey: "auvgit.git.executablePath")
        UserDefaults.standard.set(wrapper.path, forKey: executableKey)
        defer { if let previousExecutable { UserDefaults.standard.set(previousExecutable, forKey: executableKey) } else { UserDefaults.standard.removeObject(forKey: executableKey) } }
        store.nextRemoteSync = [:]
        store.refreshRecentRepositoryStates(now: Date().addingTimeInterval(800))
        for _ in 0..<500 {
            if FileManager.default.fileExists(atPath: started.path) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path))
        let cancellingWindow = RepositoryStore(persistsSession: false)
        cancellingWindow.repositoryURL = paths[0]
        cancellingWindow.repository = GitRepository(url: paths[0])
        var joined = false
        let preflight = expectation(description: "Local preflight does not wait for background shutdown")
        cancellingWindow.checkNetworkPreflight(.push) { hint in
            XCTAssertNotNil(hint)
            XCTAssertFalse(joined, "The local hint must arrive before the canceled network process finishes")
            preflight.fulfill()
        }
        let cancellationStart = Date()
        let joining = Task {
            await cancellingWindow.cancelBackgroundRepositorySync()
            joined = true
        }
        await fulfillment(of: [preflight], timeout: 3)
        let wrote = await cancellingWindow.performRepositoryContextOperation("Test", path: paths[0].path) { _ in
            XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(cancellationStart), 0.4, "Foreground writes must wait for the TERM-resistant background process")
        }
        XCTAssertTrue(wrote)
        await joining.value
        XCTAssertLessThan(Date().timeIntervalSince(cancellationStart), 3)
        XCTAssertTrue(store.nextRemoteSync.isEmpty, "Cancellation must not mark the fetch fresh or failed")
        cancellingWindow.isBusy = false; cancellingWindow.closeTransientSession()
    }
}
private extension Array where Element == URL {
    func asyncHeads() async throws -> [String] {
        var heads: [String] = []
        for path in self { heads.append(try await GitProcess.run(at: path, arguments: ["rev-parse", "HEAD"]).text) }
        return heads
    }
}
