import Darwin
import XCTest
@testable import GitCore

final class BoundedProcessTests: XCTestCase {
    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data().write(to: url.appendingPathComponent("input")); return url
    }
    func testSuccessfulProviderExit() async throws {
        let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
        let status = try await BoundedProcess().run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exit 0"], directory: url, environment: [:], input: url.appendingPathComponent("input"), timeout: 2)
        XCTAssertEqual(status, 0)
    }
    func testHungProviderTimesOut() async throws {
        let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
        do {
            _ = try await BoundedProcess().run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], directory: url, environment: [:], input: url.appendingPathComponent("input"), timeout: 0.05)
            XCTFail("Expected deadline")
        } catch BoundedProcessError.timedOut {} catch { XCTFail("Unexpected error: \(error)") }
    }
    func testCancellationStopsProvider() async throws {
        let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
        let operation = Task { try await BoundedProcess().run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], directory: url, environment: [:], input: url.appendingPathComponent("input"), timeout: 3) }
        try await Task.sleep(nanoseconds: 50_000_000); operation.cancel()
        do { _ = try await operation.value; XCTFail("Expected cancellation") } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    }
    func testCancellationStopsTermResistantProviderAndItsChild() async throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let childFile = url.appendingPathComponent("child.pid")
        let operation = Task {
            try await BoundedProcess().run(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "trap '' TERM; /bin/sleep 30 & echo $! > child.pid; wait"],
                directory: url, environment: [:], input: url.appendingPathComponent("input"), timeout: 5)
        }
        defer { operation.cancel() }
        let start = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: childFile.path), ContinuousClock.now < start {
            try await Task.sleep(for: .milliseconds(10))
        }
        let child = try XCTUnwrap(Int32(String(contentsOf: childFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { if kill(child, 0) == 0 { kill(child, SIGKILL) } }
        operation.cancel()
        do { _ = try await operation.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        let deadline = ContinuousClock.now + .seconds(2)
        while kill(child, 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotEqual(kill(child, 0), 0, "The provider child must exit after cancellation")
    }

}
