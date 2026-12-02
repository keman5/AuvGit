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
        await store.loadHistory(reset: false)
        XCTAssertEqual(store.commits.count, 30)

        await store.open(second)
        XCTAssertEqual(store.commits.count, 1)
        await store.open(first)

        XCTAssertEqual(store.commits.count, 30)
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
        store.historySearch = "Commit 0"
        try Data().write(to: release)
        await page.value
        XCTAssertEqual(store.commits, original)
        XCTAssertFalse(store.loadingHistory)

        await store.loadHistory(reset: false)

        XCTAssertEqual(store.commits.map(\.subject), ["Commit 0"])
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
