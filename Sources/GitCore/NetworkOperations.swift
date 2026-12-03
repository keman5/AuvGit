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
    public init(output: String, pullOutcome: PullOperationOutcome? = nil, fetchOutcome: FetchOperationOutcome? = nil) {
        self.output = output; self.pullOutcome = pullOutcome; self.fetchOutcome = fetchOutcome
    }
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

    public func runNetwork(_ operation: NetworkOperation, credential: NetworkCredential? = nil, remoteName: String? = nil, progress: @escaping @Sendable (NetworkProgress) -> Void) async throws -> NetworkOperationResult {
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
        case .pushPreview: args = ["push", "--dry-run", "--porcelain", "--progress"]
        case .push: args = ["push", "--porcelain", "--progress"]
        }
        let before = operation == .fetch ? try await fetchTrackingSnapshot(remote: remoteName) : nil
        let lines = ProgressLines(progress)
        defer { lines.finish() }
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
                                     progress: { lines.accept($0) }, environmentOverrides: authentication.environment)
            let outcome: FetchOperationOutcome?
            if let before { outcome = try await fetchOutcome(before: before, remote: remoteName, authentication: authentication) }
            else { outcome = nil }
            return NetworkOperationResult(output: GitCommandLog.redact(output.text + (output.error.isEmpty ? "" : "\n" + output.error)), fetchOutcome: outcome)
        }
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
                                                 progress: progress, environmentOverrides: configuration)
            output += [result.text, result.error]
        } catch {
            try Task.checkCancellation()
            otherFailure = error
        }
        if skipped {
            if let otherFailure { throw otherFailure }
            let outcome = try await fetchOutcome(before: before, excludedUpstreamRemote: remote)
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
                progress: progress, environmentOverrides: authentication.environment)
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
                    var sshCommand: String?
                    if credential == nil && (["ssh://", "git+ssh://", "ssh+git://"].contains(where: endpoint.hasPrefix) || (!endpoint.contains("://") && !endpoint.hasPrefix("/") && endpoint.contains(":"))) {
                        let configured = try await GitProcess.run(at: url, arguments: ["config", "--get", "core.sshCommand"], allowedCodes: [0, 1], timeout: 30).text.trimmingCharacters(in: .newlines)
                        let environment = GitRuntimePreferences.shared.environment(ProcessInfo.processInfo.environment)
                        let ssh = environment["GIT_SSH_COMMAND"] ?? (configured.isEmpty ? (environment["GIT_SSH"] ?? "ssh") : configured)
                        guard let executable = ["ssh", "/usr/bin/ssh", "/opt/homebrew/bin/ssh", "/usr/local/bin/ssh"].first(where: { ssh == $0 || ssh.hasPrefix($0 + " ") }) else {
                            // ponytail: custom SSH wrappers need a noninteractive contract before background use.
                            throw GitError("Background refresh requires a noninteractive SSH command.")
                        }
                        sshCommand = executable + " -oBatchMode=yes" + ssh.dropFirst(executable.count)
                    }
                    let advertised = try await GitProcess.run(at: url, arguments: authentication.arguments + ["ls-remote", "--heads", "--", remote],
                        timeout: 10, environmentOverrides: authentication.environment, noninteractive: credential == nil, sshCommand: sshCommand).text
                    let tracking = try await GitProcess.run(at: url, arguments: ["for-each-ref", "--format=%(objectname) %(refname)", "refs/remotes/" + remote + "/"], timeout: 10).text
                    let localHeads = Set(tracking.split(separator: "\n").map { line in
                        line.replacingOccurrences(of: " refs/remotes/" + remote + "/", with: " refs/heads/")
                    })
                    let changed = advertised.split(separator: "\n").contains { line in
                        let fields = line.split(whereSeparator: { $0.isWhitespace })
                        return fields.count == 2 && !localHeads.contains(String(fields[0]) + " " + fields[1])
                    }
                    guard changed else { return }
                    let current = try? await effectiveRemoteURL(remote, timeout: 30)
                    try Task.checkCancellation()
                    guard current == endpoint else {
                        throw GitError("The remote changed during background refresh. Fetch again to check the updated remote.")
                    }
                    _ = try await GitProcess.run(at: url, arguments: authentication.arguments + [
                        "fetch", "--quiet", "--no-prune", "--no-prune-tags", "--no-tags", "--no-recurse-submodules",
                        "--no-write-fetch-head", "--no-auto-maintenance", "--refmap=", "--", remote,
                        "+refs/heads/*:refs/remotes/" + remote + "/*"
                        ], timeout: 30, environmentOverrides: authentication.environment, noninteractive: credential == nil, sshCommand: sshCommand)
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
