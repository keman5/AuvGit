import Foundation

public struct MissingRemoteUpstream: Sendable {
    public let localBranch: String
    public let remote: String
    public let mergeRef: String
    public let availableBranches: [String]
    public var trackingBranch: String { remote + "/" + mergeRef.dropFirst("refs/heads/".count) }
}

public struct FetchOperationOutcome: Sendable {
    public let addedBranches: [String]
    public let updatedBranches: [String]
    public let prunedBranches: [String]
    public let missingUpstream: MissingRemoteUpstream?
    /// Fetch succeeded, but a later upstream check could not complete.
    public let upstreamCheckFailure: String?
}

extension RemoteService {
    func fetchTrackingSnapshot(remote: String? = nil) async throws -> [String: String] {
        let prefix = "refs/remotes/" + (remote.map { $0 + "/" } ?? "")
        let output = try await workflowRead(["for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)", prefix])
        return Dictionary(uniqueKeysWithValues: output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false)
            guard fields.count == 3, fields[2].isEmpty else { return nil }
            return (String(fields[0].dropFirst("refs/remotes/".count)), String(fields[1]))
        })
    }

    func fetchOutcome(before: [String: String], remote: String? = nil,
                      authentication: NetworkAuthentication.CommandOptions = .configured,
                      excludedUpstreamRemotes: Set<String> = []) async throws -> FetchOperationOutcome {
        let after = try await fetchTrackingSnapshot(remote: remote)
        var missing: MissingRemoteUpstream?, checkFailure: String?
        do {
            let head = try await GitProcess.run(at: url, arguments: ["symbolic-ref", "--quiet", "--short", "HEAD"], allowedCodes: [0, 1])
            if head.code == 0 {
                let branch = head.text.trimmingCharacters(in: .newlines)
                let configuredRemote = try await upstreamConfiguration(branch: branch, field: "remote")
                let merged = try await upstreamConfiguration(branch: branch, field: "merge").split(separator: "\n").map(String.init)
                let remotes = try await workflowRead(["remote"]).split(separator: "\n").map(String.init)
                if let trackedRemote = configuredRemote.split(separator: "\n").first.map(String.init),
                   remotes.contains(trackedRemote), !excludedUpstreamRemotes.contains(trackedRemote), remote == nil || remote == trackedRemote,
                   merged.count == 1, let merge = merged.first, merge.hasPrefix("refs/heads/") {
                    // A retained tracking ref is not evidence that the branch still exists.
                    if let endpoint = authentication.endpoint {
                        let current = try? await effectiveRemoteURL(trackedRemote)
                        try Task.checkCancellation()
                        guard current == endpoint.remoteURL else {
                            throw GitError("The remote changed after fetching. Fetch again to check the upstream branch.")
                        }
                    }
                    let advertised = try await GitProcess.run(at: url,
                        arguments: authentication.arguments + ["ls-remote", "--heads", "--", trackedRemote],
                        environmentOverrides: authentication.environment)
                    let prefix = "refs/heads/"
                    let names = advertised.text.split(separator: "\n").compactMap { line -> String? in
                        let fields = line.split(whereSeparator: { $0.isWhitespace })
                        guard fields.count == 2, fields[1].hasPrefix(prefix) else { return nil }
                        return String(fields[1].dropFirst(prefix.count))
                    }
                    if !names.contains(String(merge.dropFirst(prefix.count))) {
                        // Advertised branches are candidates even when the
                        // fetch mapping excluded them; repair fetches the
                        // selected branch before setting upstream.
                        missing = MissingRemoteUpstream(localBranch: branch, remote: trackedRemote, mergeRef: merge,
                            availableBranches: names.map { trackedRemote + "/" + $0 }.sorted())
                    }
                }
            }
        } catch {
            if error is CancellationError { throw error }
            checkFailure = GitCommandLog.redact(error.localizedDescription)
        }
        return FetchOperationOutcome(addedBranches: after.keys.filter { before[$0] == nil }.sorted(),
            updatedBranches: after.keys.filter { before[$0] != nil && before[$0] != after[$0] }.sorted(),
            prunedBranches: before.keys.filter { after[$0] == nil }.sorted(),
            missingUpstream: missing, upstreamCheckFailure: checkFailure)
    }

    public func repairUpstream(_ expected: MissingRemoteUpstream, trackingBranch: String,
                               credential: NetworkCredential? = nil) async throws {
        let branch = try await context.refs.currentBranch()
        let remote = try await upstreamConfiguration(branch: expected.localBranch, field: "remote")
        let merge = try await upstreamConfiguration(branch: expected.localBranch, field: "merge")
        guard branch == expected.localBranch, remote == expected.remote, merge == expected.mergeRef else {
            throw GitError("Branch or upstream changed. Fetch again before setting a tracking branch.")
        }
        guard expected.availableBranches.contains(trackingBranch),
              trackingBranch.hasPrefix(expected.remote + "/") else { throw GitError("Invalid remote branch") }
        // The existing tracking ref may be stale or absent when the fetch
        // mapping excluded this branch; fetch it (and retain its mapping)
        // so divergence is computed from the current remote head.
        let remoteBranch = String(trackingBranch.dropFirst(expected.remote.count + 1))
        try await fetchRemoteBranches(remote: expected.remote, branches: [remoteBranch], credential: credential)
        let currentBranch = try await context.refs.currentBranch()
        let currentRemote = try await upstreamConfiguration(branch: expected.localBranch, field: "remote")
        let currentMerge = try await upstreamConfiguration(branch: expected.localBranch, field: "merge")
        guard currentBranch == expected.localBranch, currentRemote == expected.remote,
              currentMerge == expected.mergeRef else {
            throw GitError("Branch or upstream changed. Fetch again before setting a tracking branch.")
        }
        try await context.refs.setUpstream(branch: expected.localBranch, remoteBranch: "refs/remotes/" + trackingBranch)
    }

    private func upstreamConfiguration(branch: String, field: String) async throws -> String {
        try await GitProcess.run(at: url, arguments: ["config", "--get-all", "branch." + branch + "." + field],
            allowedCodes: [0, 1]).text.trimmingCharacters(in: .newlines)
    }
}
