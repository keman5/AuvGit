import XCTest
import GitCore
@testable import AuvGit

/// Phase 1 operation pipeline: stage ordering, failure classification,
/// refresh-scope mapping and cancellation/timeout propagation. The intents
/// here ignore the repository; pipeline semantics must not depend on Git.
@MainActor
final class OperationPipelineTests: XCTestCase {
    private var repository: GitRepository {
        GitRepository(url: FileManager.default.temporaryDirectory)
    }

    private struct Boom: Error {}

    func testPreconditionFailureDoesNotExecuteBody() async {
        var executed = false
        var verified = false
        let intent = OperationIntent(name: "guarded", refreshScope: .full,
                                     precondition: { _ in throw Boom() },
                                     verify: { _ in verified = true }) { _ in executed = true }
        let outcome = await OperationPipeline.execute(intent, on: repository)
        XCTAssertFalse(executed, "body must not run when the precondition fails")
        XCTAssertFalse(verified)
        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.failureKind, .preconditionFailed)
        XCTAssertEqual(outcome.stage, .precondition)
        XCTAssertTrue(outcome.failure is Boom)
    }

    func testVerifyFailureReportsFailureAfterBodyRan() async {
        var executed = false
        let intent = OperationIntent(name: "checked", refreshScope: .full,
                                     precondition: { _ in },
                                     verify: { _ in throw Boom() }) { _ in executed = true }
        let outcome = await OperationPipeline.execute(intent, on: repository)
        XCTAssertTrue(executed)
        XCTAssertFalse(outcome.succeeded, "verify failure is an operation failure")
        XCTAssertEqual(outcome.failureKind, .verificationFailed)
        XCTAssertEqual(outcome.stage, .verification)
    }

    func testExecutionFailureSkipsVerify() async {
        var verified = false
        let intent = OperationIntent(name: "failing", refreshScope: .full,
                                     verify: { _ in verified = true }) { _ in throw Boom() }
        let outcome = await OperationPipeline.execute(intent, on: repository)
        XCTAssertFalse(verified)
        XCTAssertEqual(outcome.failureKind, .executionFailed)
        XCTAssertEqual(outcome.stage, .execution)
    }

    func testSuccessRunsAllStagesInOrder() async {
        var order: [String] = []
        let intent = OperationIntent(name: "ordered", refreshScope: .none,
                                     precondition: { _ in order.append("precondition") },
                                     verify: { _ in order.append("verify") }) { _ in order.append("body") }
        let outcome = await OperationPipeline.execute(intent, on: repository)
        XCTAssertTrue(outcome.succeeded)
        XCTAssertNil(outcome.failure)
        XCTAssertNil(outcome.failureKind)
        XCTAssertNil(outcome.stage)
        XCTAssertEqual(order, ["precondition", "body", "verify"])
    }

    func testRefreshScopeLegacyMappingAndFailureWidening() {
        XCTAssertEqual(RefreshScope.legacy(refreshFilesOnly: false, fileStatusPaths: ["a"]), .full)
        XCTAssertEqual(RefreshScope.legacy(refreshFilesOnly: true, fileStatusPaths: ["a", "b"]),
                       .filesOnly(paths: ["a", "b"]))
        XCTAssertEqual(RefreshScope.legacy(refreshFilesOnly: true, fileStatusPaths: nil),
                       .filesOnly(paths: nil))
        // Success keeps the narrow scope; failure widens files-only to all
        // paths and leaves full/none untouched.
        XCTAssertEqual(RefreshScope.filesOnly(paths: ["a"]).applied(failed: false),
                       .filesOnly(paths: ["a"]))
        XCTAssertEqual(RefreshScope.filesOnly(paths: ["a"]).applied(failed: true),
                       .filesOnly(paths: nil))
        XCTAssertEqual(RefreshScope.full.applied(failed: true), .full)
        XCTAssertEqual(RefreshScope.none.applied(failed: true), .none)
        XCTAssertTrue(RefreshScope.filesOnly(paths: nil).isFilesOnly)
        XCTAssertFalse(RefreshScope.full.isFilesOnly)
        XCTAssertFalse(RefreshScope.none.isFilesOnly)
    }

    func testCancellationPropagatesAndClassifiesAsCancelled() async {
        var executed = false
        let intent = OperationIntent(name: "slow", refreshScope: .full) { _ in
            executed = true
            try await Task.sleep(nanoseconds: 10_000_000_000)
        }
        let task = Task { await OperationPipeline.execute(intent, on: repository) }
        // Let the body start, then cancel like the footer cancel button does.
        while !executed { await Task.yield() }
        task.cancel()
        let outcome = await task.value
        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.failureKind, .cancelled)
        XCTAssertEqual(outcome.stage, .execution)
        XCTAssertTrue(outcome.failure is CancellationError)
    }

    func testCancellationBeforeExecutionSkipsBody() async {
        var executed = false
        let intent = OperationIntent(name: "never", refreshScope: .full,
                                     precondition: { _ in
                                         try await Task.sleep(nanoseconds: 10_000_000_000)
                                     }) { _ in executed = true }
        let task = Task { await OperationPipeline.execute(intent, on: repository) }
        await Task.yield()
        task.cancel()
        let outcome = await task.value
        XCTAssertFalse(executed)
        XCTAssertEqual(outcome.failureKind, .cancelled)
        XCTAssertEqual(outcome.stage, .precondition)
    }

    func testTimeoutCancelsWorkAndClassifiesAsTimedOut() async {
        let intent = OperationIntent(name: "timed", refreshScope: .full, timeout: 0.05) { _ in
            try await Task.sleep(nanoseconds: 10_000_000_000)
        }
        let outcome = await OperationPipeline.execute(intent, on: repository)
        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.failureKind, .timedOut)
        XCTAssertTrue(outcome.failure is OperationTimeoutError)
    }

    func testTimeoutDoesNotFailWorkThatCompletesInTime() async {
        let intent = OperationIntent(name: "quick", refreshScope: .full, timeout: 5) { _ in }
        let outcome = await OperationPipeline.execute(intent, on: repository)
        XCTAssertTrue(outcome.succeeded)
    }
}
