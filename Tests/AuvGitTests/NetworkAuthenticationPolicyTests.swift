import XCTest
import CFNetwork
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
        let presented = await coordinator.presentIfNeeded(error: missing, repository: repository, operation: .pull, isCurrent: { true }) { _ in }
        XCTAssertTrue(presented)
        let requestID = try XCTUnwrap(coordinator.request?.id)
        await coordinator.submit(.init(credential: .https(username: "retry-user", password: "fixture-token"), sshPort: nil),
                                 requestID: requestID, isCurrent: { true })
        let rejected = GitError("remote: Invalid username or token.\nfatal: Authentication failed for 'https://github.com/example/fixture.git/'")
        let retried = await coordinator.presentIfNeeded(error: rejected, repository: repository, operation: .pull, isCurrent: { true }) { _ in }
        XCTAssertTrue(retried)
        XCTAssertEqual(coordinator.request?.preferredUsername, "retry-user")
        XCTAssertNotNil(coordinator.submissionError)
        XCTAssertFalse(coordinator.submissionError?.contains("fixture-token") ?? true)
        coordinator.cancel()
    }

    @MainActor
    func testRemoteChangeBetweenPromptAndSubmissionDoesNotDispatchRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitProcess.run(at: root, arguments: ["init", "-b", "main"])
        _ = try await GitProcess.run(at: root, arguments: ["remote", "add", "origin", "https://original.example.invalid/fixture.git"])
        let repository = GitRepository(url: root)
        let coordinator = RemoteAuthenticationCoordinator()
        let failure = GitError("fatal: could not read Username: terminal prompts disabled")
        let presented = await coordinator.presentIfNeeded(error: failure, repository: repository, operation: .push, isCurrent: { true }) { _ in
            XCTFail("A changed destination must not receive the credential")
        }
        XCTAssertTrue(presented)
        let request = try XCTUnwrap(coordinator.request)
        _ = try await GitProcess.run(at: root, arguments: ["remote", "set-url", "origin", "https://different.example.invalid/fixture.git"])

        await coordinator.submit(.init(credential: .https(username: "fixture-user", password: "fixture-token"), sshPort: nil),
                                 requestID: request.id, isCurrent: { true })

        XCTAssertEqual(coordinator.request?.id, request.id)
        XCTAssertEqual(coordinator.submissionError, networkText("authenticationTargetChanged"))
        XCTAssertFalse(coordinator.isSubmitting)
    }

    @MainActor
    func testCancellingAuthenticationWhileRemoteIsResolvingPreventsPrompt() async throws {
        try await checkObsoleteAuthenticationLookup(cancel: true)
    }

    @MainActor
    func testReplacingRepositoryWhileRemoteIsResolvingPreventsPrompt() async throws {
        try await checkObsoleteAuthenticationLookup(cancel: false)
    }

    @MainActor
    private func checkObsoleteAuthenticationLookup(cancel: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitProcess.run(at: root, arguments: ["init", "-b", "main"])
        _ = try await GitProcess.run(at: root, arguments: ["remote", "add", "origin", "https://example.invalid/repository.git"])
        let wrapper = root.appendingPathComponent(".git/resolve-remote")
        try """
        #!/bin/sh
        for arg in "$@"; do
            if [ "$arg" = get-url ]; then
                touch .git/remote-lookup-started
                attempts=0
                while [ ! -f .git/release-remote-lookup ] && [ "$attempts" -lt 300 ]; do
                    sleep 0.01
                    attempts=$((attempts + 1))
                done
            fi
        done
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let key = "auvgit.git.executablePath", previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(wrapper.path, forKey: key)
        let coordinator = RemoteAuthenticationCoordinator()
        let repository = GitRepository(url: root)
        let store = RepositoryStore(persistsSession: false)
        store.repository = repository
        defer { store.closeTransientSession() }
        let failure = GitError("fatal: could not read Username: terminal prompts disabled")
        let lookup = Task {
            await coordinator.presentIfNeeded(error: failure, repository: repository, operation: .pull,
                isCurrent: { store.canPresentAuthentication(for: repository) }) { _ in
                XCTFail("No credential was submitted")
            }
        }
        let started = root.appendingPathComponent(".git/remote-lookup-started")
        let release = root.appendingPathComponent(".git/release-remote-lookup")
        defer {
            lookup.cancel()
            try? Data().write(to: release)
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !FileManager.default.fileExists(atPath: started.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path))
        if cancel { coordinator.cancel() }
        else { store.repository = nil }
        try Data().write(to: release)

        let presented = await lookup.value
        XCTAssertFalse(presented)
        XCTAssertNil(coordinator.request)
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
            credentialSaveTarget: nil,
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

    /// The safe.bareRepository relaxation must be handed to the pack child
    /// itself: a parent -c is stripped from transport children, so a local
    /// bare endpoint under safe.bareRepository=explicit still fails. It must
    /// never be added for a network endpoint, where the pack command would
    /// run on the server.
    func testLocalEndpointPackArgumentsOnlyForLocalEndpoints() {
        for endpoint in ["/tmp/remote.git", "../remote.git", "file:///tmp/remote.git"] {
            let receive = GitProcess.localEndpointReceivePackArguments(endpoint)
            XCTAssertEqual(receive.count, 1, endpoint)
            XCTAssertTrue(receive[0].hasPrefix("--receive-pack="), endpoint)
            XCTAssertTrue(receive[0].contains("-c safe.bareRepository=all receive-pack"), endpoint)
            let upload = GitProcess.localEndpointUploadPackArguments(endpoint)
            XCTAssertEqual(upload.count, 1, endpoint)
            XCTAssertTrue(upload[0].hasPrefix("--upload-pack="), endpoint)
            XCTAssertTrue(upload[0].contains("-c safe.bareRepository=all upload-pack"), endpoint)
        }
        for endpoint in ["https://example.com/repo.git", "ssh://git@example.com/repo.git",
                         "git@example.com:repo.git", "example.com:repo.git"] {
            XCTAssertTrue(GitProcess.localEndpointReceivePackArguments(endpoint).isEmpty, endpoint)
            XCTAssertTrue(GitProcess.localEndpointUploadPackArguments(endpoint).isEmpty, endpoint)
        }
    }

    func testSystemProxyReaderParsesEnabledCFNetworkProxies() {
        let dictionary: [String: Any] = [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: 7890,
            kCFNetworkProxiesHTTPSEnable as String: 1,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: 7890,
            kCFNetworkProxiesSOCKSEnable as String: 0,
            kCFNetworkProxiesSOCKSProxy as String: "127.0.0.1",
            kCFNetworkProxiesSOCKSPort as String: 1080,
            kCFNetworkProxiesExceptionsList as String: ["127.0.0.0/8", "localhost", "*.local"],
        ]
        let parsed = SystemProxyReader.parse(dictionary)
        XCTAssertEqual(parsed, SystemProxySettings(
            httpHost: "127.0.0.1", httpPort: 7890,
            httpsHost: "127.0.0.1", httpsPort: 7890,
            socksHost: nil, socksPort: nil,
            exceptions: ["127.0.0.0/8", "localhost", "*.local"]
        ))
        XCTAssertNil(SystemProxyReader.parse([kCFNetworkProxiesHTTPEnable as String: 0]))
    }

    @MainActor
    func testAuthenticationTargetProbesSuppressRoutineReadLogPollution() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitProcess.run(at: root, arguments: ["init", "-b", "main"])
        _ = try await GitProcess.run(at: root, arguments: ["remote", "add", "origin", "https://github.com/example/fixture.git"])
        let coordinator = RemoteAuthenticationCoordinator()
        let repository = GitRepository(url: root)
        final class OperationCollector: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var values: [String] = []
            func append(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
        }
        let loggedOperations = OperationCollector()
        let observer = NotificationCenter.default.addObserver(forName: GitCommandLog.notification, object: nil, queue: nil) { notification in
            guard let record = notification.object as? GitCommandRecord, record.directory == root.path else { return }
            loggedOperations.append(record.operation)
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        _ = await coordinator.credential(for: repository, operation: .push)
        let sslError = GitError("fatal: unable to access 'https://github.com/example/fixture.git/': LibreSSL SSL_connect: SSL_ERROR_SYSCALL in connection to github.com:443")
        let presented = await coordinator.presentIfNeeded(error: sslError, repository: repository, operation: .push, isCurrent: { true }) { _ in }

        XCTAssertFalse(presented)
        XCTAssertEqual(loggedOperations.values, [])
    }
}
