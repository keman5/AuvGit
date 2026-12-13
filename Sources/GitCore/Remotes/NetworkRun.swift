import Foundation
import CryptoKit

extension RemoteService {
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

}
