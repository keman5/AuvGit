import XCTest
@testable import GitCore
@testable import AuvGit

@MainActor
final class AuditFix3OperationLogTests: XCTestCase {
    private func record(output: String = "", error: String? = nil, userInitiated: Bool = false,
                        operationID: UUID? = nil, directory: String = "/tmp/audit3",
                        operation: String = "status", command: String = "git status",
                        date: Date = Date()) -> GitCommandRecord {
        GitCommandRecord(date: date, directory: directory, command: command, output: output,
                         error: error, duration: 0, exitCode: error == nil ? 0 : 1,
                         operation: operation, userInitiated: userInitiated, operationID: operationID)
    }

    // F3: retention is bounded by bytes, newest records survive.
    func testRetentionBoundedByBytes() {
        let records = RepositoryCommandRecords()
        let big = String(repeating: "x", count: 32_768)
        for index in 0..<400 {
            records.record(record(output: big, operation: "read-\(index)"))
        }
        let retained = records.reads.reduce(0) { $0 + $1.retainedByteCount }
        XCTAssertLessThanOrEqual(retained, 8 * 1024 * 1024)
        XCTAssertEqual(records.reads.first?.operation, "read-399")
        XCTAssertLessThanOrEqual(records.reads.count, 300)
    }

    // F4: one failure, one row — the summary replaces the application
    // failure row, and child commands are not repeated as top-level rows.
    func testSingleFailureRecordedOnceAndGloballyTimeOrdered() async throws {
        let store = RepositoryStore(persistsSession: false)
        let repository = GitRepository(url: URL(fileURLWithPath: "/tmp/audit3-once"))
        store.repository = repository; store.repositoryURL = repository.url
        store.beginUserOperation("Push")
        XCTAssertTrue(store.operationLog.contains { $0.inProgress }, "running operation is visible")
        GitCommandLog.$operationID.withValue(store.currentUserOperationID) {
            GitCommandLog.$userInitiated.withValue(true) {
                GitCommandLog.record(directory: repository.url, executable: "git", arguments: ["push"],
                                     output: "", error: "remote rejected", exitCode: 1, started: Date())
            }
        }
        _ = OperationFailure.message(GitError("remote rejected"), repository: repository.url)
        try await Task.sleep(for: .milliseconds(50))
        store.finishUserOperation("Push", repository: repository, failure: GitError("remote rejected"))
        let log = store.operationLog
        XCTAssertEqual(log.filter { $0.operation == "Application operation" }.count, 0)
        XCTAssertEqual(log.filter { $0.operation == "Push" && $0.command.isEmpty }.count, 1)
        XCTAssertEqual(log.filter { $0.operation == "push" && !$0.command.isEmpty }.count, 0,
                       "child commands live under their summary, not as duplicate rows")
        let summary = try XCTUnwrap(log.first { $0.operation == "Push" })
        XCTAssertEqual(store.commands(for: summary).count, 1)
        XCTAssertFalse(log.contains { $0.inProgress })
    }

    // F5: a child delivered after the next operation began still lands
    // under its own operation; foreign routine commands are not collected.
    func testCommandRecordSurvivesOperationSwitchBeforeDelivery() async throws {
        let store = RepositoryStore(persistsSession: false)
        let repository = GitRepository(url: URL(fileURLWithPath: "/tmp/audit3-route"))
        store.repository = repository; store.repositoryURL = repository.url
        store.beginUserOperation("Fetch")
        let fetchID = store.currentUserOperationID
        store.finishUserOperation("Fetch", repository: repository)
        store.beginUserOperation("Push")
        // Late delivery of the fetch child, after Push began.
        GitCommandLog.$operationID.withValue(fetchID) {
            GitCommandLog.$userInitiated.withValue(true) {
                GitCommandLog.record(directory: URL(fileURLWithPath: "/tmp/other-clone"), executable: "git",
                                     arguments: ["fetch"], output: "", error: nil, exitCode: 0, started: Date())
            }
        }
        // Foreign routine command while a repository is open.
        GitCommandLog.record(directory: URL(fileURLWithPath: "/tmp/foreign"), executable: "git",
                             arguments: ["status"], output: "", error: nil, exitCode: 0, started: Date())
        try await Task.sleep(for: .milliseconds(50))
        let fetch = try XCTUnwrap(store.operationLog.first { $0.operation == "Fetch" && $0.command.isEmpty })
        XCTAssertEqual(store.commands(for: fetch).count, 1)
        XCTAssertFalse(store.operationLog.contains { $0.directory == "/tmp/foreign" })
        store.finishUserOperation("Push", repository: repository)
    }

    func testNilRepositoryDoesNotCollectForeignCommands() async throws {
        let store = RepositoryStore(persistsSession: false)
        GitCommandLog.record(directory: URL(fileURLWithPath: "/tmp/foreign-nil"), executable: "git",
                             arguments: ["status"], output: "", error: nil, exitCode: 0, started: Date())
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(store.operationLog.contains { $0.directory == "/tmp/foreign-nil" })
    }

    // F4/F13: application-failure dedup respects directory, and failures
    // survive routine-read churn.
    func testApplicationFailureDedupAndSurvivesReadChurn() {
        let records = RepositoryCommandRecords()
        records.recordApplicationFailure(directory: URL(fileURLWithPath: "/tmp/a"), message: "boom")
        records.recordApplicationFailure(directory: URL(fileURLWithPath: "/tmp/a"), message: "boom")
        records.recordApplicationFailure(directory: URL(fileURLWithPath: "/tmp/b"), message: "boom")
        XCTAssertEqual(records.userCommands.filter { $0.operation == "Application operation" }.count, 2)
        for _ in 0..<400 { records.record(record()) }
        XCTAssertEqual(records.userCommands.filter { $0.operation == "Application operation" }.count, 2)
    }

    // F13: child eviction is whole-group and marks the summary.
    func testChildEvictionMarksSummaryDetailsEvicted() {
        let records = RepositoryCommandRecords()
        let oldOperation = UUID()
        for _ in 0..<10 {
            records.record(record(userInitiated: true, operationID: oldOperation))
        }
        for index in 0..<1100 {
            records.record(record(userInitiated: true, operationID: UUID(), operation: "op-\(index)"))
        }
        XCTAssertLessThanOrEqual(records.userCommands.count, RepositoryCommandRecords.userLimit)
        XCTAssertFalse(records.userCommands.contains { $0.operationID == oldOperation },
                       "the whole group is evicted, not a partial set")
        let summary = GitCommandLog.userOperation(directory: URL(fileURLWithPath: "/tmp/audit3"),
                                                  name: "Old", started: Date(), operationID: oldOperation)
        XCTAssertTrue(records.detailsEvicted(for: summary))
    }

    // F17: clear empties every bucket; filter matches command and error.
    func testClearAndFilter() {
        let records = RepositoryCommandRecords()
        records.record(record())
        records.record(record(error: "push rejected", userInitiated: true, operation: "push", command: "git push"))
        XCTAssertEqual(RepositoryCommandRecords.filter(records.details(including: nil), query: "rejected").count, 1)
        XCTAssertEqual(RepositoryCommandRecords.filter(records.details(including: nil), query: "git status").count, 1)
        records.clear()
        XCTAssertTrue(records.reads.isEmpty && records.userCommands.isEmpty)
    }

    // F2/F16/F21: preview exact-limit, child headers, status in export.
    func testPreviewExactLimitAndChildHeadersAndExportStatus() async throws {
        let parent = GitCommandLog.userOperation(directory: URL(fileURLWithPath: "/tmp/audit3"),
                                                 name: "Push", started: Date(), error: "failed hard")
        let child = record(output: String(repeating: "y", count: 30_000), userInitiated: true,
                           operationID: parent.operationID, operation: "push", command: "git push")
        let snapshot = OperationLogSnapshot(records: [parent, child], exitLabel: "Exit status",
                                            expiredMessage: "Expired", captureLimitMessage: "Limit")
        let preview = try OperationLogContentLoader.makePreview(snapshot)
        XCTAssertTrue(preview.text.contains("git push"), "child header survives a large parent/child output")
        XCTAssertTrue(preview.text.contains("Failed"))
        let loaded = try await OperationLogContentLoader().load(snapshot)
        XCTAssertTrue(loaded.text.contains("Failed ·"))
        XCTAssertTrue(loaded.complete)

        let small = OperationLogSnapshot(records: [record(output: "hi")], exitLabel: "Exit",
                                         expiredMessage: "Expired", captureLimitMessage: "Limit")
        let exact = try OperationLogContentLoader.makePreview(small, limit: 100_000)
        XCTAssertFalse(exact.truncated)
    }

    // F12: a superseded export never writes the destination.
    func testSupersededExportDoesNotWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("out.txt")
        let snapshot = OperationLogSnapshot(records: [record(output: "hello")], exitLabel: "Exit",
                                            expiredMessage: "Expired", captureLimitMessage: "Limit")
        let token = OperationLogExportToken()
        token.cancel()
        let written = try await OperationLogContentLoader().export(snapshot, to: destination, token: token)
        XCTAssertFalse(written)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        let live = OperationLogExportToken()
        let exported = try await OperationLogContentLoader().export(snapshot, to: destination, token: live)
        XCTAssertTrue(exported)
        XCTAssertTrue(try String(contentsOf: destination, encoding: .utf8).contains("hello"))
    }

    // F10: the merged log is cached but invalidates on new records.
    func testOperationLogCacheInvalidatesOnNewRecord() {
        let store = RepositoryStore(persistsSession: false)
        let repository = GitRepository(url: URL(fileURLWithPath: "/tmp/audit3-cache"))
        store.repository = repository; store.repositoryURL = repository.url
        store.commandRecords.record(record(directory: repository.url.path, operation: "one"))
        XCTAssertEqual(store.operationLog.map(\.operation), ["one"])
        XCTAssertEqual(store.operationLog.map(\.operation), ["one"])
        store.commandRecords.record(record(directory: repository.url.path, operation: "two"))
        XCTAssertEqual(store.operationLog.map(\.operation), ["two", "one"])
    }

    // F14: in-progress placeholder is replaced by the final summary.
    func testInProgressRecordReplacedOnFinish() {
        let store = RepositoryStore(persistsSession: false)
        let repository = GitRepository(url: URL(fileURLWithPath: "/tmp/audit3-progress"))
        store.repository = repository; store.repositoryURL = repository.url
        store.beginUserOperation("Fetch")
        XCTAssertEqual(store.operationLog.filter { $0.operation == "Fetch" }.count, 1)
        XCTAssertTrue(store.operationLog.first { $0.operation == "Fetch" }?.inProgress ?? false)
        store.finishUserOperation("Fetch", repository: repository)
        let summaries = store.operationLog.filter { $0.operation == "Fetch" && $0.command.isEmpty }
        XCTAssertEqual(summaries.count, 1)
        XCTAssertFalse(summaries[0].inProgress)
        XCTAssertEqual(summaries[0].status, .completed)
    }
}
