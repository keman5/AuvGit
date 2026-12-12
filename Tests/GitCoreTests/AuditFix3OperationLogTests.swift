import XCTest
@testable import GitCore

private final class AuditRecordCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [GitCommandRecord] = []
    func append(_ record: GitCommandRecord) { lock.lock(); records.append(record); lock.unlock() }
    var values: [GitCommandRecord] { lock.lock(); defer { lock.unlock() }; return records }
}

final class AuditFix3OperationLogTests: XCTestCase {
    private func captureRecords(directory: String, _ body: () -> Void) -> [GitCommandRecord] {
        let capture = AuditRecordCapture()
        let observer = NotificationCenter.default.addObserver(forName: GitCommandLog.notification, object: nil, queue: nil) { notification in
            if let record = notification.object as? GitCommandRecord, record.directory == directory { capture.append(record) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        body()
        return capture.values
    }

    // F1: common secret shapes must not survive redaction.
    func testRedactCoversCommonSecretShapes() {
        let secrets = [
            "api_key: hunter2value", "\"password\": \"hunter2value\"", "passwd=hunter2value",
            "pwd: hunter2value", "client_secret=hunter2value", "Authorization: Token hunter2value",
            "Authorization: hunter2value", "glpat-abcdefghijklmnopqrst",
            "xoxb-1234567890-abcdefghij", "AKIAIOSFODNN7EXAMPLE",
            "ftp://user:hunter2value@host/path", "git+ssh://git@host/repo",
            "--token hunter2value", "the password is hunter2value",
            "-----BEGIN RSA PRIVATE KEY-----\nMIIBVAIBADANBg==\n-----END RSA PRIVATE KEY-----",
        ]
        for secret in secrets {
            let redacted = GitCommandLog.redact(secret)
            XCTAssertFalse(redacted.contains("hunter2value"), secret)
            XCTAssertFalse(redacted.contains("abcdefghijklmnopqrst"), secret)
            XCTAssertFalse(redacted.contains("AKIAIOSFODNN7EXAMPLE"), secret)
            XCTAssertFalse(redacted.contains("MIIBVAIBADANBg"), secret)
        }
        // Ordinary diagnostics keep their shape.
        XCTAssertEqual(GitCommandLog.redact("author: someone"), "author: someone")
        XCTAssertTrue(GitCommandLog.redact("token=abc").contains("token=[redacted]"))
    }

    // F8: switch -c keeps the branch name; a path named config is not config.
    func testSwitchCreateBranchNameVisibleInLog() {
        let records = captureRecords(directory: "/tmp/audit3-switch") {
            GitCommandLog.record(directory: URL(fileURLWithPath: "/tmp/audit3-switch"), executable: "git",
                                 arguments: ["--no-pager", "switch", "-c", "feature-x"],
                                 output: "Switched to a new branch", error: nil, exitCode: 0, started: Date())
            GitCommandLog.record(directory: URL(fileURLWithPath: "/tmp/audit3-switch"), executable: "git",
                                 arguments: ["--no-pager", "log", "--", "config"],
                                 output: "commit abc", error: nil, exitCode: 0, started: Date())
            GitCommandLog.record(directory: URL(fileURLWithPath: "/tmp/audit3-switch"), executable: "git",
                                 arguments: ["--no-pager", "-c", "http.proxy=http://secret", "config", "user.email"],
                                 output: "a@example.com", error: "fatal: bad config", exitCode: 128, started: Date())
        }
        XCTAssertEqual(records.count, 3)
        XCTAssertTrue(records[0].command.contains("feature-x"), records[0].command)
        XCTAssertEqual(records[0].operation, "switch")
        XCTAssertEqual(records[1].output, "commit abc")
        XCTAssertFalse(records[2].command.contains("secret"), records[2].command)
        XCTAssertEqual(records[2].output, "[configuration output omitted]")
        XCTAssertEqual(records[2].error, "fatal: bad config", "config errors stay visible after redaction")
    }

    // F3: command strings are bounded regardless of argument count.
    func testCommandStringTotalLengthCapped() {
        let records = captureRecords(directory: "/tmp/audit3-many") {
            GitCommandLog.record(directory: URL(fileURLWithPath: "/tmp/audit3-many"), executable: "git",
                                 arguments: ["add"] + (0..<10_000).map { "file-\($0).txt" },
                                 output: "", error: nil, exitCode: 0, started: Date())
        }
        XCTAssertEqual(records.count, 1)
        XCTAssertLessThanOrEqual(records[0].command.count, 8192 + 16)
        XCTAssertTrue(records[0].command.contains("more arguments"))
    }

    // F6: cancelled and expected-non-zero records carry their real status.
    func testCancelledAndExpectedNonZeroStatus() {
        let records = captureRecords(directory: "/tmp/audit3-status") {
            GitCommandLog.record(directory: URL(fileURLWithPath: "/tmp/audit3-status"), executable: "git",
                                 arguments: ["fetch"], output: "", error: nil, exitCode: nil, started: Date(), cancelled: true)
            GitCommandLog.record(directory: URL(fileURLWithPath: "/tmp/audit3-status"), executable: "git",
                                 arguments: ["diff", "--quiet"], output: "", error: nil, exitCode: 1, started: Date(),
                                 expectedNonZeroExit: true)
        }
        XCTAssertEqual(records[0].status, .cancelled)
        XCTAssertNil(records[0].error)
        XCTAssertEqual(records[1].status, .expectedNonZeroExit)
    }

    // F7: a credential split across progress chunks is redacted as a whole.
    func testPrivateCredentialSplitAcrossChunksRedacted() {
        let credential = "exact-private-credential"
        let buffer = RedactingChunkBuffer(credentials: [credential])
        var emitted = buffer.accept("remote: exact-private-")
        emitted += buffer.accept("credential\n")
        emitted += buffer.flush()
        XCTAssertFalse(emitted.contains(credential), emitted)
        XCTAssertTrue(emitted.contains("[redacted]"), emitted)

        let patternBuffer = RedactingChunkBuffer(credentials: [])
        var patternEmitted = patternBuffer.accept("diagnostic token=split-")
        patternEmitted += patternBuffer.accept("secret-value done\n")
        patternEmitted += patternBuffer.flush()
        XCTAssertFalse(patternEmitted.contains("split-secret-value"), patternEmitted)
    }

    // F9: oversized output keeps its captured prefix in the log record.
    func testOversizedOutputKeepsCapturedPrefixInLog() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await GitProcess.run(at: directory, arguments: ["init", "-b", "main"])
        _ = try await GitProcess.run(at: directory, arguments: ["config", "alias.flood",
            "!printf 'FLOOD-START\\n'; head -c 34000000 /dev/zero | tr '\\0' 'x'"])
        let capture = AuditRecordCapture()
        let observer = NotificationCenter.default.addObserver(forName: GitCommandLog.notification, object: nil, queue: nil) { notification in
            if let record = notification.object as? GitCommandRecord, record.directory == directory.path { capture.append(record) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        do {
            _ = try await GitProcess.run(at: directory, arguments: ["flood"])
            XCTFail("Expected oversized output failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("32 MB display limit"))
        }
        let record = try XCTUnwrap(capture.values.last)
        XCTAssertTrue(record.output.contains("FLOOD-START"), "captured prefix must reach the log")
        XCTAssertTrue(record.error?.contains("32 MB display limit") ?? false)
    }

    // F9: streaming export records destination and size.
    func testRunToFileLogMentionsDestination() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await GitProcess.run(at: directory, arguments: ["init", "-b", "main"])
        _ = try await GitProcess.run(at: directory, arguments: ["config", "user.email", "a@example.com"])
        _ = try await GitProcess.run(at: directory, arguments: ["config", "user.name", "A"])
        try Data("hello\n".utf8).write(to: directory.appendingPathComponent("f.txt"))
        _ = try await GitProcess.run(at: directory, arguments: ["add", "f.txt"])
        _ = try await GitProcess.run(at: directory, arguments: ["commit", "-m", "initial"])
        let capture = AuditRecordCapture()
        let observer = NotificationCenter.default.addObserver(forName: GitCommandLog.notification, object: nil, queue: nil) { notification in
            if let record = notification.object as? GitCommandRecord, record.directory == directory.path { capture.append(record) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await GitProcess.runToFile(at: directory, arguments: ["show", "HEAD:f.txt"],
                                       outputFile: directory.appendingPathComponent("exported.txt"))
        let record = try XCTUnwrap(capture.values.last)
        XCTAssertTrue(record.output.contains("exported.txt"), record.output)
        XCTAssertTrue(record.output.contains("bytes"), record.output)
    }

    // F11: cleanup never removes a live foreign instance's archives.
    func testArchiveCleanupSkipsLiveForeignInstanceFiles() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        XCTAssertFalse(GitLogArchive.shouldCleanArchiveFile(name: "auvgit-log-\(ownPID)-abc", age: 90_000))
        XCTAssertFalse(GitLogArchive.shouldCleanArchiveFile(name: "auvgit-log-1-abc", age: 90_000),
                       "pid 1 is alive; its archives are not ours to delete")
        XCTAssertFalse(GitLogArchive.shouldCleanArchiveFile(name: "auvgit-log-999999-abc", age: 60),
                       "young files are kept regardless of owner")
        XCTAssertTrue(GitLogArchive.shouldCleanArchiveFile(name: "auvgit-log-legacyuuid", age: 90_000))
    }

    // F11: record creation does not wait for the archive write, and the
    // full contents are still readable immediately afterwards.
    func testArchiveWriteDoesNotBlockRecordCreation() {
        let large = String(repeating: "line\n", count: 200_000)
        let start = Date()
        let record = GitCommandRecord(date: Date(), directory: "", command: "git diff", output: large,
                                      error: nil, duration: 0, exitCode: 0, operation: "diff")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertTrue(record.fullOutputAvailable)
        XCTAssertEqual(record.fullContents().output, large)
        XCTAssertTrue(record.fullContents().complete)
    }

    // F15: anchored summary matching and bounded remote reasons.
    func testFailureSummaryAnchoredMatching() {
        XCTAssertNotEqual(GitFailureSummary.key(for: "error: pathspec 'pre-commit' did not match"),
                          "Git hook rejected the operation")
        XCTAssertEqual(GitFailureSummary.key(for: "pre-commit hook failed"), "Git hook rejected the operation")
        XCTAssertNil(GitFailureSummary.key(for: "fatal: unable to read file 'timed out.txt'"))
        XCTAssertEqual(GitFailureSummary.key(for: "fatal: unable to access: Operation timed out"), "Git operation timed out")
        XCTAssertNil(GitFailureSummary.key(for: "note: see permission denied handling in docs/config"))
        let many = (0..<100).map { "remote: reason number \($0) with some explanatory text" }.joined(separator: "\n")
            + "\n! [remote rejected] main -> main"
        let summary = GitFailureSummary.message(for: many, localize: { $0 })
        XCTAssertLessThanOrEqual(summary?.count ?? .max, 360)
    }

    // F20: clone credential scope appends to the parent scope, and a
    // token-like username is part of the private values.
    func testUsernameTokenRedactedFromLog() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = directory.appendingPathComponent("id")
        try Data("key".utf8).write(to: key)
        let endpoint = try XCTUnwrap(RemoteEndpoint.parse("ssh://git@example.com/repo.git"))
        let lease = try NetworkCredentialLease(endpoint: endpoint,
            credential: .ssh(username: "x-access-token-value", privateKey: key, passphrase: "pw"),
            workingDirectory: directory)
        defer { lease.remove() }
        XCTAssertTrue(lease.privateValues.contains("x-access-token-value"))
        let redacted = GitCommandLog.redact("auth failed for x-access-token-value", credentials: lease.privateValues)
        XCTAssertFalse(redacted.contains("x-access-token-value"))
    }
}
