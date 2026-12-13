import XCTest
import Combine
@testable import AuvGit
@testable import GitCore

@MainActor
final class HistorySelectionIntegrationTests: XCTestCase {
    func testHistoryFileRefreshKeepsLatestSelectionWhileGitIsBlocked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for args in [["init", "-b", "main"], ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                     "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "Base"]] {
            _ = try await GitProcess.run(at: root, arguments: args)
        }
        let repository = GitRepository(url: root)
        for path in ["first.txt", "second.txt"] {
            try Data("content of \(path)\n".utf8).write(to: root.appendingPathComponent(path))
        }
        try await repository.stage(paths: ["first.txt", "second.txt"])
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: false)
        defer { store.closeTransientSession() }
        store.repository = repository
        store.repositoryURL = root
        store.mode = "history"
        store.selectedCommit = HistoryEndpoint.index.id
        await store.loadCommitFiles()
        XCTAssertEqual(store.selectedCommitPath, "first.txt")

        let wrapper = root.appendingPathComponent(".git/git-wrapper")
        try """
        #!/bin/sh
        case " $* " in
            *" status "*)
                touch .git/status-started
                while [ ! -f .git/release-status ]; do sleep 0.01; done ;;
        esac
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let key = "auvgit.git.executablePath"
        let defaults = UserDefaults.standard, previous = defaults.object(forKey: key)
        defaults.set(wrapper.path, forKey: key)
        let release = root.appendingPathComponent(".git/release-status")
        defer {
            try? Data().write(to: release)
            defaults.set(previous, forKey: key)
        }
        let refresh = Task { await store.loadCommitFiles() }
        let started = root.appendingPathComponent(".git/status-started").path
        let deadline = ContinuousClock.now + .seconds(3)
        while !FileManager.default.fileExists(atPath: started), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started))
        XCTAssertEqual(store.commitFiles.map(\.path), ["first.txt", "second.txt"])
        XCTAssertEqual(store.selectedCommitPath, "first.txt")
        store.selectedCommitPath = "second.txt"
        try Data().write(to: release)
        await refresh.value

        XCTAssertEqual(store.selectedCommitPath, "second.txt")
        XCTAssertTrue(store.diffText.contains("+content of second.txt"))
    }

    func testFullLogTwoCommitAndVirtualSelectionRetainsComparisonAcrossRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("journal-range-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for args in [["init", "-b", "main"], ["config", "user.name", "Test"], ["config", "user.email", "test@example.invalid"], ["config", "commit.gpgsign", "false"]] {
            _ = try await GitProcess.run(at: root, arguments: args)
        }
        let repository = GitRepository(url: root)
        try "old\n".write(to: root.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try await repository.stage(paths: ["file"]); try await repository.commit(message: "base")
        let base = try await repository.workflowRevision("HEAD")
        try "new\n".write(to: root.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try await repository.stage(paths: ["file"]); try await repository.commit(message: "tip")
        let tip = try await repository.workflowRevision("HEAD")
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: false)
        defer { store.closeTransientSession() }
        store.repository = repository; store.repositoryURL = root
        store.commits = try await repository.log(); store.mode = "history"
        store.selectedPaths = ["untouched-workspace-selection"]
        let loaded = expectation(description: "journal files loaded")
        let observation = store.historyState.commitFilesChanged.prepend(store.commitFiles).filter { !$0.isEmpty }.first().sink { _ in loaded.fulfill() }
        store.selectHistoryRows([base, tip])
        await fulfillment(of: [loaded], timeout: 5)
        withExtendedLifetime(observation) {}
        XCTAssertEqual(store.mode, "history")
        XCTAssertTrue(store.isHistoryDiff)
        XCTAssertEqual(store.selectedPaths, ["untouched-workspace-selection"])
        XCTAssertEqual(store.commitFiles.map(\.path), ["file"])
        XCTAssertEqual(store.historyComparisonTarget(for: "file"), .between(from: .commit(base), to: .commit(tip), path: "file"))
        await store.loadDiff()
        XCTAssertTrue(store.diffText.contains("-old")); XCTAssertTrue(store.diffText.contains("+new"))
        XCTAssertFalse(store.canMutateDisplayedDiff)
        store.reverseHistoryComparison()
        let reversed = expectation(description: "reversed journal files loaded")
        let reverseObservation = store.historyState.commitFilesChanged.prepend(store.commitFiles).filter { !$0.isEmpty }.first().sink { _ in reversed.fulfill() }
        await fulfillment(of: [reversed], timeout: 5)
        withExtendedLifetime(reverseObservation) {}
        XCTAssertEqual(store.historyComparisonTarget(for: "file"), .between(from: .commit(tip), to: .commit(base), path: "file"))
        store.selectHistoryRows([base, tip])
        XCTAssertEqual(store.historyComparisonTarget(for: "file"), .between(from: .commit(tip), to: .commit(base), path: "file"))

        try "working edit\n".write(to: root.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        store.selectHistoryRows([HistoryEndpoint.index.id, HistoryEndpoint.workingTree.id])
        let localRange = expectation(description: "local comparison range resolved")
        let localObservation = store.selectionState.historyComparisonRangeChanged.prepend(store.historyComparisonRange).compactMap { $0 }.first().sink { _ in localRange.fulfill() }
        await fulfillment(of: [localRange], timeout: 5)
        withExtendedLifetime(localObservation) {}
        await store.refresh()
        XCTAssertEqual(store.selectedHistoryIDs, [HistoryEndpoint.index.id, HistoryEndpoint.workingTree.id])
        XCTAssertTrue(store.isHistoryDiff)
        store.selectedCommitPath = "file"
        try "new untracked\n".write(to: root.appendingPathComponent("new-file"), atomically: true, encoding: .utf8)
        await store.refreshFileStatus()
        XCTAssertTrue(store.commitFiles.contains { $0.path == "new-file" })
        XCTAssertEqual(store.selectedCommitPath, "file")
        XCTAssertTrue(store.isHistoryDiff)
        try await repository.stage(paths: ["file", "new-file"])
        try await repository.commit(message: "new HEAD")
        await store.refresh()
        XCTAssertEqual(store.selectedHistoryIDs, [HistoryEndpoint.index.id, HistoryEndpoint.workingTree.id])
        XCTAssertTrue(store.isHistoryDiff)
    }

    func testCheckedScopeLogRejectsVirtualRowsAndRestoresOnlyCommitSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("log-selection-" + UUID().uuidString)
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("log-other-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: other) }
        for directory in [root, other] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for args in [["init", "-b", "main"], ["config", "user.name", "Test"], ["config", "user.email", "test@example.invalid"], ["config", "commit.gpgsign", "false"]] {
                _ = try await GitProcess.run(at: directory, arguments: args)
            }
        }
        let repository = GitRepository(url: root)
        try "base\n".write(to: root.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try await repository.stage(paths: ["file"]); try await repository.commit(message: "base")
        let hash = try await repository.workflowRevision("HEAD")
        let store = RepositoryStore(persistsSession: false, usesCheckedHistoryScope: true)
        defer { store.closeTransientSession() }
        await store.open(root, promptsIfUnavailable: false)
        XCTAssertTrue(store.historyVirtualRows.isEmpty)
        store.selectHistoryRows([hash, HistoryEndpoint.workingTree.id])
        XCTAssertEqual(store.selectedHistoryIDs, [hash])
        // Simulate a log cache from the old virtual-row presentation.
        store.selectedHistoryIDs = [hash, HistoryEndpoint.workingTree.id]
        store.selectedCommit = HistoryEndpoint.workingTree.id
        store.historyComparisonRange = HistoryComparisonRange(from: .commit(hash), to: .workingTree)
        store.diffText = "legacy virtual comparison"
        await store.open(other, promptsIfUnavailable: false)
        await store.open(root, promptsIfUnavailable: false)
        XCTAssertEqual(store.selectedHistoryIDs, [hash])
        XCTAssertEqual(store.selectedCommit, hash)
        XCTAssertNil(store.historyComparisonRange)
        XCTAssertNotEqual(store.diffText, "legacy virtual comparison")
        XCTAssertTrue(store.historyVirtualRows.isEmpty)
    }

    func testMainJournalSelectionAndRestoredLegacyStatePreserveWorkspacePreview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("journal-workspace-" + UUID().uuidString)
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("journal-other-" + UUID().uuidString)
        for directory in [root, other] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for args in [["init", "-b", "main"], ["config", "user.name", "Test"], ["config", "user.email", "test@example.invalid"], ["config", "commit.gpgsign", "false"]] {
                _ = try await GitProcess.run(at: directory, arguments: args)
            }
        }
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: other) }
        let repository = GitRepository(url: root)
        try "old\n".write(to: root.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try await repository.stage(paths: ["file"]); try await repository.commit(message: "base")
        let base = try await repository.workflowRevision("HEAD")
        try "new\n".write(to: root.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try await repository.stage(paths: ["file"]); try await repository.commit(message: "tip")
        let tip = try await repository.workflowRevision("HEAD")
        try "uncommitted\n".write(to: root.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true)
        defer { store.closeTransientSession() }
        await store.open(root, promptsIfUnavailable: false)
        store.selectedPaths = ["file"]
        await store.loadDiff()
        let workspacePatch = store.diffText
        XCTAssertTrue(workspacePatch.contains("+uncommitted"))
        store.selectJournalRows([base, tip])
        XCTAssertEqual(store.selectedHistoryIDs, [base, tip])
        XCTAssertEqual(store.selectedPaths, ["file"])
        XCTAssertEqual(store.diffText, workspacePatch)
        XCTAssertFalse(store.isHistoryDiff)
        XCTAssertFalse(store.displaysHistorySelection)
        XCTAssertNil(store.historyComparisonRange)
        XCTAssertTrue(store.commitFiles.isEmpty)
        XCTAssertTrue(store.historyVirtualRows.isEmpty)
        store.selectHistoryRows([HistoryEndpoint.workingTree.id, tip])
        XCTAssertEqual(store.selectedHistoryIDs, [tip])
        XCTAssertEqual(store.diffText, workspacePatch)

        // Simulate a repository cache produced by the earlier journal UI.
        store.selectedHistoryIDs = [HistoryEndpoint.workingTree.id, tip]
        store.selectedCommit = HistoryEndpoint.workingTree.id
        store.displaysHistorySelection = true
        store.historyComparisonRange = HistoryComparisonRange(from: .commit(tip), to: .workingTree)
        store.diffText = "legacy historical comparison"
        await store.open(other, promptsIfUnavailable: false)
        await store.open(root, promptsIfUnavailable: false)
        XCTAssertFalse(store.displaysHistorySelection)
        XCTAssertFalse(store.isHistoryDiff)
        XCTAssertNil(store.historyComparisonRange)
        XCTAssertFalse(store.selectedHistoryIDs.contains(HistoryEndpoint.workingTree.id))
        XCTAssertNotEqual(store.selectedCommit, HistoryEndpoint.workingTree.id)
        XCTAssertNotEqual(store.diffText, "legacy historical comparison")
        await store.loadDiff()
        XCTAssertTrue(store.diffText.contains("+uncommitted"))
        XCTAssertEqual(store.selectedPaths, ["file"])
    }

}
