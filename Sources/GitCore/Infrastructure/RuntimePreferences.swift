import Foundation

/// App-local options. Never writes repository or global Git configuration.
///
/// This is GitCore's own settings registry: the module cannot depend on the
/// AuvGit target's SettingsStore, so its keys are declared once here and
/// every read/write goes through them. Key names and defaults are the
/// historical ones; the AuvGit-side registry documents the boundary.
// Immutable wrapper around UserDefaults, which is documented as
// thread-safe but is not Sendable in the SDK; hence unchecked.
public final class GitRuntimePreferences: @unchecked Sendable {
    public static let shared = GitRuntimePreferences()
    public static let timeoutChoices: [TimeInterval] = [120, 300, 600, 1_200, 1_800, 3_600, 7_200]

    /// Every key this module persists, with its historical name.
    private enum Key {
        static let executablePath = "auvgit.git.executablePath"
        static let timeout = "auvgit.git.timeout"
        static let commitCleanup = "auvgit.git.commitCleanup"
        static let proxyMode = "auvgit.network.proxyMode"
        static let proxyURL = "auvgit.network.proxyURL"
        static let sshCommand = "auvgit.network.sshCommand"
        static let fetchPrune = "auvgit.network.fetchPrune"
        static let gitKeys = [executablePath, timeout, commitCleanup]
        static let networkKeys = [proxyMode, proxyURL, sshCommand, fetchPrune]
    }

    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public var executablePath: String { defaults.string(forKey: Key.executablePath) ?? "/usr/bin/git" }
    public var timeout: TimeInterval? {
        guard defaults.object(forKey: Key.timeout) != nil else { return nil }
        let value = defaults.double(forKey: Key.timeout)
        guard value > 0 else { return nil }
        return Self.timeoutChoices.min { abs($0 - value) < abs($1 - value) }
    }
    public var commitCleanup: String { let v = defaults.string(forKey: Key.commitCleanup) ?? "default"; return ["default", "whitespace", "strip", "verbatim"].contains(v) ? v : "default" }
    public var proxyMode: String { defaults.string(forKey: Key.proxyMode) ?? "inherit" }
    public var proxyURL: String { defaults.string(forKey: Key.proxyURL) ?? "" }
    public var sshCommand: String { defaults.string(forKey: Key.sshCommand) ?? "" }
    public var fetchPrune: Bool { defaults.object(forKey: Key.fetchPrune) == nil ? true : defaults.bool(forKey: Key.fetchPrune) }
    public func setGit(path: String, timeout: TimeInterval?, cleanup: String) throws {
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { throw GitError("Choose an absolute path to an executable Git binary.") }
        guard timeout.map(Self.timeoutChoices.contains) ?? true, ["default", "whitespace", "strip", "verbatim"].contains(cleanup) else { throw GitError("Invalid Git preferences.") }
        defaults.set(path, forKey: Key.executablePath); defaults.set(timeout ?? 0, forKey: Key.timeout); defaults.set(cleanup, forKey: Key.commitCleanup)
    }
    public func setNetwork(mode: String, proxy: String, ssh: String, prune: Bool) throws {
        guard ["inherit", "off", "manual"].contains(mode) else { throw GitError("Invalid proxy mode.") }
        if mode == "manual" {
            guard let u = URLComponents(string: proxy), ["http", "https"].contains(u.scheme ?? ""), let host = u.host, !host.isEmpty, u.user == nil, u.password == nil, u.query == nil, u.fragment == nil else { throw GitError("Enter an HTTP(S) proxy URL without credentials, query or fragment.") }
        }
        guard !ssh.contains("\n"), !ssh.contains("\0") else { throw GitError("SSH command must be one line.") }
        defaults.set(mode, forKey: Key.proxyMode); defaults.set(mode == "manual" ? proxy : "", forKey: Key.proxyURL); defaults.set(ssh, forKey: Key.sshCommand); defaults.set(prune, forKey: Key.fetchPrune)
    }
    public func environment(_ original: [String: String]) -> [String: String] {
        var env = original
        if proxyMode != "inherit" {
            for key in ["http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "no_proxy", "NO_PROXY"] { env.removeValue(forKey: key) }
            if proxyMode == "manual" { env["http_proxy"] = proxyURL; env["https_proxy"] = proxyURL }
        }
        // Explicit environment always wins; Git itself interprets GIT_SSH_COMMAND.
        if env["GIT_SSH_COMMAND"] == nil, !sshCommand.isEmpty { env["GIT_SSH_COMMAND"] = sshCommand }
        return env
    }
    public func resetGit() { for key in Key.gitKeys { defaults.removeObject(forKey: key) } }
    public func resetNetwork() { for key in Key.networkKeys { defaults.removeObject(forKey: key) } }
    public static func validateExecutable(_ path: String) async throws -> String {
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { throw GitError("Choose an absolute path to an executable Git binary.") }
        let output = try await GitProcess.run(at: FileManager.default.temporaryDirectory, arguments: ["--version"], timeout: 10, executable: path)
        guard output.text.hasPrefix("git version ") else { throw GitError("The selected executable is not Git.") }
        return output.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
