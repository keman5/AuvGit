import Security
import XCTest
@testable import AuvGit

/// Keychain status mapping: only errSecItemNotFound may be reported as a
/// missing API key. Authorization failures (e.g. after a reinstall
/// changed the app signature) must surface as access denied.
final class AICommitSecretTests: XCTestCase {
    func testSuccessWithKeyData() {
        XCTAssertEqual(AICommitSecret.readResult(status: errSecSuccess, data: Data("sk-test".utf8)),
                       .key("sk-test"))
    }

    func testSuccessWithoutUsableDataIsFailureNotMissingKey() {
        XCTAssertEqual(AICommitSecret.readResult(status: errSecSuccess, data: nil),
                       .failed(errSecSuccess))
        XCTAssertEqual(AICommitSecret.readResult(status: errSecSuccess, data: Data()),
                       .failed(errSecSuccess))
        XCTAssertEqual(AICommitSecret.readResult(status: errSecSuccess, data: Data([0xFF, 0xFE])),
                       .failed(errSecSuccess))
    }

    func testItemNotFoundIsTheOnlyMissingKey() {
        XCTAssertEqual(AICommitSecret.readResult(status: errSecItemNotFound, data: nil),
                       .notFound)
        XCTAssertNil(AICommitSecret.failureKey(for: errSecItemNotFound))
    }

    func testAuthorizationFailuresAreAccessDenied() {
        for status in [errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled, errSecNotAvailable] {
            XCTAssertEqual(AICommitSecret.readResult(status: status, data: nil),
                           .accessDenied(status), "status \(status)")
            XCTAssertEqual(AICommitSecret.failureKey(for: status),
                           "Keychain access was denied. Allow access in the system prompt, or re-save the API key in AI settings.",
                           "status \(status)")
        }
    }

    func testOtherFailuresAreGenericReadFailure() {
        let status = errSecDecode
        XCTAssertEqual(AICommitSecret.readResult(status: status, data: nil), .failed(status))
        XCTAssertEqual(AICommitSecret.failureKey(for: status),
                       "Could not read the API key from Keychain. Re-save the key in AI settings.")
        XCTAssertEqual(AICommitSecret.failureKey(for: status, reading: false),
                       "Could not save API key")
    }
}
