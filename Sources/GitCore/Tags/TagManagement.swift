import Foundation
public struct ManagedTag: Identifiable, Sendable {
    public let name: String
    public let objectHash: String
    public let commitHash: String?
    public let message: String
    public var id: String { name }
}
/// Immutable values approved by the tag confirmation dialog.
public struct TagSynchronizationPreview: Sendable {
    public let name: String
    public let remote: String
    public let delete: Bool
    public let output: String
    fileprivate let repository: URL
    fileprivate let endpoint: String
    fileprivate let transport: [TagRemoteOption]
    fileprivate let objectHash: String
}
fileprivate struct TagRemoteOption: Equatable, Sendable {
    let key: String
    let value: String
}
extension RefService {
    func managedTags() async throws -> [ManagedTag] {
        let text = try await workflowRead(["for-each-ref", "--format=%(refname:short)%00%(objectname)%00%(objecttype)%00%(contents:subject)", "refs/tags"])
        var tags: [ManagedTag] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\0", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4 else { continue }
            let commitHash: String?
            if parts[2] == "commit" { commitHash = parts[1] }
            else if parts[2] == "tag" {
                // Peel the captured immutable object, including nested annotated
                // tags. A blob/tree tag is valid, but has no commit to display.
                let result = try await GitProcess.run(at: url, arguments: ["rev-parse", "--verify", "--end-of-options", parts[1] + "^{commit}"], allowedCodes: [0, 128])
                commitHash = result.code == 0 ? result.text.trimmingCharacters(in: .newlines) : nil
            } else { commitHash = nil }
            tags.append(ManagedTag(name: parts[0], objectHash: parts[1], commitHash: commitHash, message: parts[3]))
        }
        return tags
    }
    func createManagedTag(name: String, revision: String, message: String, signed: Bool) async throws {
        try await validateManagedTag(name)
        let hash = try await workflowRevision(revision)
        let mode = signed ? ["-s", "-m", message] : message.isEmpty ? [] : ["-a", "-m", message]
        _ = try await workflowRead(["tag"] + mode + ["--", name, hash])
    }
    func validateManagedTag(_ name: String) async throws {
        guard !name.isEmpty, !name.hasPrefix("-"), !name.contains("\0") else { throw GitError("Invalid tag name") }
        _ = try await workflowRead(["check-ref-format", "refs/tags/" + name])
    }
    /// Compare-and-swap preserves a replacement tag, including re-annotations of the same commit.
    func deleteManagedTag(name: String, expectedObjectHash: String) async throws {
        try await validateManagedTag(name)
        guard Self.validTagObjectHash(expectedObjectHash) else { throw GitError("Invalid tag object hash") }
        let result = try await GitProcess.run(at: url, arguments: ["update-ref", "-d", "refs/tags/" + name, expectedObjectHash], allowedCodes: [0, 1, 128])
        guard result.code == 0 else { throw GitError("The local tag changed after confirmation. Confirm its deletion again.") }
    }
    func prepareTagSynchronization(name: String, remote: String, delete: Bool,
                                   credential: NetworkCredential? = nil) async throws -> TagSynchronizationPreview {
        try await validateManagedTag(name)
        let endpoint = try await tagPushEndpoint(remote)
        let transport = try await tagRemoteOptions(remote)
        let alias = "auvgit-" + UUID().uuidString
        let configuration = tagRemoteConfiguration(alias: alias, endpoint: endpoint, options: transport)
        guard try await tagAliasEndpoint(alias, configuration: configuration) == endpoint else {
            throw GitError("The tag or remote changed. Preview the tag operation again.")
        }
        let hash: String
        let output: String
        // The alias pins the endpoint; the credential lease is host-scoped,
        // so it still applies to the aliased remote.
        (hash, output) = try await NetworkAuthentication.withCredential(credential, at: url, endpoint: {
            try RemoteEndpoint.authenticated(endpoint)
        }) { authentication in
            let hash: String
            if delete {
                let advertisement = try await workflowRead(configuration + ["ls-remote", "--refs", alias, "refs/tags/" + name],
                                                           authentication: authentication)
                let rows = advertisement.split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
                guard rows.count == 1, rows[0].count == 2, rows[0][1] == "refs/tags/" + name,
                      Self.validTagObjectHash(rows[0][0]) else { throw GitError("The remote tag no longer exists. Preview the tag operation again.") }
                hash = rows[0][0]
            } else { hash = try await managedTagObjectHash(name) }
            let output = try await workflowRead(configuration + tagPushArguments(name: name, remote: alias, hash: hash, delete: delete, preview: true),
                                                authentication: authentication, outputLimitPolicy: .truncateTail)
            return (hash, output)
        }
        let currentHash = delete ? hash : try await managedTagObjectHash(name)
        guard endpoint == (try await tagPushEndpoint(remote)), transport == (try await tagRemoteOptions(remote)), hash == currentHash else {
            throw GitError("The tag or remote changed. Preview the tag operation again.")
        }
        return TagSynchronizationPreview(name: name, remote: remote, delete: delete, output: output,
                                         repository: url, endpoint: endpoint, transport: transport, objectHash: hash)
    }
    func synchronizeTag(_ preview: TagSynchronizationPreview, credential: NetworkCredential? = nil) async throws -> String {
        let currentHash = preview.delete ? preview.objectHash : try await managedTagObjectHash(preview.name)
        guard preview.repository == url, preview.endpoint == (try await tagPushEndpoint(preview.remote)),
              preview.transport == (try await tagRemoteOptions(preview.remote)),
              preview.objectHash == currentHash else {
            throw GitError("The tag or remote changed after confirmation. Preview the tag operation again.")
        }
        let alias = "auvgit-" + UUID().uuidString
        let configuration = tagRemoteConfiguration(alias: alias, endpoint: preview.endpoint, options: preview.transport)
        guard try await tagAliasEndpoint(alias, configuration: configuration) == preview.endpoint else {
            throw GitError("The tag or remote changed after confirmation. Preview the tag operation again.")
        }
        return try await NetworkAuthentication.withCredential(credential, at: url, endpoint: {
            try RemoteEndpoint.authenticated(preview.endpoint)
        }) { authentication in
            try await workflowRead(configuration + tagPushArguments(name: preview.name, remote: alias,
                                                           hash: preview.objectHash, delete: preview.delete, preview: false),
                                   authentication: authentication, outputLimitPolicy: .truncateTail)
        }
    }
    private static func validTagObjectHash(_ hash: String) -> Bool {
        [40, 64].contains(hash.count) && hash.allSatisfy(\.isHexDigit)
    }
    private func managedTagObjectHash(_ name: String) async throws -> String {
        try await workflowRead(["rev-parse", "--verify", "--end-of-options", "refs/tags/" + name]).trimmingCharacters(in: .newlines)
    }
    private func tagPushEndpoint(_ remote: String) async throws -> String {
        guard !remote.hasPrefix("-"), try await workflowRead(["remote"]).split(separator: "\n").contains(Substring(remote)) else { throw GitError("Unknown remote") }
        let endpoints = try await workflowRead(["remote", "get-url", "--push", "--all", remote]).split(separator: "\n").map(String.init)
        guard endpoints.count == 1, let endpoint = endpoints.first, !endpoint.hasPrefix("-") else {
            throw GitError("Tag synchronization requires exactly one push endpoint.")
        }
        return endpoint
    }
    private func tagRemoteOptions(_ remote: String) async throws -> [TagRemoteOption] {
        var options: [TagRemoteOption] = []
        for key in ["receivepack", "uploadpack", "proxy", "proxyAuthMethod", "serverOption", "vcs"] {
            let result = try await GitProcess.run(at: url, arguments: ["config", "--null", "--get-all", "remote." + remote + "." + key], allowedCodes: [0, 1])
            options += result.text.split(separator: "\0", omittingEmptySubsequences: false).dropLast().map { TagRemoteOption(key: key, value: String($0)) }
        }
        return options
    }
    private func tagRemoteConfiguration(alias: String, endpoint: String, options: [TagRemoteOption]) -> [String] {
        ([TagRemoteOption(key: "url", value: endpoint), TagRemoteOption(key: "pushurl", value: endpoint)] + options).flatMap { ["-c", "remote." + alias + "." + $0.key + "=" + $0.value] }
    }
    private func tagAliasEndpoint(_ alias: String, configuration: [String]) async throws -> String {
        try await workflowRead(configuration + ["ls-remote", "--get-url", alias]).trimmingCharacters(in: .newlines)
    }
    private func tagPushArguments(name: String, remote: String, hash: String, delete: Bool, preview: Bool) -> [String] {
        let reference = "refs/tags/" + name
        return ["push", "--porcelain", "--no-follow-tags", "--recurse-submodules=no"]
            + (preview ? ["--dry-run"] : [])
            + (delete ? ["--force-with-lease=" + reference + ":" + hash] : [])
            + [remote, (delete ? "" : hash) + ":" + reference]
    }
    func synchronizeTag(name: String, remote: String, delete: Bool, preview: Bool,
                        credential: NetworkCredential? = nil) async throws -> String {
        guard preview else { throw GitError("Tag synchronization requires a confirmed preview. Preview the tag operation again.") }
        return try await prepareTagSynchronization(name: name, remote: remote, delete: delete, credential: credential).output
    }
    func fetchTags(remote: String, credential: NetworkCredential? = nil) async throws -> String {
        guard try await workflowRead(["remote"]).split(separator: "\n").contains(Substring(remote)) else { throw GitError("Unknown remote") }
        let endpoint = try await context.remote.effectiveRemoteURL(remote)
        return try await NetworkAuthentication.withCredential(credential, at: url, endpoint: {
            try RemoteEndpoint.authenticated(endpoint)
        }) { authentication in
            try await workflowRead(["fetch", "--tags", "--", remote],
                                   authentication: authentication, outputLimitPolicy: .truncateTail)
        }
    }
}
