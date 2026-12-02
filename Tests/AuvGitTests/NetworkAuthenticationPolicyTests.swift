import XCTest
@testable import AuvGit
@testable import GitCore

final class NetworkAuthenticationPolicyTests: XCTestCase {
    func testHTTPSPromptRequiresHTTPSAuthenticationFailure() throws {
        let endpoint = try XCTUnwrap(RemoteEndpoint.parse("https://gitlab.example.com/group/project.git"))
        let authentication = GitError("fatal: could not read Username for 'https://gitlab.example.com': terminal prompts disabled")
        XCTAssertEqual(NetworkAuthenticationPolicy.prompt(for: authentication, endpoint: endpoint), .https)

        let connection = GitError("fatal: unable to access: Could not resolve host: gitlab.example.com")
        XCTAssertNil(NetworkAuthenticationPolicy.prompt(for: connection, endpoint: endpoint))
    }

    func testSSHPromptRequiresPublicKeyFailure() throws {
        let endpoint = try XCTUnwrap(RemoteEndpoint.parse("git@gitlab.example.com:group/project.git"))
        let authentication = GitError("git@gitlab.example.com: Permission denied (publickey).")
        XCTAssertEqual(NetworkAuthenticationPolicy.prompt(for: authentication, endpoint: endpoint), .ssh)

        let hostKey = GitError("Host key verification failed.")
        XCTAssertNil(NetworkAuthenticationPolicy.prompt(for: hostKey, endpoint: endpoint))
    }

    func testProtocolMismatchDoesNotOfferWrongForm() throws {
        let ssh = try XCTUnwrap(RemoteEndpoint.parse("git@gitlab.example.com:group/project.git"))
        let httpsFailure = GitError("fatal: could not read Username: terminal prompts disabled")
        XCTAssertNil(NetworkAuthenticationPolicy.prompt(for: httpsFailure, endpoint: ssh))
    }

    func testHTTPSDraftRequiresUsernameAndSecret() throws {
        let endpoint = try XCTUnwrap(RemoteEndpoint.parse("https://gitlab.example.com/group/project.git"))
        var draft = RemoteAuthenticationDraft(endpoint: endpoint, preferredUsername: "alice")
        XCTAssertEqual(draft.method, .accessToken)
        XCTAssertNil(draft.submission)
        draft.token = "token"
        guard case let .https(username, password)? = draft.submission?.credential else { return XCTFail("Expected HTTPS credential") }
        XCTAssertEqual(username, "alice")
        XCTAssertEqual(password, "token")

        draft.method = .accountPassword
        XCTAssertNil(draft.submission)
        draft.password = "password"
        guard case let .https(passwordUsername, accountPassword)? = draft.submission?.credential else { return XCTFail("Expected password credential") }
        XCTAssertEqual(passwordUsername, "alice")
        XCTAssertEqual(accountPassword, "password")
    }

    func testGitHubRejectsGitLabTokenWithoutSendingIt() throws {
        let endpoint = try XCTUnwrap(RemoteEndpoint.parse("https://github.com/keman5/Rayon.git"))
        var draft = RemoteAuthenticationDraft(endpoint: endpoint, preferredUsername: "keman5")
        draft.token = "glpat-fixture-not-a-real-token"
        XCTAssertNil(draft.submission)
        draft.token = "github_pat_fixture"
        XCTAssertNotNil(draft.submission)
    }

    func testTokenIssuerCheckDoesNotGuessCustomHostsOrUnknownTokenFormats() throws {
        for url in ["https://gitlab.example.com/group/project.git", "https://github.example.com/group/project.git"] {
            let endpoint = try XCTUnwrap(RemoteEndpoint.parse(url))
            var draft = RemoteAuthenticationDraft(endpoint: endpoint, preferredUsername: "alice")
            for token in ["glpat-fixture", "github_pat_fixture", "custom-app-password"] {
                draft.token = token
                XCTAssertNotNil(draft.submission)
            }
        }
    }

    @MainActor
    func testRejectedCredentialKeepsUsernameAndExplainsFailureOnRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitProcess.run(at: root, arguments: ["init", "-b", "main"])
        _ = try await GitProcess.run(at: root, arguments: ["remote", "add", "origin", "https://github.com/example/fixture.git"])
        let coordinator = RemoteAuthenticationCoordinator()
        let repository = GitRepository(url: root)
        let missing = GitError("fatal: could not read Username: terminal prompts disabled")
        let presented = await coordinator.presentIfNeeded(error: missing, repository: repository, operation: .pull) { _ in }
        XCTAssertTrue(presented)
        coordinator.submit(.init(credential: .https(username: "retry-user", password: "fixture-token"), sshPort: nil))
        let rejected = GitError("remote: Invalid username or token.\nfatal: Authentication failed for 'https://github.com/example/fixture.git/'")
        let retried = await coordinator.presentIfNeeded(error: rejected, repository: repository, operation: .pull) { _ in }
        XCTAssertTrue(retried)
        XCTAssertEqual(coordinator.request?.preferredUsername, "retry-user")
        XCTAssertNotNil(coordinator.submissionError)
        XCTAssertFalse(coordinator.submissionError?.contains("fixture-token") ?? true)
        coordinator.cancel()
    }

    func testSSHDraftRequiresExistingPrivateKey() throws {
        let endpoint = try XCTUnwrap(RemoteEndpoint.parse("git@gitlab.example.com:group/project.git"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = directory.appendingPathComponent("id_ed25519")
        try Data("fixture".utf8).write(to: key)

        var draft = RemoteAuthenticationDraft(endpoint: endpoint, preferredUsername: nil)
        XCTAssertEqual(draft.method, .sshPrivateKey)
        XCTAssertEqual(draft.sshUsername, "git")
        XCTAssertNil(draft.submission)
        draft.privateKey = key; draft.passphrase = "passphrase"; draft.sshPort = "2222"
        guard let submission = draft.submission,
              case let .ssh(username, privateKey, passphrase) = submission.credential else { return XCTFail("Expected SSH credential") }
        XCTAssertEqual(username, "git")
        XCTAssertEqual(privateKey.path, key.path)
        XCTAssertEqual(passphrase, "passphrase")
        XCTAssertEqual(submission.sshPort, 2222)
    }

    func testHTTPSDraftCanChooseSSHWithoutReusingHTTPSSecrets() throws {
        let endpoint = try XCTUnwrap(RemoteEndpoint.parse("https://gitlab.example.com/group/project.git"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = directory.appendingPathComponent("id_ed25519")
        try Data("fixture".utf8).write(to: key)
        var draft = RemoteAuthenticationDraft(endpoint: endpoint, preferredUsername: "alice")
        draft.token = "token-value"
        draft.method = .sshPrivateKey
        draft.privateKey = key

        guard let submission = draft.submission,
              case let .ssh(username, _, passphrase) = submission.credential else { return XCTFail("Expected SSH credential") }
        XCTAssertEqual(username, "git")
        XCTAssertNil(passphrase)
    }

    func testSSHRemoteRejectsHTTPSCredentialMethods() throws {
        let endpoint = try XCTUnwrap(RemoteEndpoint.parse("ssh://git@gitlab.example.com/group/project.git"))
        var draft = RemoteAuthenticationDraft(endpoint: endpoint, preferredUsername: "git")

        draft.method = .accessToken
        draft.httpsUsername = "alice"
        draft.token = "token"
        XCTAssertNil(draft.submission)

        draft.method = .accountPassword
        draft.password = "password"
        XCTAssertNil(draft.submission)
    }

    func testRemoteMigrationRetryRequiresFreshPushPreparation() throws {
        let key = FileManager.default.temporaryDirectory.appendingPathComponent("id_ed25519")
        let context = RemoteAuthenticationRetryContext(
            credential: .ssh(username: "git", privateKey: key, passphrase: nil),
            saveCredential: false,
            remoteChanged: true
        )

        XCTAssertTrue(context.acceptsMigratedPushIdentity)
        XCTAssertTrue(context.requiresFreshForcePushPreparation)
    }

    @MainActor
    func testFirstPushDispatchUsesChosenBranchAndReportsCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let local = root.appendingPathComponent("local")
        let remote = root.appendingPathComponent("remote.git")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitProcess.run(at: local, arguments: ["init", "-b", "main"])
        _ = try await GitProcess.run(at: remote, arguments: ["init", "--bare"])
        _ = try await GitProcess.run(at: local, arguments: ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
            "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "Initial"])
        _ = try await GitProcess.run(at: local, arguments: ["remote", "add", "chosen", remote.path])
        let repository = GitRepository(url: local)
        let pending = try await repository.firstPushRequest()
        let prompt = FirstBranchPushPrompt(repository: repository, request: try XCTUnwrap(pending))
        let store = RepositoryStore(persistsSession: false)
        store.repository = repository
        store.repositoryURL = repository.url
        defer { store.closeTransientSession() }
        let pushed = expectation(description: "First push completed")
        let authentication = RemoteAuthenticationCoordinator()

        store.submitFirstBranchPush(prompt, remote: "chosen", branch: "review/selected", authentication: authentication, onError: {
            XCTAssertNil($0)
        }, onSuccess: { pushed.fulfill() })

        await fulfillment(of: [pushed], timeout: 5)
        let revision = try await GitRepository(url: remote).workflowRevision("refs/heads/review/selected")
        let branches = try await repository.branches()
        XCTAssertEqual(revision, prompt.request.commit)
        XCTAssertEqual(branches.first(where: \.isCurrent)?.upstream, "chosen/review/selected")
    }
}
