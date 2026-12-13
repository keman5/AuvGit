import Foundation
import XCTest
@testable import GitCore

final class RepositoryFilePathContractTests: XCTestCase {
    private struct Fixture: Decodable {
        let accepted: [String: [String]]
        let rejected: [String]
    }

    func testConcreteFilePathsMatchTheSharedPluginContract() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixtureURL = root.appendingPathComponent("Contracts/repository-file-paths.json")
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: fixtureURL))
        for (path, expected) in fixture.accepted {
            XCTAssertEqual(try RepositoryFilePath.components(path), expected, path.debugDescription)
        }
        for path in fixture.rejected {
            XCTAssertThrowsError(try RepositoryFilePath.components(path), path.debugDescription)
        }
    }
}
