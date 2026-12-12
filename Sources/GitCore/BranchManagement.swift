import Foundation

public struct BranchDeletionNeedsForce: LocalizedError, Sendable {
    public let name: String
    public let hash: String
    public var errorDescription: String? { "The branch '\(name)' is not fully merged." }
}

public struct BranchDeletionNeedsWorktreeRelease: LocalizedError, Sendable {
    public let name: String
    public let hash: String
    public let path: String
    public var errorDescription: String? { "Branch '\(name)' is checked out in worktree: \(path)" }
}

public extension GitRepository {
    /// Resolve the selected tracking ref through the configured fetch mapping.
    func remoteBranchDestination(_ reference: String) async throws -> (remote: String, branch: String) {
        guard reference.hasPrefix("refs/remotes/"), !reference.contains("\0"), !reference.contains("\n") else { throw GitError("Invalid remote branch") }
        _ = try await workflowRead(["check-ref-format", reference])
        let symbolic = try await GitProcess.run(at: url, arguments: ["symbolic-ref", "--quiet", reference], allowedCodes: [0, 1])
        guard symbolic.code == 1 else { throw GitError("Cannot delete a symbolic remote reference") }
        _ = try await workflowRevision(reference)
        let remotes = try await workflowRead(["remote"]).split(separator: "\n").map(String.init)
        var matches: [(remote: String, branch: String)] = []
        for remote in remotes {
            let specs = try await GitProcess.run(at: url, arguments: ["config", "--get-all", "remote." + remote + ".fetch"], allowedCodes: [0, 1]).text
            for spec in specs.split(separator: "\n") where !spec.hasPrefix("^") {
                let parts = spec.trimmingCharacters(in: CharacterSet(charactersIn: "+")).split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 2, parts[0].hasPrefix("refs/heads/") else { continue }
                if let star = parts[1].firstIndex(of: "*"), parts[0].contains("*") {
                    let prefix = String(parts[1][..<star]), suffix = String(parts[1][parts[1].index(after: star)...])
                    guard reference.hasPrefix(prefix), reference.hasSuffix(suffix), reference.count >= prefix.count + suffix.count else { continue }
                    let name = String(reference.dropFirst(prefix.count).dropLast(suffix.count))
                    matches.append((remote, parts[0].replacingOccurrences(of: "*", with: name)))
                } else if parts[1] == reference { matches.append((remote, parts[0])) }
            }
        }
        guard matches.count == 1, let target = matches.first else { throw GitError("Cannot resolve a single remote branch destination") }
        _ = try await workflowRead(["check-ref-format", target.branch])
        return target
    }

    func deleteRemoteBranch(reference: String, credential: NetworkCredential? = nil) async throws {
        let target = try await remoteBranchDestination(reference)
        let endpointArguments = ["remote", "get-url", "--push", "--all", target.remote]
        let urls = try await workflowRead(endpointArguments).split(separator: "\n")
        guard urls.count == 1, let endpoint = urls.first else { throw GitError("Remote branch deletion requires a single push URL") }
        let hash = try await workflowRevision(reference)
        let changedMessage = "Remote branch changed; fetch updates and confirm deletion again"
        // Query the push endpoint: fetch and push URLs may refer to different servers.
        _ = try await NetworkAuthentication.withCredential(credential, at: url, endpoint: {
            try RemoteEndpoint.authenticated(String(endpoint))
        }) { authentication in
            let advertised = try await GitProcess.run(at: url, arguments: authentication.arguments +
                ["ls-remote", "--refs"]
                + GitProcess.localEndpointUploadPackArguments(String(endpoint)) +
                ["--", String(endpoint), target.branch],
                environmentOverrides: authentication.environment)
            let serverHash = advertised.text.split(separator: "\n").compactMap { line -> String? in
                let fields = line.split(whereSeparator: { $0.isWhitespace })
                return fields.count == 2 && fields[1] == target.branch ? String(fields[0]) : nil
            }.first
            let currentURLs = try? await workflowRead(endpointArguments).split(separator: "\n")
            try Task.checkCancellation()
            guard currentURLs == urls else { throw GitError(changedMessage) }
            if serverHash == nil {
                // Already deleted on the server. Remove only the unchanged local tracking ref.
                return try await GitProcess.run(at: url, arguments: ["update-ref", "--no-deref", "-d", reference, hash])
            }
            guard serverHash == hash else { throw GitError(changedMessage) }
            // Keep the lease: a commit can still arrive between this read and the push.
            // Push to the pinned endpoint, not the remote name, so a config
            // change after confirmation cannot redirect the deletion.
            do {
                let result = try await GitProcess.run(at: url, arguments: authentication.arguments +
                    ["push", "--porcelain", "--no-follow-tags", "--recurse-submodules=no",
                     "--force-with-lease=" + target.branch + ":" + hash]
                    + GitProcess.localEndpointReceivePackArguments(String(endpoint)) +
                    [String(endpoint), ":" + target.branch],
                    environmentOverrides: authentication.environment, outputLimitPolicy: .truncateTail)
                // A URL push does not update tracking refs; remove the local
                // record only if it still holds the confirmed hash.
                _ = try await GitProcess.run(at: url, arguments: ["update-ref", "--no-deref", "-d", reference, hash])
                return result
            } catch {
                if error.localizedDescription.lowercased().contains("stale info") {
                    throw GitError(changedMessage + "\n" + error.localizedDescription)
                }
                throw error
            }
        }
    }
}
