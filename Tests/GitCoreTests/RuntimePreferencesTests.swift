import XCTest
@testable import GitCore

final class RuntimePreferencesTests: XCTestCase {
    func testIsolatedPreferencesAndReset() throws {
        let suite = "auvgit.tests.preferences." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = GitRuntimePreferences(defaults: defaults)
        XCTAssertEqual(settings.executablePath, "/usr/bin/git")
        XCTAssertNil(settings.timeout)
        XCTAssertTrue(settings.fetchPrune)
        XCTAssertThrowsError(try settings.setGit(path: "git", timeout: 120, cleanup: "default"))
        XCTAssertThrowsError(try settings.setGit(path: "/usr/bin/git", timeout: 0, cleanup: "default"))
        try settings.setGit(path: "/usr/bin/git", timeout: 300, cleanup: "strip")
        XCTAssertEqual(settings.timeout, 300)
        XCTAssertEqual(settings.commitCleanup, "strip")
        settings.resetGit()
        XCTAssertEqual(settings.commitCleanup, "default")
    }
    func testProxyValidationAndEnvironmentPrecedence() throws {
        let suite = "auvgit.tests.network." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = GitRuntimePreferences(defaults: defaults)
        XCTAssertThrowsError(try settings.setNetwork(mode: "manual", proxy: "https://user:secret@proxy:8080", ssh: "", prune: true))
        try settings.setNetwork(mode: "manual", proxy: "http://localhost:8080", ssh: "ssh -oBatchMode=yes", prune: false)
        let env = settings.environment(["HTTPS_PROXY": "old", "GIT_SSH_COMMAND": "existing", "KEEP": "yes"])
        XCTAssertNil(env["HTTPS_PROXY"])
        XCTAssertEqual(env["https_proxy"], "http://localhost:8080")
        XCTAssertEqual(env["GIT_SSH_COMMAND"], "existing")
        XCTAssertEqual(env["KEEP"], "yes")
        XCTAssertFalse(settings.fetchPrune)
        try settings.setNetwork(mode: "off", proxy: "", ssh: "", prune: true)
        XCTAssertNil(settings.environment(["all_proxy": "old"])["all_proxy"])
        settings.resetNetwork()
        XCTAssertEqual(settings.proxyMode, "inherit")
    }
    func testInheritModeFallsBackToSystemProxyAndPreservesExplicitEnvironment() throws {
        let suite = "auvgit.tests.systemProxy." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let system = SystemProxySettings(
            httpHost: "127.0.0.1", httpPort: 7890,
            httpsHost: "127.0.0.1", httpsPort: 7890,
            socksHost: "127.0.0.1", socksPort: 7890,
            exceptions: ["127.0.0.0/8", "169.254/16", "localhost", "*.local"]
        )
        let settings = GitRuntimePreferences(defaults: defaults, systemProxy: { system })
        let inherited = settings.environment(["PATH": "/usr/bin"])
        XCTAssertEqual(inherited["http_proxy"], "http://127.0.0.1:7890")
        XCTAssertEqual(inherited["https_proxy"], "http://127.0.0.1:7890")
        XCTAssertEqual(inherited["all_proxy"], "socks5h://127.0.0.1:7890")
        XCTAssertEqual(inherited["no_proxy"], "127.0.0.0/8,169.254.0.0/16,localhost,.local")

        let explicitProxy = settings.environment(["HTTPS_PROXY": "http://corp.example:3128"])
        XCTAssertEqual(explicitProxy["HTTPS_PROXY"], "http://corp.example:3128")
        XCTAssertNil(explicitProxy["http_proxy"])
        XCTAssertNil(explicitProxy["https_proxy"])
        XCTAssertNil(explicitProxy["all_proxy"])

        let explicitNoProxy = settings.environment(["NO_PROXY": "internal.example"])
        XCTAssertEqual(explicitNoProxy["https_proxy"], "http://127.0.0.1:7890")
        XCTAssertEqual(explicitNoProxy["NO_PROXY"], "internal.example")
        XCTAssertNil(explicitNoProxy["no_proxy"])

        try settings.setNetwork(mode: "off", proxy: "", ssh: "", prune: true)
        let disabled = settings.environment(["PATH": "/usr/bin"])
        XCTAssertNil(disabled["http_proxy"])
        XCTAssertNil(disabled["https_proxy"])
        XCTAssertNil(disabled["all_proxy"])
        XCTAssertNil(disabled["no_proxy"])

        try settings.setNetwork(mode: "manual", proxy: "http://manual.example:8080", ssh: "", prune: true)
        let manual = settings.environment(["PATH": "/usr/bin"])
        XCTAssertEqual(manual["http_proxy"], "http://manual.example:8080")
        XCTAssertEqual(manual["https_proxy"], "http://manual.example:8080")
        XCTAssertNil(manual["all_proxy"])
    }
    func testSystemProxyFormatsIPv6AndRejectsUnsafeEndpoints() {
        let suite = "auvgit.tests.systemProxyIPv6." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let ipv6 = GitRuntimePreferences(defaults: defaults, systemProxy: {
            SystemProxySettings(httpHost: "user:secret@127.0.0.1", httpPort: 7890,
                                httpsHost: "::1", httpsPort: 7890,
                                socksHost: "127.0.0.1", socksPort: 0)
        })
        let env = ipv6.environment([:])
        XCTAssertNil(env["http_proxy"])
        XCTAssertEqual(env["https_proxy"], "http://[::1]:7890")
        XCTAssertNil(env["all_proxy"])
    }
    func testGitExecutableValidation() async throws {
        let version = try await GitRuntimePreferences.validateExecutable("/usr/bin/git")
        XCTAssertTrue(version.hasPrefix("git version "))
        do { _ = try await GitRuntimePreferences.validateExecutable("/usr/bin/true"); XCTFail("Non-Git executable accepted") } catch {}
    }
    func testExplicitGlobalConfigurationFilePreservesOtherSettings() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try "[user]\n\tname = Original\n[custom]\n\tuntouched = yes\n".write(to: file, atomically: true, encoding: .utf8)
        let original = try await GlobalGitConfiguration.load(configFile: file)
        var edited = original; edited.name = "Changed"; edited.email = "test@example.invalid"; edited.signCommits = "true"
        try await edited.apply(changedFrom: original, configFile: file)
        let loaded = try await GlobalGitConfiguration.load(configFile: file)
        XCTAssertEqual(loaded.name, "Changed")
        XCTAssertEqual(loaded.email, "test@example.invalid")
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("untouched = yes"))
        edited = loaded; edited.email = ""
        try await edited.apply(changedFrom: loaded, configFile: file)
        let removed = try await GlobalGitConfiguration.load(configFile: file)
        XCTAssertEqual(removed.email, "")
        edited.signCommits = "invalid"
        do { try await edited.apply(changedFrom: removed, configFile: file); XCTFail("Invalid boolean accepted") } catch {}
    }

}
