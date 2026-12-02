import XCTest
import Combine
import GitCore
@testable import AuvGit

@MainActor
final class SessionSavePerformanceTests: XCTestCase {
    func testPersistenceRecoversLegacyBackupAndOnlyEncodesChangedSessions() throws {
        let name = "SessionPersistenceTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let key = "repositorySession.v1"
        let badBytes = Data("corrupt".utf8)
        var original = RepositorySession()
        original.openRepositories = ["/older"]
        let previousBytes = try original.encoded()
        defaults.set(badBytes, forKey: key)
        defaults.set(previousBytes, forKey: key + ".backup")

        var persistence = RepositorySessionPersistence(defaults: defaults)
        XCTAssertEqual(persistence.restore(), original)
        XCTAssertEqual(defaults.data(forKey: key + ".corrupt"), badBytes)
        persistence.save(original)
        XCTAssertEqual(persistence.encodingCount, 0)

        var updated = original
        updated.openRepositories.append("/newer")
        persistence.save(updated)
        persistence.save(updated)
        XCTAssertEqual(persistence.encodingCount, 1)
        XCTAssertEqual(defaults.data(forKey: key + ".backup"), previousBytes)
        XCTAssertEqual(try RepositorySession.decode(XCTUnwrap(defaults.data(forKey: key))), updated)

        persistence.clear()
        for suffix in ["", ".backup", ".corrupt"] {
            XCTAssertNil(defaults.data(forKey: key + suffix))
        }
        persistence.save(updated)
        XCTAssertEqual(persistence.encodingCount, 2)
    }

    func testLiveWorkspaceChangesDoNotRequestSessionEncoding() {
        let store = RepositoryStore(persistsSession: false)
        var saves = 0
        let subscription = store.sessionChanges.sink { saves += 1 }
        defer { subscription.cancel(); store.closeTransientSession() }
        XCTAssertEqual(saves, 0, "Subscribing must not replay every persisted field")
        for index in 0..<100 {
            store.files = []
            store.filesGeneration = UUID()
            store.diffText = "diff \(index)"
            store.branch = "branch-\(index)"
            store.commits = []
            store.loadingDiff = index.isMultiple(of: 2)
            store.isBusy = index.isMultiple(of: 2)
            store.sidebarMetrics.updateChangeCount(index, path: "/tmp/repository")
        }
        XCTAssertEqual(saves, 0)
        XCTAssertEqual(store.sessionEncodingCount, 0)
    }
    func testPersistedViewFieldsPublishSessionChanges() {
        let store = RepositoryStore(persistsSession: false)
        var saves = 0
        let subscription = store.sessionChanges.sink { saves += 1 }
        defer { subscription.cancel(); store.closeTransientSession() }
        let changes: [() -> Void] = [
            { store.repositoryURL = URL(fileURLWithPath: "/tmp/session-publisher-test") },
            { store.openRepositories = ["/tmp/session-publisher-test"] },
            { store.commitMessage = "draft" }, { store.amend = true },
            { store.historySearch = "query" }, { store.historyAuthor = "author" },
            { store.historyPath = "source.swift" }, { store.historyRef = "main" },
            { store.selectedPaths = ["source.swift"] }, { store.selectedCommit = "abc" },
            { store.selectedCommitPath = "source.swift" }, { store.mode = "history" },
            { store.fileFilter = "source" }, { store.stagedDiff = true },
            { store.ignoreWhitespace = true }
        ]
        for change in changes {
            let previous = saves
            change()
            // Selection may also reset the persisted history range and selected IDs.
            XCTAssertGreaterThan(saves, previous)
        }
        store.flushSession()
        XCTAssertEqual(store.sessionEncodingCount, 0, "A transient publisher test must never persist live preferences")
    }
}
