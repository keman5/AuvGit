import XCTest
@testable import GitCore

/// Phase 5: security policy is enforced at the GitProcess boundary, so
/// these tests exercise the policy directly and through a real command.
final class GitSecurityPolicyTests: XCTestCase {
    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("auvgit-policy-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testTransportOverrideArgumentsAreRejected() {
        for arguments in [
            ["-c", "protocol.ext.allow=always", "fetch", "ext::sh -c id"],
            ["-c", "protocol.fd.allow=user", "fetch", "fd::1"],
            ["-c", "protocol.allow=always", "fetch", "origin"],
            ["-c", "protocol.ext.allow", "fetch", "origin"],
            ["-c", "PROTOCOL.EXT.ALLOW=always", "fetch", "origin"],
            ["--config-env=protocol.ext.allow=EVIL", "fetch", "origin"],
            ["--config-env", "protocol.fd.allow=EVIL", "fetch", "origin"],
            ["-c", "include.path=/tmp/evil.gitconfig", "fetch", "origin"],
            ["-c", "includeIf.gitdir:/tmp/.path=/tmp/evil.gitconfig", "fetch", "origin"],
        ] {
            XCTAssertThrowsError(try GitSecurityPolicy.validateTransportArguments(arguments), "\(arguments)") {
                XCTAssertEqual(($0 as? GitError)?.message, GitSecurityPolicy.transportRejection)
                XCTAssertEqual(($0 as? GitError)?.category, .transportPolicy)
            }
        }
        for arguments in [
            ["-c", "protocol.ext.allow=never", "-c", "protocol.fd.allow=never", "fetch", "origin"],
            ["-c", "protocol.file.allow=always", "submodule", "update"],
            ["-c", "core.editor=true", "merge", "--continue"],
            ["-c", "credential.https://github.com.helper=!gh auth git-credential", "fetch", "origin"],
            // A `-c` after the subcommand is data, not global configuration.
            ["switch", "-c", "protocol.ext.allow=always"],
            ["status", "--porcelain=v1"],
        ] {
            XCTAssertNoThrow(try GitSecurityPolicy.validateTransportArguments(arguments), "\(arguments)")
        }
    }

    func testExtTransportCannotBeReenabledThroughExecutionLayer() async throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root.appendingPathComponent("repo"))
        let marker = root.appendingPathComponent("marker")
        for arguments in [
            ["-c", "protocol.ext.allow=always", "fetch", "ext::sh -c 'touch \(marker.path)'"],
            ["fetch", "ext::sh -c 'touch \(marker.path)'"],
        ] {
            do {
                _ = try await repo.workflowRead(arguments)
                XCTFail("ext transport executed: \(arguments)")
            } catch {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "\(arguments)")
        }
    }

    func testCloneSourceAllowlistRejectsCustomTransports() {
        for source in ["ext::sh -c id", "fd::1", "custom::thing"] {
            XCTAssertThrowsError(try GitSecurityPolicy.validateCloneSource(source), source)
            XCTAssertThrowsError(try GitRepository.validateCloneSource(source), source)
        }
        XCTAssertNoThrow(try GitSecurityPolicy.validateCloneSource("https://github.com/a/b.git"))
        XCTAssertNoThrow(try GitSecurityPolicy.validateCloneSource("git@github.com:a/b.git"))
    }

    func testThrownErrorsAreRedactedWithoutCredentialLease() async throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let fixture = root.appendingPathComponent("git-fixture")
        try Data("#!/bin/sh\necho 'fatal: token=supersecretvalue rejected' >&2\nexit 1\n".utf8)
            .write(to: fixture)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        do {
            _ = try await GitProcess.run(at: root, arguments: ["fetch", "origin"], executable: fixture.path)
            XCTFail("fixture must fail")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("supersecretvalue"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("[redacted]"), error.localizedDescription)
        }
        // The log path keeps the stronger redaction, remote URLs included.
        XCTAssertFalse(GitSecurityPolicy.redact("see https://user:pass@host.invalid/repo token=abc12345")
            .contains("host.invalid"))
    }

    func testFileTransportOptInIgnoresRepositoryLocalConfig() async throws {
        XCTAssertTrue(GitSecurityPolicy.fileTransportAllowed(global: "always\n", system: nil))
        XCTAssertTrue(GitSecurityPolicy.fileTransportAllowed(global: nil, system: "always"))
        XCTAssertFalse(GitSecurityPolicy.fileTransportAllowed(global: "never", system: "always"))
        XCTAssertFalse(GitSecurityPolicy.fileTransportAllowed(global: nil, system: nil))

        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root.appendingPathComponent("repo"))
        let userAllows = await GitSecurityPolicy.userAllowsFileTransport(at: repo.url)
        try XCTSkipIf(userAllows, "developer global/system config already allows file transport")
        _ = try await repo.workflowRead(["config", "--local", "protocol.file.allow", "always"])
        let allowed = await GitSecurityPolicy.userAllowsFileTransport(at: repo.url)
        XCTAssertFalse(allowed, "repository-local config must not opt itself into file transport")
    }

    func testCredentialLeaseIsScopedToTargetRemote() throws {
        let https = try XCTUnwrap(RemoteEndpoint.parse("https://example.com:8443/repo.git"))
        let ssh = try XCTUnwrap(RemoteEndpoint.parse("git@example.com:repo.git"))
        XCTAssertThrowsError(try GitSecurityPolicy.requireCredentialScope(
            endpoint: ssh, credential: .https(username: "u", password: "p")))
        XCTAssertThrowsError(try GitSecurityPolicy.requireCredentialScope(
            endpoint: https, credential: .ssh(username: "u", privateKey: URL(fileURLWithPath: "/tmp/key"), passphrase: nil)))
        XCTAssertNoThrow(try GitSecurityPolicy.requireCredentialScope(
            endpoint: https, credential: .https(username: "u", password: "p")))

        XCTAssertEqual(GitSecurityPolicy.httpsCredentialScope(host: "Example.COM", port: 443), "example.com")
        XCTAssertEqual(GitSecurityPolicy.httpsCredentialScope(host: "example.com", port: 8443), "example.com:8443")

        let lease = try HTTPSCredentialLease(
            source: XCTUnwrap(URL(string: "https://example.com:8443/repo.git")),
            credential: HTTPSCloneCredential(username: "user", password: "secret", saveToKeychain: false))
        defer { lease.remove() }
        XCTAssertTrue(lease.gitArguments.contains("credential.https://example.com:8443.helper="),
                      "\(lease.gitArguments)")
        XCTAssertFalse(lease.gitArguments.contains { $0.contains("other.example.com") })
    }

    func testErrorTaxonomy() {
        XCTAssertEqual(GitError("fatal: not a git repository (or any of the parent directories): .git",
                                exitCode: 128).category, .outsideRepository)
        XCTAssertEqual(GitError(GitSecurityPolicy.transportRejection).category, .transportPolicy)
        XCTAssertEqual(GitError("Invalid branch name").category, .invalidInput)
        XCTAssertEqual(GitError("fatal: Authentication failed for 'https://host.invalid/repo'").category,
                       .authentication)
        XCTAssertTrue(GitError("fatal: Authentication failed").maySucceedWithCredentials)
        XCTAssertEqual(GitError("fatal: Could not resolve host: host.invalid").category, .network)
        XCTAssertTrue(GitError("Connection reset by host.invalid port 22").isTransientNetworkFailure)
        XCTAssertEqual(GitError("Git operation timed out after 30 seconds.").category, .timeout)
        XCTAssertEqual(GitError("Git output exceeds the 32 MB display limit.").category, .outputLimit)
        XCTAssertEqual(GitError("error: Your local changes would be overwritten").category, .unknown)
        XCTAssertEqual(GitFailureClassification.category(of: CancellationError()), .cancelled)
        XCTAssertEqual(GitFailureClassification.category(of: GitError("Invalid revision")), .invalidInput)
    }
}
