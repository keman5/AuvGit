import XCTest
@testable import AuvGit
@testable import GitCore

@MainActor
final class HistoryPaginationTests: XCTestCase {
    func testPrefetchGateRequestsOncePerCommitCountNearTheEnd() {
        var gate = HistoryPaginationGate(prefetchDistance: 10)

        XCTAssertFalse(gate.shouldRequestMore(visibleIndex: 14, commitCount: 25, hasMore: true, isLoading: false))
        XCTAssertTrue(gate.shouldRequestMore(visibleIndex: 15, commitCount: 25, hasMore: true, isLoading: false))
        XCTAssertFalse(gate.shouldRequestMore(visibleIndex: 24, commitCount: 25, hasMore: true, isLoading: false))
        XCTAssertTrue(gate.shouldRequestMore(visibleIndex: 40, commitCount: 50, hasMore: true, isLoading: false))
    }

    func testPrefetchGateSuppressesLoadingAndTerminalStates() {
        var gate = HistoryPaginationGate(prefetchDistance: 10)

        XCTAssertFalse(gate.shouldRequestMore(visibleIndex: 20, commitCount: 25, hasMore: true, isLoading: true))
        XCTAssertFalse(gate.shouldRequestMore(visibleIndex: 20, commitCount: 25, hasMore: false, isLoading: false))
        XCTAssertFalse(gate.shouldRequestMore(visibleIndex: 0, commitCount: 0, hasMore: true, isLoading: false))
    }

    func testSwitchingRepositoriesRetainsLoadedHistoryDepthInMemory() async throws {
        let defaults = UserDefaults.standard
        let key = "preferences.historyPageSize"
        let previous = defaults.object(forKey: key)
        defaults.set(25, forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await makeRepository(first, commits: 30)
        try await makeRepository(second, commits: 1)

        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true)
        defer { store.closeTransientSession() }
        await store.open(first)
        XCTAssertEqual(store.commits.count, 25)
        let firstHead = try await GitRepository(url: first).workflowRevision("HEAD")
        XCTAssertEqual(store.graphHeadCommitID, firstHead)
        await store.loadHistory(reset: false)
        XCTAssertEqual(store.commits.count, 30)

        await store.open(second)
        XCTAssertEqual(store.commits.count, 1)
        let secondHead = try await GitRepository(url: second).workflowRevision("HEAD")
        XCTAssertEqual(store.graphHeadCommitID, secondHead)
        await store.open(first)

        XCTAssertEqual(store.commits.count, 30)
        XCTAssertEqual(store.graphHeadCommitID, firstHead)
        XCTAssertFalse(store.hasMore)
    }

    func testPaginationAfterFilterChangeStartsAtFirstMatchingCommit() async throws {
        let defaults = UserDefaults.standard, key = "preferences.historyPageSize"
        let previous = defaults.object(forKey: key)
        defaults.set(25, forKey: key)
        defer { defaults.set(previous, forKey: key) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await makeRepository(root, commits: 26)
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true)
        defer { store.closeTransientSession() }
        await store.open(root)
        XCTAssertEqual(store.commits.count, 25)
        XCTAssertTrue(store.hasMore)

        let original = store.commits
        try await whileReadingNextPage(in: root, store: store) {
            store.historySearch = "Commit 0"
        }
        XCTAssertEqual(store.commits, original)
        XCTAssertFalse(store.loadingHistory)

        await store.loadHistory(reset: false)

        XCTAssertEqual(store.commits.map(\.subject), ["Commit 0"])
        XCTAssertFalse(store.hasMore)
    }

    private func whileReadingNextPage(in root: URL, store: RepositoryStore, change: () async throws -> Void) async throws {
        let wrapper = root.appendingPathComponent(".git/git-wrapper")
        try """
        #!/bin/sh
        case " $* " in
            *" log "*" --skip=25 "*)
                touch .git/page-started
                while [ ! -f .git/release-page ]; do sleep 0.01; done ;;
        esac
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let executableKey = "auvgit.git.executablePath"
        let defaults = UserDefaults.standard
        let previousExecutable = defaults.object(forKey: executableKey)
        defaults.set(wrapper.path, forKey: executableKey)
        let release = root.appendingPathComponent(".git/release-page")
        defer {
            try? Data().write(to: release)
            defaults.set(previousExecutable, forKey: executableKey)
        }
        let page = Task { await store.loadHistory(reset: false) }
        let started = root.appendingPathComponent(".git/page-started").path
        let deadline = ContinuousClock.now + .seconds(4)
        while !FileManager.default.fileExists(atPath: started), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started))
        try await change()
        try Data().write(to: release)
        _ = await page.value
    }

    func testPaginationRestartsAfterExternalCommitMovesTheBranch() async throws {
        let defaults = UserDefaults.standard, key = "preferences.historyPageSize"
        let previous = defaults.object(forKey: key)
        defaults.set(25, forKey: key)
        defer { defaults.set(previous, forKey: key) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await makeRepository(root, commits: 27)
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true)
        defer { store.closeTransientSession() }
        await store.open(root)
        XCTAssertEqual(store.commits.first?.subject, "Commit 26")
        XCTAssertEqual(store.commits.count, 25)
        store.setApplicationActive(false)

        _ = try await GitProcess.run(at: root, arguments: ["commit", "--allow-empty", "-m", "External commit"])
        let restarted = await store.loadHistory(reset: false)
        XCTAssertTrue(restarted, store.error ?? "No page was published")

        let repository = try XCTUnwrap(store.repository)
        let expected = try await repository.log(limit: 25, ref: "HEAD", firstParent: true)
        XCTAssertEqual(store.commits.map(\.hash), expected.map(\.hash))
        XCTAssertEqual(store.commits.first?.subject, "External commit")
        XCTAssertTrue(store.hasMore)

        try await whileReadingNextPage(in: root, store: store) {
            _ = try await GitProcess.run(at: root, arguments: ["commit", "--allow-empty", "-m", "Commit while reading"])
        }
        let latest = try await repository.log(limit: 25, ref: "HEAD", firstParent: true)
        XCTAssertEqual(store.commits.map(\.hash), latest.map(\.hash))
        XCTAssertEqual(store.graphHeadCommitID, latest.first?.hash)

        let appended = await store.loadHistory(reset: false)
        XCTAssertTrue(appended, store.error ?? "No page was published")
        let complete = try await repository.log(ref: "HEAD", firstParent: true)
        XCTAssertEqual(store.commits.map(\.hash), complete.map(\.hash))
        XCTAssertFalse(store.hasMore)
    }

    func testRecyclablePaginationRestartsWhenOnlyReflogChanges() async throws {
        let defaults = UserDefaults.standard, key = "preferences.historyPageSize"
        let previous = defaults.object(forKey: key)
        defaults.set(25, forKey: key)
        defer { defaults.set(previous, forKey: key) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await makeRepository(root, commits: 1)
        _ = try await GitProcess.run(at: root, arguments: ["switch", "-c", "discarded"])
        for index in 0..<26 {
            _ = try await GitProcess.run(at: root, arguments: ["commit", "--allow-empty", "-m", "Discarded \(index)"])
        }
        _ = try await GitProcess.run(at: root, arguments: ["switch", "main"])
        _ = try await GitProcess.run(at: root, arguments: ["branch", "-D", "discarded"])

        let store = RepositoryStore(persistsSession: false, usesCheckedHistoryScope: true)
        defer { store.closeTransientSession() }
        await store.open(root)
        store.setApplicationActive(false)
        store.checkedHistoryRefs = [HistoryBranchScope.recyclable]
        let loaded = await store.loadHistory(reset: true)
        XCTAssertTrue(loaded)
        XCTAssertEqual(store.commits.count, 25)
        XCTAssertTrue(store.hasMore)
        let repository = try XCTUnwrap(store.repository)
        let refs = try await repository.historyReferenceState()

        _ = try await GitProcess.run(at: root, arguments: ["reflog", "expire", "--expire=all", "--expire-unreachable=all", "HEAD"])
        let unchangedRefs = try await repository.historyReferenceState()
        XCTAssertEqual(unchangedRefs, refs)
        let restarted = await store.loadHistory(reset: false)
        XCTAssertTrue(restarted)
        XCTAssertTrue(store.commits.isEmpty)
        XCTAssertFalse(store.hasMore)
    }

    func testAutomaticRefreshUpdatesRecyclableHistoryWithNoMorePages() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await makeRepository(root, commits: 2)
        _ = try await GitProcess.run(at: root, arguments: ["reset", "--hard", "HEAD^"])
        let defaults = UserDefaults.standard, key = "preferences.backgroundRefresh"
        let previous = defaults.object(forKey: key)
        defaults.set(false, forKey: key)
        defer { defaults.set(previous, forKey: key) }
        let store = RepositoryStore(persistsSession: false, usesCheckedHistoryScope: true)
        defer { store.closeTransientSession() }
        await store.open(root)
        await store.cancelBackgroundRepositorySync()
        store.checkedHistoryRefs = [HistoryBranchScope.recyclable]
        let loaded = await store.loadHistory(reset: true)
        XCTAssertTrue(loaded)
        XCTAssertEqual(store.commits.map(\.subject), ["Commit 1"])
        XCTAssertFalse(store.hasMore)

        let repository = try XCTUnwrap(store.repository)
        let before = try await repository.changeState(files: repository.status())
        _ = try await GitProcess.run(at: root, arguments: ["reflog", "expire", "--expire=all", "--expire-unreachable=all", "HEAD", "refs/heads/main"])
        let after = try await repository.changeState(files: repository.status())
        XCTAssertEqual(after.history, before.history)
        await store.refreshIfChanged()

        XCTAssertTrue(store.commits.isEmpty)
        XCTAssertFalse(store.hasMore)
    }

    private func makeRepository(_ url: URL, commits: Int) async throws {
        for arguments in [
            ["init", "-b", "main"],
            ["config", "user.name", "Test"],
            ["config", "user.email", "test@example.invalid"],
            ["config", "commit.gpgsign", "false"]
        ] {
            _ = try await GitProcess.run(at: url, arguments: arguments)
        }
        for index in 0..<commits {
            _ = try await GitProcess.run(at: url, arguments: ["commit", "--allow-empty", "-m", "Commit \(index)"])
        }
    }
}
