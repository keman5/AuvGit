import Foundation
import XCTest
@testable import AuvGit

final class RepositoryRefreshGateTests: XCTestCase {
    func testAutomaticCancellationReleasesOnlyAnAutomaticRead() throws {
        let repository = URL(fileURLWithPath: "/fixture")
        var gate = RepositoryRefreshGate()
        let explicit = try XCTUnwrap(gate.begin(for: repository))
        gate.invalidateAutomaticRead()
        XCTAssertTrue(gate.hasRead(for: repository))
        XCTAssertEqual(gate.generation, explicit)
        gate.finish(explicit)

        let automatic = try XCTUnwrap(gate.begin(for: repository, origin: .automatic))
        gate.invalidateAutomaticRead()
        XCTAssertFalse(gate.hasRead(for: repository))
        XCTAssertNotEqual(gate.generation, automatic)
    }

    func testInvalidationAllowsReplacementAndObsoleteCompletionCannotReleaseIt() throws {
        let repository = URL(fileURLWithPath: "/fixture")
        var gate = RepositoryRefreshGate()
        let original = try XCTUnwrap(gate.begin(for: repository))

        XCTAssertNil(gate.begin(for: repository))
        XCTAssertEqual(gate.generation, original)

        gate.invalidate()
        XCTAssertNotEqual(gate.generation, original)
        XCTAssertFalse(gate.hasRead(for: repository))
        let replacement = try XCTUnwrap(gate.begin(for: repository))

        gate.finish(original)
        XCTAssertTrue(gate.hasRead(for: repository))
        XCTAssertEqual(gate.generation, replacement)

        gate.finish(replacement)
        XCTAssertFalse(gate.hasRead(for: repository))
    }
}
