import Foundation
import XCTest
@testable import GitCore

final class GitStatusContractTests: XCTestCase {
    private struct ExpectedFile: Decodable, Equatable {
        let path: String
        let originalPath: String?
        let index: String
        let worktree: String
        let staged: Bool
        let unstaged: Bool
        let untracked: Bool
        let conflict: Bool

        init(_ file: GitFile) {
            path = file.path
            originalPath = file.originalPath
            index = file.indexStatus
            worktree = file.worktreeStatus
            staged = file.isStaged
            unstaged = file.isUnstaged
            untracked = file.isUntracked
            conflict = file.isConflict
        }
    }

    private struct Fixture: Decodable {
        let porcelain: String
        let files: [ExpectedFile]
    }

    func testStatusMatchesTheSharedPluginContract() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: root.appendingPathComponent("Contracts/git-status.json")))
        let files = GitFile.parseStatus(Data(fixture.porcelain.utf8))
        XCTAssertEqual(files.map(ExpectedFile.init), fixture.files)
    }
}
