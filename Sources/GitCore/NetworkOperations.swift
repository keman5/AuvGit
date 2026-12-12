import Foundation
import CryptoKit

public enum NetworkOperation: String, CaseIterable, Sendable { case fetch, pull, pushPreview, push }
public struct NetworkProgress: Equatable, Sendable {
    public let message: String
    public let fraction: Double?
}
public enum GitProgressParser {
    public static func parse(_ line: String) -> NetworkProgress? {
        let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let safe = GitCommandLog.redact(clean)
        let regex = try! NSRegularExpression(pattern: #"(\d{1,3})%"#)
        if let match = regex.firstMatch(in: safe, range: NSRange(location: 0, length: safe.utf16.count)), let value = Double((safe as NSString).substring(with: match.range(at: 1))) {
            return NetworkProgress(message: safe, fraction: min(1, max(0, value / 100)))
        }
        return NetworkProgress(message: safe, fraction: nil)
    }
    /// Retains the original URL-only sanitization for callers of this API.
    public static func redact(_ text: String) -> String { GitCommandLog.redactRemoteURLs(text) }
}
final class ProgressLines: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = ""
    private let callback: @Sendable (NetworkProgress) -> Void
    init(_ callback: @escaping @Sendable (NetworkProgress) -> Void) { self.callback = callback }
    func accept(_ chunk: String) {
        lock.lock()
        pending += chunk
        let pieces = pending.components(separatedBy: CharacterSet.newlines)
        pending = pieces.last ?? ""
        if pending.utf16.count > 65_536 { pending = "" }
        let events = pieces.dropLast().compactMap(GitProgressParser.parse)
        lock.unlock()
        events.forEach(callback)
    }
    func finish() { lock.lock(); let value = pending; pending = ""; lock.unlock(); if let event = GitProgressParser.parse(value) { callback(event) } }
}
public struct NetworkOperationResult: Sendable {
    public let output: String
    public let pullOutcome: PullOperationOutcome?
    public let fetchOutcome: FetchOperationOutcome?
    /// Remotes that failed during a multi-remote fetch while others succeeded.
    public let failedRemotes: [String]
    public init(output: String, pullOutcome: PullOperationOutcome? = nil, fetchOutcome: FetchOperationOutcome? = nil,
                failedRemotes: [String] = []) {
        self.output = output; self.pullOutcome = pullOutcome; self.fetchOutcome = fetchOutcome
        self.failedRemotes = failedRemotes
    }
}
/// A fetch failure attributed to one remote, so authentication prompts and
/// retries target that remote instead of the branch's default remote.
public struct NetworkRemoteFailure: LocalizedError, Sendable {
    public let remote: String
    public let message: String
    public var errorDescription: String? { "Fetch from remote '\(remote)' failed: " + message }
    public init(remote: String, message: String) { self.remote = remote; self.message = message }
}
public struct CredentialConfiguration: Sendable {
    public let helpers: [String]
    public let sshAgentAvailable: Bool
}
enum NetworkAuthentication {
    struct CommandOptions {
        let arguments: [String]
        let environment: [String: String]
        let endpoint: RemoteEndpoint?

        static var configured: Self {
            Self(arguments: NetworkAuthentication.arguments, environment: [:], endpoint: nil)
        }
    }

    static func withCredential<T>(_ credential: NetworkCredential?, at directory: URL, endpoint: () async throws -> RemoteEndpoint,
                                  run: (CommandOptions) async throws -> T) async throws -> T {
        guard let credential else {
            return try await run(.configured)
        }
        let resolved = try await endpoint()
        let lease = try NetworkCredentialLease(endpoint: resolved, credential: credential, workingDirectory: directory)
        defer { lease.remove() }
        let options = CommandOptions(arguments: lease.gitArguments, environment: lease.environment, endpoint: resolved)
        return try await GitCommandLog.$privateCredentials.withValue(GitCommandLog.privateCredentials + lease.privateValues) {
            try await run(options)
        }
    }

    // Command-local configuration leaves repository and global credential settings untouched.
    // Existing helpers are tried first; gh supplies an already signed-in GitHub account.
    static func arguments(ghPath: String?) -> [String] {
        guard let ghPath else { return [] }
        let quoted = "'" + ghPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return ["-c", "credential.https://github.com.helper=!\(quoted) auth git-credential"]
    }
    static var arguments: [String] {
        let path = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        return arguments(ghPath: path)
    }
}
extension GitRepository {
    /// Hash configuration rather than retaining or displaying remote URLs that can contain credentials.
    public func networkPreviewIdentity() async throws -> String {
        var bytes = Data()
        for arguments in [["show-ref"], ["symbolic-ref", "--quiet", "HEAD"], ["config", "--get-regexp", "^(remote\\..*|branch\\..*|push\\..*)$"]] {
            let output = try await GitProcess.run(at: url, arguments: arguments, allowedCodes: [0, 1])
            bytes.append(output.data); bytes.append(0)
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    public func runNetwork(_ operation: NetworkOperation, credential: NetworkCredential? = nil, remoteName: String? = nil,
                           credentialsByRemote: [String: NetworkCredential] = [:],
                           progress: @escaping @Sendable (NetworkProgress) -> Void) async throws -> NetworkOperationResult {
        var destination: [String] = []
        if let remoteName {
            let remotes = try await workflowRead(["remote"]).split(separator: "\n").map(String.init)
            guard remotes.contains(remoteName), !remoteName.hasPrefix("-") else { throw GitError("Unknown remote") }
            guard operation == .fetch || operation == .pull else { throw GitError("Explicit remotes are supported for fetch and pull only.") }
            destination = ["--", remoteName]
            if operation == .pull {
                let branch = try await workflowRead(["symbolic-ref", "--quiet", "--short", "HEAD"]).trimmingCharacters(in: .newlines)
                let tracked = try await GitProcess.run(at: url, arguments: ["config", "--get", "branch." + branch + ".remote"], allowedCodes: [0, 1]).text.trimmingCharacters(in: .newlines)
                let merged = try await GitProcess.run(at: url, arguments: ["config", "--get-all", "branch." + branch + ".merge"], allowedCodes: [0, 1]).text.split(separator: "\n").map(String.init)
                guard tracked == remoteName, merged.count == 1, let ref = merged.first, ref.hasPrefix("refs/heads/") else {
                    throw GitError("Current branch does not track the selected remote.")
                }
                destination.append(ref)
            }
        }
        let fetchArguments = ["fetch", "--progress", GitRuntimePreferences.shared.fetchPrune ? "--prune" : "--no-prune"]
        let args: [String]
        switch operation {
        case .fetch: args = fetchArguments + (remoteName == nil ? ["--all"] : []) + destination
        case .pull: args = ["pull", "--rebase", "--ff", "--no-autostash", "--progress"] + destination
        case .pushPreview: args = ["push", "--dry-run", "--porcelain", "--progress", "--recurse-submodules=no"]
        case .push: args = ["push", "--porcelain", "--progress", "--recurse-submodules=no"]
        }
        let before = operation == .fetch ? try await fetchTrackingSnapshot(remote: remoteName) : nil
        let lines = ProgressLines(progress)
        defer { lines.finish() }
        if let before, operation == .fetch, remoteName == nil {
            let remotes = try await workflowRead(["remote"]).split(separator: "\n").map(String.init)
            if remotes.count > 1 {
                return try await fetchAllRemotes(remotes, credential: credential,
                                                 credentialsByRemote: credentialsByRemote,
                                                 before: before, arguments: fetchArguments,
                                                 progress: { lines.accept($0) })
            }
        }
        if let before, remoteName == nil, let credential, case .ssh = credential {
            let target = try await remoteAuthenticationTarget(for: .fetch)
            return try await fetchAllWithSSHCredential(credential, target: target, before: before, arguments: fetchArguments,
                                                       progress: { lines.accept($0) })
        }
        return try await NetworkAuthentication.withCredential(credential, at: url, endpoint: {
            try await remoteAuthenticationTarget(for: operation, remoteName: remoteName).endpoint
        }) { authentication in
            if operation == .pull {
                return try await pullWithRecovery(arguments: authentication.arguments + args,
                    environment: authentication.environment, fetchArguments: ["fetch", "--progress"] + destination, progress: { lines.accept($0) })
            }
            let output = try await GitProcess.run(at: url, arguments: authentication.arguments + args,
                                     progress: { lines.accept($0) }, environmentOverrides: authentication.environment,
                                     outputLimitPolicy: operation == .pushPreview ? .fail : .truncateTail)
            let outcome: FetchOperationOutcome?
            if let before { outcome = try await fetchOutcome(before: before, remote: remoteName, authentication: authentication) }
            else { outcome = nil }
            return NetworkOperationResult(output: GitCommandLog.redact(output.text + (output.error.isEmpty ? "" : "\n" + output.error)), fetchOutcome: outcome)
        }
    }

    /// Fetch each remote with its own credential. A single `--all` fetch can
    /// only carry one host's HTTPS helper / one SSH key, so another private
    /// remote would fail forever behind a prompt for the wrong host.
    private func fetchAllRemotes(_ remotes: [String], credential: NetworkCredential?,
                                 credentialsByRemote: [String: NetworkCredential],
                                 before: [String: String], arguments: [String],
                                 progress: @escaping @Sendable (String) -> Void) async throws -> NetworkOperationResult {
        let targetRemote = credential == nil ? nil
            : try? await remoteAuthenticationTarget(for: .fetch).remoteName
        var output: [String] = []
        var failures: [(remote: String, error: Error)] = []
        var skipped: Set<String> = []
        var attempted = 0
        for remote in remotes {
            try Task.checkCancellation()
            if try await remoteSkipsFetchAll(remote) { skipped.insert(remote); continue }
            attempted += 1
            let remoteCredential = credentialsByRemote[remote]
                ?? (remote == targetRemote ? credential : nil)
            do {
                let result = try await NetworkAuthentication.withCredential(remoteCredential, at: url, endpoint: {
                    try await remoteAuthenticationTarget(for: .fetch, remoteName: remote).endpoint
                }) { authentication in
                    try await GitProcess.run(at: url,
                        arguments: authentication.arguments + arguments + ["--", remote],
                        progress: progress, environmentOverrides: authentication.environment,
                        outputLimitPolicy: .truncateTail)
                }
                output += [result.text, result.error]
            } catch {
                if error is CancellationError { throw error }
                failures.append((remote, error))
            }
        }
        if attempted > 0, failures.count == attempted, let first = failures.first {
            throw NetworkRemoteFailure(remote: first.remote,
                                       message: GitCommandLog.redact(first.error.localizedDescription))
        }
        // A skipped (skipFetchAll/skipDefaultUpdate) upstream remote was not
        // checked, so it must not be reported as a missing upstream.
        let outcome = try await fetchOutcome(before: before, excludedUpstreamRemotes: skipped)
        var text = output.filter { !$0.isEmpty }.joined(separator: "\n")
        for failure in failures {
            text += "\nFetch from remote '\(failure.remote)' failed: "
                + GitCommandLog.redact(failure.error.localizedDescription)
        }
        return NetworkOperationResult(output: GitCommandLog.redact(text), fetchOutcome: outcome,
                                      failedRemotes: failures.map(\.remote))
    }

    private func remoteSkipsFetchAll(_ remote: String) async throws -> Bool {
        for key in ["skipfetchall", "skipdefaultupdate"] {
            let value = try await GitProcess.run(at: url, arguments: [
                "config", "--type=bool", "--get", "remote." + remote + "." + key
            ], allowedCodes: [0, 1])
            if value.text.trimmingCharacters(in: .newlines) == "true" { return true }
        }
        return false
    }

    private func fetchAllWithSSHCredential(_ credential: NetworkCredential, target: RemoteAuthenticationTarget,
                                           before: [String: String], arguments: [String],
                                           progress: @escaping @Sendable (String) -> Void) async throws -> NetworkOperationResult {
        let remote = target.remoteName
        let settings = try await GitProcess.run(at: url, arguments: [
            "config", "--type=bool", "--get-regexp", #"^remote\..*\.(skipfetchall|skipdefaultupdate)$"#
        ], allowedCodes: [0, 1])
        let keys = ["remote." + remote + ".skipfetchall", "remote." + remote + ".skipdefaultupdate"]
        let skipped = settings.text.split(separator: "\n").last { setting in
            keys.contains { setting.hasPrefix($0 + " ") }
        }?.hasSuffix(" true") == true

        let configured = NetworkAuthentication.CommandOptions.configured
        var configuration: [String: String] = [:]
        if !skipped {
            // Git's -c syntax splits the key at the first "=". Remote names can contain "=".
            let count = Int(ProcessInfo.processInfo.environment["GIT_CONFIG_COUNT"] ?? "") ?? 0
            let next = count.addingReportingOverflow(1)
            guard count >= 0, !next.overflow else { throw GitError("Invalid Git configuration count.") }
            configuration = [
                "GIT_CONFIG_COUNT": String(next.partialValue),
                "GIT_CONFIG_KEY_\(count)": "remote." + remote + ".skipFetchAll",
                "GIT_CONFIG_VALUE_\(count)": "true",
            ]
        }
        var output: [String] = []
        var otherFailure: Error?
        do {
            let result = try await GitProcess.run(at: url, arguments: configured.arguments + arguments + ["--all"],
                                                 progress: progress, environmentOverrides: configuration,
                                                 outputLimitPolicy: .truncateTail)
            output += [result.text, result.error]
        } catch {
            try Task.checkCancellation()
            otherFailure = error
        }
        if skipped {
            if let otherFailure { throw otherFailure }
            let outcome = try await fetchOutcome(before: before, excludedUpstreamRemotes: [remote])
            return NetworkOperationResult(output: GitCommandLog.redact(output.filter { !$0.isEmpty }.joined(separator: "\n")), fetchOutcome: outcome)
        }

        return try await NetworkAuthentication.withCredential(credential, at: url, endpoint: {
            let current = try await effectiveRemoteURL(remote)
            guard current == target.endpoint.remoteURL else {
                throw GitError("The remote changed before the authenticated fetch. Fetch again.")
            }
            return target.endpoint
        }) { authentication in
            let result = try await GitProcess.run(at: url,
                arguments: authentication.arguments + arguments + ["--no-all", "--", remote],
                progress: progress, environmentOverrides: authentication.environment,
                outputLimitPolicy: .truncateTail)
            if let otherFailure { throw otherFailure }
            output += [result.text, result.error]
            let outcome = try await fetchOutcome(before: before, authentication: authentication)
            return NetworkOperationResult(output: GitCommandLog.redact(output.filter { !$0.isEmpty }.joined(separator: "\n")), fetchOutcome: outcome)
        }
    }

    /// Poll advertised heads first; fetch changed heads without touching the checked-out branch or worktree.
    public func backgroundFetch(credentialsByRemote: [String: NetworkCredential] = [:]) async throws {
        let remotes = try await GitProcess.run(at: url, arguments: ["remote"], timeout: 30, noninteractive: true).text.split(separator: "\n").map(String.init)
        var failure: Error?
        for remote in remotes {
            try Task.checkCancellation()
            do {
                let credential = credentialsByRemote[remote]
                let endpoint = try await effectiveRemoteURL(remote, timeout: 30)
                try await NetworkAuthentication.withCredential(credential, at: url, endpoint: {
                    try RemoteEndpoint.authenticated(endpoint)
                }) { authentication in
                    // Background refresh is automatic: never execute commands
                    // named by the repository's own config (credential
                    // helpers, askpass, proxy/vcs helpers, hooks, ext/fd
                    // transports). A stored credential lease is re-added
                    // after the helper chain is cleared.
                    // An empty remote.<name>.vcs is not "no helper": Git
                    // tries to run a helper literally named "" (git-remote-),
                    // breaking every background fetch. There is no config
                    // value that unsets a helper, so a remote that configures
                    // one is left to manual fetch instead of executing it
                    // automatically.
                    let vcs = try await GitProcess.run(at: url, arguments: [
                        "config", "--get", "remote." + remote + ".vcs"
                    ], allowedCodes: [0, 1], timeout: 10)
                    guard vcs.code != 0 else {
                        throw GitError("Background refresh does not run the remote helper configured for '\(remote)'. Fetch manually to use it.")
                    }
                    let safety = ["-c", "protocol.ext.allow=never", "-c", "protocol.fd.allow=never",
                                  "-c", "credential.helper=", "-c", "core.askPass=/usr/bin/false",
                                  "-c", "core.gitProxy=", "-c", "core.hooksPath=/dev/null"]
                    let prefix = safety + (authentication.endpoint == nil ? [] : authentication.arguments)
                    // Clear any repository-configured proxy command for this
                    // remote. Via the environment, not -c, so remote names
                    // containing "=" are not split at the first "=".
                    var environment = authentication.environment
                    let configCount = Int(environment["GIT_CONFIG_COUNT"]
                        ?? ProcessInfo.processInfo.environment["GIT_CONFIG_COUNT"] ?? "") ?? 0
                    let nextCount = configCount.addingReportingOverflow(1)
                    guard configCount >= 0, !nextCount.overflow else {
                        throw GitError("Invalid Git configuration count.")
                    }
                    environment["GIT_CONFIG_COUNT"] = String(nextCount.partialValue)
                    environment["GIT_CONFIG_KEY_\(configCount)"] = "remote." + remote + ".proxy"
                    environment["GIT_CONFIG_VALUE_\(configCount)"] = ""
                    var sshCommand: String?
                    if credential == nil && (["ssh://", "git+ssh://", "ssh+git://"].contains(where: endpoint.hasPrefix) || (!endpoint.contains("://") && !endpoint.hasPrefix("/") && endpoint.contains(":"))) {
                        // Ignore repository core.sshCommand entirely: it can
                        // smuggle -oProxyCommand=<arbitrary command>. Only the
                        // user's own environment/preference command is used.
                        let environment = GitRuntimePreferences.shared.environment(ProcessInfo.processInfo.environment)
                        let ssh = environment["GIT_SSH_COMMAND"] ?? (environment["GIT_SSH"] ?? "ssh")
                        guard let executable = ["ssh", "/usr/bin/ssh", "/opt/homebrew/bin/ssh", "/usr/local/bin/ssh"].first(where: { ssh == $0 || ssh.hasPrefix($0 + " ") }) else {
                            // ponytail: custom SSH wrappers need a noninteractive contract before background use.
                            throw GitError("Background refresh requires a noninteractive SSH command.")
                        }
                        sshCommand = executable + " -oBatchMode=yes" + ssh.dropFirst(executable.count) + SSHHostKeyTrust.sshOptions
                    }
                    let advertised = try await GitProcess.run(at: url, arguments: prefix + ["ls-remote", "--heads", "--", remote],
                        timeout: 10, environmentOverrides: environment, noninteractive: credential == nil, sshCommand: sshCommand).text
                    let tracking = try await GitProcess.run(at: url, arguments: ["for-each-ref", "--format=%(objectname) %(refname)", "refs/remotes/" + remote + "/"], timeout: 10).text
                    let trackingLines = tracking.split(separator: "\n").map(String.init)
                        .filter { !$0.hasSuffix(" refs/remotes/" + remote + "/HEAD") }
                    let localHeads = Set(trackingLines.map { line in
                        line.replacingOccurrences(of: " refs/remotes/" + remote + "/", with: " refs/heads/")
                    })
                    let advertisedHeads = Set(advertised.split(separator: "\n").compactMap { line -> String? in
                        let fields = line.split(whereSeparator: { $0.isWhitespace })
                        return fields.count == 2 ? String(fields[0]) + " " + String(fields[1]) : nil
                    })
                    let specs = try await GitProcess.run(at: url, arguments: [
                        "config", "--get-all", "remote." + remote + ".fetch"
                    ], allowedCodes: [0, 1], timeout: 10).text.split(separator: "\n").map(String.init)
                    let wildcard = "+refs/heads/*:refs/remotes/" + remote + "/*"
                    // Only heads the configured mapping would fetch count as
                    // changes; excluded branches must not trigger a fetch.
                    let relevantHeads: Set<String>
                    if specs == [wildcard] || specs.isEmpty {
                        relevantHeads = advertisedHeads
                    } else {
                        func matches(_ pattern: String, _ ref: String) -> Bool {
                            if let star = pattern.firstIndex(of: "*") {
                                return ref.hasPrefix(pattern[..<star])
                                    && ref.hasSuffix(pattern[pattern.index(after: star)...])
                            }
                            return pattern == ref
                        }
                        let positive = specs.filter { !$0.hasPrefix("^") }.map {
                            String($0.trimmingCharacters(in: CharacterSet(charactersIn: "+"))
                                .split(separator: ":", maxSplits: 1).first ?? "")
                        }
                        let negative = specs.filter { $0.hasPrefix("^") }.map { String($0.dropFirst()) }
                        relevantHeads = advertisedHeads.filter { head in
                            guard let ref = head.split(separator: " ").last.map(String.init) else { return false }
                            return positive.contains { matches($0, ref) }
                                && !negative.contains { matches($0, ref) }
                        }
                    }
                    let advertisedNames = Set(relevantHeads.compactMap { $0.split(separator: " ").last.map(String.init) })
                    let localNames = Set(localHeads.compactMap { $0.split(separator: " ").last.map(String.init) })
                    // A deleted remote branch is also a change, so pruning
                    // (when the preference allows it) can remove its record.
                    // For a custom mapping only tracking refs that mapping
                    // owns can be stale.
                    let ownedLocalNames = specs == [wildcard] ? localNames : localNames.filter { name in
                        specs.contains {
                            $0.hasSuffix(":refs/remotes/" + remote + "/"
                                + name.dropFirst("refs/heads/".count))
                                || $0.hasSuffix(":refs/remotes/" + remote + "/*")
                        }
                    }
                    let changed = !relevantHeads.isSubset(of: localHeads)
                        || !ownedLocalNames.isSubset(of: advertisedNames)
                    guard changed else { return }
                    let current = try? await effectiveRemoteURL(remote, timeout: 30)
                    try Task.checkCancellation()
                    guard current == endpoint else {
                        throw GitError("The remote changed during background refresh. Fetch again to check the updated remote.")
                    }
                    // Respect the configured fetch mapping (single-branch
                    // clones, negative refspecs); only the standard wildcard
                    // mapping uses the explicit fast-path refspec.
                    let prune = GitRuntimePreferences.shared.fetchPrune ? "--prune" : "--no-prune"
                    var fetchArguments = prefix + [
                        "fetch", "--quiet", prune, "--no-prune-tags", "--no-tags", "--no-recurse-submodules",
                        "--no-write-fetch-head", "--no-auto-maintenance"
                    ]
                    if specs == [wildcard] {
                        fetchArguments += ["--refmap=", "--", remote, wildcard]
                    } else {
                        fetchArguments += ["--", remote]
                    }
                    _ = try await GitProcess.run(at: url, arguments: fetchArguments,
                        timeout: 30, environmentOverrides: environment,
                        noninteractive: credential == nil, sshCommand: sshCommand,
                        outputLimitPolicy: .truncateTail)
                }
            }
            catch { if Task.isCancelled { throw CancellationError() }; failure = error }
        }
        if let failure { throw failure }
    }
    public func credentialConfiguration() async throws -> CredentialConfiguration {
        let result = try await GitProcess.run(at: url, arguments: ["config", "--get-all", "credential.helper"], allowedCodes: [0, 1])
        let helpers = result.text.split(separator: "\n").map { helper -> String in
            let value = helper.trimmingCharacters(in: .whitespaces)
            // Custom helpers may embed secrets. Only expose known names, never shell/helper arguments.
            if ["osxkeychain", "cache", "store", "manager", "manager-core"].contains(value) { return value }
            return "Custom helper"
        }
        let socket = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
        return CredentialConfiguration(helpers: helpers, sshAgentAvailable: socket.map { FileManager.default.fileExists(atPath: $0) } ?? false)
    }
    public func configureKeychainHelper() async throws {
        _ = try await GitProcess.run(at: url, arguments: ["config", "--local", "--replace-all", "credential.helper", "osxkeychain"])
    }
}
