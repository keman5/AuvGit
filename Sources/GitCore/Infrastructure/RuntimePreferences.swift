import Foundation

/// App-local options. Never writes repository or global Git configuration.
///
/// This is GitCore's own settings registry: the module cannot depend on the
/// AuvGit target's SettingsStore, so its keys are declared once here and
/// every read/write goes through them. Key names and defaults are the
/// historical ones; the AuvGit-side registry documents the boundary.
// Immutable wrapper around UserDefaults, which is documented as
// thread-safe but is not Sendable in the SDK; hence unchecked.
public struct SystemProxySettings: Equatable, Sendable {
    public let httpHost: String?
    public let httpPort: Int?
    public let httpsHost: String?
    public let httpsPort: Int?
    public let socksHost: String?
    public let socksPort: Int?
    public let exceptions: [String]

    public init(httpHost: String? = nil, httpPort: Int? = nil,
                httpsHost: String? = nil, httpsPort: Int? = nil,
                socksHost: String? = nil, socksPort: Int? = nil,
                exceptions: [String] = []) {
        self.httpHost = httpHost; self.httpPort = httpPort
        self.httpsHost = httpsHost; self.httpsPort = httpsPort
        self.socksHost = socksHost; self.socksPort = socksPort
        self.exceptions = exceptions
    }

    func endpointURL(scheme: String, host: String?, port: Int?) -> String? {
        guard let host, !host.isEmpty, let port, (1...65535).contains(port),
              host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              host.rangeOfCharacter(from: .controlCharacters) == nil,
              !host.contains(where: { "@/?#\\".contains($0) }) else { return nil }
        let formattedHost = (host.contains(":") && !(host.hasPrefix("[") && host.hasSuffix("]"))) ? "[\(host)]" : host
        let candidate = "\(scheme)://\(formattedHost):\(port)"
        guard let components = URLComponents(string: candidate),
              components.host != nil, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        return candidate
    }

    var formattedNoProxy: String? {
        let items = exceptions.compactMap { raw -> String? in
            let entry = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty,
                  entry.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  entry.rangeOfCharacter(from: .controlCharacters) == nil,
                  !entry.contains(",") else { return nil }
            if entry.hasPrefix("*."), entry.count > 2 {
                return String(entry.dropFirst())
            }
            if let slash = entry.firstIndex(of: "/"),
               let prefix = Int(entry[entry.index(after: slash)...]), (0...32).contains(prefix) {
                let octets = entry[..<slash].split(separator: ".", omittingEmptySubsequences: false)
                if (1...3).contains(octets.count),
                   octets.allSatisfy({ Int($0).map({ (0...255).contains($0) }) ?? false }) {
                    let padded = octets.map(String.init) + Array(repeating: "0", count: 4 - octets.count)
                    return padded.joined(separator: ".") + "/" + String(prefix)
                }
            }
            return entry
        }
        return items.isEmpty ? nil : items.joined(separator: ",")
    }
}

public final class GitRuntimePreferences: @unchecked Sendable {
    public static let shared = GitRuntimePreferences()
    public static let timeoutChoices: [TimeInterval] = [120, 300, 600, 1_200, 1_800, 3_600, 7_200]
    private static let proxyReaderLock = NSLock()
    nonisolated(unsafe) private static var defaultSystemProxyReader: @Sendable () -> SystemProxySettings? = { nil }
    public static func setSystemProxyReader(_ reader: @escaping @Sendable () -> SystemProxySettings?) {
        proxyReaderLock.lock(); defaultSystemProxyReader = reader; proxyReaderLock.unlock()
    }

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
    private let customSystemProxy: (@Sendable () -> SystemProxySettings?)?
    public init(defaults: UserDefaults = .standard, systemProxy: (@Sendable () -> SystemProxySettings?)? = nil) {
        self.defaults = defaults
        self.customSystemProxy = systemProxy
    }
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
    private func resolvedSystemProxy() -> SystemProxySettings? {
        if let customSystemProxy { return customSystemProxy() }
        Self.proxyReaderLock.lock()
        let reader = Self.defaultSystemProxyReader
        Self.proxyReaderLock.unlock()
        return reader()
    }

    public func environment(_ original: [String: String]) -> [String: String] {
        var env = original
        if proxyMode == "inherit" {
            let proxyKeys = ["http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"]
            let hasExplicitProxy = proxyKeys.contains { !(env[$0]?.isEmpty ?? true) }
            if !hasExplicitProxy, let system = resolvedSystemProxy() {
                var applied = false
                if let http = system.endpointURL(scheme: "http", host: system.httpHost, port: system.httpPort) {
                    env["http_proxy"] = http; applied = true
                }
                if let https = system.endpointURL(scheme: "http", host: system.httpsHost, port: system.httpsPort) {
                    env["https_proxy"] = https; applied = true
                }
                if let socks = system.endpointURL(scheme: "socks5h", host: system.socksHost, port: system.socksPort) {
                    env["all_proxy"] = socks; applied = true
                }
                let hasExplicitNoProxy = !(env["no_proxy"]?.isEmpty ?? true) || !(env["NO_PROXY"]?.isEmpty ?? true)
                if applied, !hasExplicitNoProxy, let noProxy = system.formattedNoProxy {
                    env["no_proxy"] = noProxy
                }
            }
        } else {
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
