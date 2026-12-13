import XCTest
import os
import GitCore
@testable import AuvGit

private final class AuditFix5MemoryKeychain: RemoteKeychainClient, Sendable {
    private let storage = OSAllocatedUnfairLock(initialState: [String: String]())
    var values: [String: String] { storage.withLock { $0 } }
    func read(service: String, account: String) throws -> String? { storage.withLock { $0[service + "\0" + account] } }
    func write(_ value: String, service: String, account: String) throws { storage.withLock { $0[service + "\0" + account] = value } }
    func delete(service: String, account: String) throws { storage.withLock { _ = $0.removeValue(forKey: service + "\0" + account) } }
}

@MainActor
final class AuditFix5BranchRemoteTests: XCTestCase {
    // M1
    func testDraftRedactsEmbeddedPasswordAndClipboardRejectsIt() throws {
        let suite = "AuditFix5Draft-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var draft = RepositoryCreationDraft(defaults: defaults)
        draft.clone = true
        draft.source = "https://user:secret-token@github.com/a/b.git"
        draft.save(defaults: defaults)
        let raw = try XCTUnwrap(defaults.data(forKey: RepositoryCreationDraft.preference))
        XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains("secret-token"))
        let loaded = RepositoryCreationDraft.load(defaults: defaults)
        XCTAssertFalse(loaded.source.contains("secret-token"))
        XCTAssertTrue(loaded.source.contains("github.com/a/b.git"))

        var clipboard = RepositoryCreationDraft(defaults: defaults)
        XCTAssertFalse(clipboard.applyClipboard("https://user:secret-token@github.com/a/b.git"))
        XCTAssertFalse(clipboard.applyClipboard("ext::sh -c id"))
        XCTAssertTrue(clipboard.applyClipboard("https://github.com/a/b.git"))
    }

    // H2: store operation cancellation
    func testCancelUserOperationClearsBusy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await GitRepository.initialize(at: root)
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        await store.open(repository.url)
        var started = false
        var failure: Error?
        let accepted = store.operation("Fetch", onFailure: { failure = $0 }) { _ in
            started = true
            try await Task.sleep(for: .seconds(30))
        }
        XCTAssertTrue(accepted)
        for _ in 0..<200 where !started { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(started)
        XCTAssertTrue(store.isBusy)
        XCTAssertTrue(store.canCancelUserOperation)
        store.cancelUserOperation()
        for _ in 0..<300 where store.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(store.isBusy)
        XCTAssertFalse(store.canCancelUserOperation)
        XCTAssertTrue(failure is CancellationError, "\(String(describing: failure))")
    }

    // H2 + M6: clone cancellation and open-repository overlap
    func testCancelCloneAndReplaceRefusesOpenRepository() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = try await GitRepository.initialize(at: root.appendingPathComponent("source"))
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        var starts = 0
        let operation = RepositoryCreationOperation(store: store, createRepository: { _, _, target, _, _ in
            starts += 1
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try Data("partial".utf8).write(to: target.appendingPathComponent("partial"))
            try await Task.sleep(for: .seconds(30))
            return GitRepository(url: target)
        })
        store.creationOperation = operation
        operation.clone = true
        operation.source = source.url.path
        let target = root.appendingPathComponent("clone")
        operation.destination = target.path
        operation.password = "secret"
        operation.create()
        for _ in 0..<200 where starts == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(operation.busy)
        operation.cancel()
        for _ in 0..<300 where operation.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(operation.busy)
        XCTAssertNil(operation.prompt, "Cancellation must not offer retry")
        XCTAssertTrue(operation.password.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path),
                       "Partial clone directory created by this operation must be removed")

        // Replace must refuse the currently open repository and its ancestor.
        await store.open(source.url)
        var trashed: [URL] = []
        let guarded = RepositoryCreationOperation(store: store, trashItem: { trashed.append($0) }) { _, _, _, _, _ in
            XCTFail("Must not clone over an open repository")
            return source
        }
        store.creationOperation = guarded
        guarded.clone = true
        guarded.source = "https://example.invalid/a/b.git"
        guarded.destination = source.url.path
        guarded.replaceAndCreate(source.url)
        XCTAssertTrue(trashed.isEmpty)
        XCTAssertFalse(guarded.busy)
        guarded.destination = root.path
        guarded.replaceAndCreate(root)
        XCTAssertTrue(trashed.isEmpty, "Ancestor of an open repository must also be refused")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.url.appendingPathComponent(".git").path))
    }

    // M5: stored credential deletion + host-key classification
    func testDeleteRemovesPasswordAndPreferred() throws {
        let suite = "AuditFix5Credentials-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = AuditFix5MemoryKeychain()
        let store = RemoteCredentialStore(defaults: defaults, keychain: keychain)
        let endpoint = try XCTUnwrap(RemoteEndpoint.parse("https://gitlab.example.com/group/project.git"))
        try store.save(.https(username: "alice", password: "token"), for: endpoint)
        XCTAssertEqual(store.preferredUsername(for: endpoint), "alice")
        try store.delete(for: endpoint, username: "alice")
        XCTAssertNil(store.preferredUsername(for: endpoint))
        XCTAssertNil(try store.load(for: endpoint, username: "alice"))
        XCTAssertTrue(keychain.values.isEmpty)

        XCTAssertTrue(NetworkAuthenticationPolicy.isHostKeyFailure(
            GitError("Host key verification failed.")))
        XCTAssertTrue(NetworkAuthenticationPolicy.isChangedHostKey(
            GitError("WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!")))
        XCTAssertFalse(NetworkAuthenticationPolicy.isChangedHostKey(
            GitError("Host key verification failed.")))
    }

    // M10
    func testEventDuringBusyIsDeferredNotDropped() async throws {
        let queue = RepositoryFileRefresh(interval: .milliseconds(10))
        defer { queue.stop() }
        var canRefresh = false
        var received: [Set<String>] = []
        let refreshed = expectation(description: "Deferred refresh runs")
        queue.enqueue(.init(paths: ["a"]), canRefresh: { canRefresh }) { changes in
            received.append(changes.paths)
            refreshed.fulfill()
        }
        queue.enqueue(.init(paths: ["b"]), canRefresh: { canRefresh }) { _ in
            XCTFail("Queue is owned by the first enqueue")
        }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(received.isEmpty)
        canRefresh = true
        await fulfillment(of: [refreshed], timeout: 2)
        XCTAssertEqual(received, [["a", "b"]])
    }

    func testStopDropsDeferred() async throws {
        let queue = RepositoryFileRefresh(interval: .milliseconds(10))
        var received = 0
        queue.enqueue(.init(paths: ["a"]), canRefresh: { false }) { _ in received += 1 }
        try await Task.sleep(for: .milliseconds(50))
        queue.stop()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(received, 0)
    }

    // L3
    func testExplicitRefreshDuringAutomaticIsReplayed() throws {
        let repository = URL(fileURLWithPath: "/fixture")
        var gate = RepositoryRefreshGate()
        let automatic = try XCTUnwrap(gate.begin(for: repository, origin: .automatic))
        XCTAssertNil(gate.begin(for: repository, origin: .explicit))
        XCTAssertFalse(gate.consumePendingExplicitRefresh(for: repository),
                       "Replay only after the active read finishes")
        gate.finish(automatic)
        XCTAssertTrue(gate.consumePendingExplicitRefresh(for: repository))
        XCTAssertFalse(gate.consumePendingExplicitRefresh(for: repository))
    }

    // L4 (app part)
    func testCorruptBackupRefreshedOnSave() throws {
        let suite = "AuditFix5Session-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("corrupt-primary".utf8), forKey: "repositorySession.v1")
        defaults.set(Data("corrupt-backup".utf8), forKey: "repositorySession.v1.backup")
        var persistence = RepositorySessionPersistence(defaults: defaults)
        _ = persistence.restore()
        var session = RepositorySession()
        session.openRepositories = ["/repo"]
        session.activeRepository = "/repo"
        persistence.save(session)
        let backup = try XCTUnwrap(defaults.data(forKey: "repositorySession.v1.backup"))
        let decoded = try RepositorySession.decode(backup)
        XCTAssertEqual(decoded.openRepositories, ["/repo"])
    }

    // M7 (notice wording)
    func testPullNoticePartialAndCancelled() {
        let partial = PullResultNotice(outcome: PullOperationOutcome(
            conflicts: ["shared"], stashHash: "0123456789abcdef",
            changesRestored: false, partiallyRestored: true, restorationError: nil))
        XCTAssertTrue(partial.message.contains("0123456789ab"))
        let cancelled = PullResultNotice(error: PullRecoveryFailure(
            stashHash: "0123456789abcdef", message: "Pull cancelled", cancelled: true))
        XCTAssertTrue(cancelled.message.contains("0123456789ab"))
        XCTAssertNotEqual(partial.message, cancelled.message)
    }
}
