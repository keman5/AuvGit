import XCTest
import GitCore
@testable import AuvGit

final class HistoryMemoryCacheTests: XCTestCase {
    private func snapshot(bytes: Int = 0) -> HistoryMemorySnapshot {
        HistoryMemorySnapshot(files: [], filesGeneration: UUID(), branches: [], branch: "",
            stashes: [], observedState: nil, historyState: nil, mainHistoryHead: nil, historyScope: nil,
            commits: [], loadedCount: 0, hasMore: false, localUnpushedCommitHashes: nil,
            viewState: RepositoryViewState(), commitFiles: [], diffText: "", staticPreview: nil,
            conflictPreview: nil, diffIdentity: nil, diffFilename: nil, diffLeft: nil,
            diffRight: nil, diffTitle: "", diffArguments: [], retainedBytes: bytes)
    }

    func testEntryLimitPrefersOpenRepositoryOrderForEviction() {
        var cache = HistoryMemoryCache()
        for index in 0..<32 {
            cache.insert(snapshot(), for: "/repo-\(index)", openPaths: [], activePath: nil)
        }
        cache.insert(snapshot(), for: "/new", openPaths: ["/repo-9", "/repo-12"], activePath: nil)
        XCTAssertEqual(cache.paths.count, 32)
        XCTAssertNil(cache["/repo-9"])
        XCTAssertNotNil(cache["/repo-12"])
        XCTAssertNotNil(cache["/new"])
    }

    func testContentBudgetRetainsTheActiveAndNewSnapshots() {
        var cache = HistoryMemoryCache()
        let large = snapshot(bytes: 64 * 1024 * 1024)
        cache.insert(large, for: "/active", openPaths: [], activePath: "/active")
        cache.insert(large, for: "/other", openPaths: [], activePath: "/active")
        cache.insert(large, for: "/new", openPaths: [], activePath: "/active")
        XCTAssertEqual(Set(cache.paths), ["/active", "/new"])
    }
}
