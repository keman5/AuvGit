import Foundation
import XCTest
@testable import GitCore

/// Consumes the shared desktop/plugin fixtures in `Contracts/` (see
/// `Contracts/README.md`). The plugin asserts the same files from
/// `plugins/auvgit/tests/shared-contract.test.mjs`.
final class SharedContractFixtureTests: XCTestCase {
    private func fixture<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(type, from: Data(contentsOf: root.appendingPathComponent("Contracts/\(name)")))
    }

    private struct ComparisonFixture: Decodable {
        struct Case: Decodable {
            let name, base64: String
            let editable, bom: Bool
            let eol, text: String?
        }
        let cases: [Case]
    }

    func testComparisonTextMatchesTheSharedPluginContract() throws {
        for entry in try fixture(ComparisonFixture.self, "comparison-text.json").cases {
            let data = try XCTUnwrap(Data(base64Encoded: entry.base64), entry.name)
            let content = decodeComparisonContent(data)
            XCTAssertEqual(content.isEditable, entry.editable, entry.name)
            XCTAssertEqual(content.text, entry.text, entry.name)
            let format = ComparisonTextDecoder.format(of: data)
            XCTAssertEqual(format.encoding == .utf8BOM, entry.bom, entry.name)
            if let eol = entry.eol {
                XCTAssertEqual(format.lineEnding.rawValue.uppercased(), eol, entry.name)
            }
        }
    }

    private struct WritePreconditionsFixture: Decodable {
        struct Scenario: Decodable {
            let id, change: String
            let saveAllowed, sourceRevisionsMatch: Bool
        }
        let scenarios: [Scenario]
    }

    func testWritePreconditionsMatchTheSharedPluginContract() throws {
        func content(_ text: String, mode: String = "100644") -> FileRevisionContent {
            var value = FileRevisionContent(data: Data(text.utf8), text: text, exists: true,
                                            isBinary: false, unavailableReason: nil)
            value.gitMode = mode
            value.objectID = text
            return value
        }
        func snapshot(head: FileRevisionContent? = nil, index: FileRevisionContent? = nil,
                      worktree: FileRevisionContent? = nil, ours: FileRevisionContent? = nil) -> FileComparisonSnapshot {
            FileComparisonSnapshot(path: "file.txt", head: head ?? content("head"),
                                   index: index ?? content("index"), worktree: worktree ?? content("worktree"),
                                   base: content("base"), ours: ours ?? content("ours"), theirs: content("theirs"))
        }
        let loaded = snapshot()
        for scenario in try fixture(WritePreconditionsFixture.self, "write-preconditions.json").scenarios {
            let current: FileComparisonSnapshot
            switch scenario.change {
            case "none": current = loaded
            case "worktreeContent": current = snapshot(worktree: content("changed"))
            case "indexMode": current = snapshot(index: content("index", mode: "100755"))
            case "headContent": current = snapshot(head: content("changed"))
            case "conflictStage": current = snapshot(ours: content("changed"))
            default: XCTFail("Unknown change \(scenario.change) in write-preconditions.json"); continue
            }
            XCTAssertEqual(current.hasSameSourceRevisions(as: loaded), scenario.sourceRevisionsMatch, scenario.id)
            // A save needs both the source revisions and the worktree to be
            // unchanged; the worktree half is checked by the session layer.
            let worktreeUnchanged = current.worktree.matchesStoredRevision(loaded.worktree)
            XCTAssertEqual(scenario.sourceRevisionsMatch && worktreeUnchanged, scenario.saveAllowed, scenario.id)
        }
    }

    private struct ErrorClassificationFixture: Decodable {
        struct Case: Decodable {
            let id, message, category, redactedMessage: String
            let exitCode: Int32
        }
        let cases: [Case]
    }

    func testErrorClassificationMatchesTheSharedPluginContract() throws {
        for entry in try fixture(ErrorClassificationFixture.self, "error-classification.json").cases {
            let error = GitError(entry.message, exitCode: entry.exitCode)
            XCTAssertEqual(error.isOutsideRepository, entry.category == "outsideRepository", entry.id)
            XCTAssertEqual(error.message, entry.redactedMessage, entry.id)
        }
    }
}
