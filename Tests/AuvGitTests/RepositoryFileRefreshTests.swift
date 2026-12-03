import XCTest
@testable import AuvGit

@MainActor
final class RepositoryFileRefreshTests: XCTestCase {
    func testOldRefreshCannotReleaseReplacementOrConsumeItsEvents() async {
        let queue = RepositoryFileRefresh(interval: .zero)
        defer { queue.stop() }
        let oldStarted = expectation(description: "Old refresh started")
        let oldFinished = expectation(description: "Old refresh finished")
        let replacementStarted = expectation(description: "Replacement started")
        let replacementFinished = expectation(description: "Replacement received both queued changes")
        var releaseOld: CheckedContinuation<Void, Never>?
        var releaseReplacement: CheckedContinuation<Void, Never>?
        var oldIsCancelled = false
        var received: [Set<String>] = []

        queue.enqueue(.init(paths: ["old"]), canRefresh: { true }) { _ in
            await withCheckedContinuation { continuation in
                releaseOld = continuation
                oldStarted.fulfill()
            }
            oldIsCancelled = Task.isCancelled
            oldFinished.fulfill()
        }
        await fulfillment(of: [oldStarted], timeout: 2)
        queue.enqueue(.init(paths: ["discarded"]), canRefresh: { true }) { _ in XCTFail("The old task already owns the queue") }
        queue.pause()

        func receive(_ changes: RepositoryFileObserver.Changes) async {
            received.append(changes.paths)
            if received.count == 1 {
                await withCheckedContinuation { continuation in
                    releaseReplacement = continuation
                    replacementStarted.fulfill()
                }
            } else {
                replacementFinished.fulfill()
            }
        }

        queue.enqueue(.init(paths: ["new"]), canRefresh: { true }, refresh: receive)
        await fulfillment(of: [replacementStarted], timeout: 2)
        releaseOld?.resume()
        await fulfillment(of: [oldFinished], timeout: 2)
        queue.enqueue(.init(paths: ["next"]), canRefresh: { true }, refresh: receive)
        queue.enqueue(.init(paths: ["also next"]), canRefresh: { true }, refresh: receive)
        releaseReplacement?.resume()
        await fulfillment(of: [replacementFinished], timeout: 2)

        XCTAssertTrue(oldIsCancelled)
        XCTAssertEqual(received, [["new"], ["next", "also next"]])
    }
}
