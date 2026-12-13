import Foundation

public extension GitRepository {
    /// Allowlist for user-typed sources; see `GitSecurityPolicy`.
    static func validateCloneSource(_ source: String) throws {
        try GitSecurityPolicy.validateCloneSource(source)
    }
    static func initialize(at directory: URL, createDirectory: Bool = true) async throws -> GitRepository {
        if createDirectory { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        _ = try await GitProcess.run(at: directory, arguments: ["init"])
        return try await open(directory)
    }
    static func clone(source: String, destination: URL, credential: HTTPSCloneCredential? = nil, sshCredential: NetworkCredential? = nil) async throws -> GitRepository {
        try validateCloneSource(source)
        if credential != nil, URLComponents(string: source)?.scheme?.lowercased() != "https" {
            throw GitError("HTTPS credentials can only be used with an HTTPS clone URL.")
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lease = try credential.map { value in
            guard let sourceURL = URL(string: source) else { throw GitError("HTTPS credentials require a valid HTTPS clone URL.") }
            return try HTTPSCredentialLease(source: sourceURL, credential: value)
        }
        defer { lease?.remove() }
        let sshLease: NetworkCredentialLease?
        if let sshCredential {
            guard credential == nil, case .ssh = sshCredential,
                  let endpoint = RemoteEndpoint.parse(source), endpoint.transport == .ssh else {
                throw GitError("SSH credentials require an SSH clone URL.")
            }
            sshLease = try NetworkCredentialLease(endpoint: endpoint, credential: sshCredential, workingDirectory: destination.deletingLastPathComponent())
        } else { sshLease = nil }
        defer { sshLease?.remove() }
        let authentication = sshLease?.gitArguments ?? lease?.gitArguments ?? NetworkAuthentication.arguments
        // Append to any parent credential scope instead of replacing it.
        _ = try await GitCommandLog.$privateCredentials.withValue(GitCommandLog.privateCredentials + (credential.map { [$0.password] + ($0.username.count >= 4 ? [$0.username] : []) } ?? []) + (sshLease?.privateValues ?? [])) {
            // A plain local path clone discovers the (possibly bare) source
            // in-process, so the parent -c override applies and the local
            // hardlink optimization is kept. A file:// source always goes
            // through upload-pack, which needs the override in the child.
            try await GitProcess.run(at: destination.deletingLastPathComponent(), arguments: authentication + GitProcess.localEndpointArguments(source) + ["clone", "--progress"] + (source.lowercased().hasPrefix("file://") ? GitProcess.localEndpointUploadPackArguments(source) : []) + ["--", source, destination.path], environmentOverrides: sshLease?.environment ?? [:], outputLimitPolicy: .truncateTail)
        }
        return try await open(destination)
    }
}
