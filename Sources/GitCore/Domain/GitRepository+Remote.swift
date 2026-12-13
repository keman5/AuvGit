import Foundation

/// Facade forwarders to `RemoteService`; the public API is unchanged.
extension GitRepository {
    public func remoteAuthenticationTarget(for operation: NetworkOperation, remoteName: String? = nil) async throws -> RemoteAuthenticationTarget {
        return try await remoteService.remoteAuthenticationTarget(for: operation, remoteName: remoteName)
    }
    public func remoteSSHMigrationPlan(for operation: NetworkOperation, username: String, port: Int, remoteName: String? = nil) async throws -> RemoteSSHMigrationPlan {
        return try await remoteService.remoteSSHMigrationPlan(for: operation, username: username, port: port, remoteName: remoteName)
    }
    public func migrateRemoteToSSH(_ plan: RemoteSSHMigrationPlan, credential: NetworkCredential) async throws {
        try await remoteService.migrateRemoteToSSH(plan, credential: credential)
    }
    public func migrateRemoteToSSH(_ plan: RemoteSSHMigrationPlan, credential: NetworkCredential, verify: @Sendable (RemoteEndpoint, NetworkCredential) async throws -> Void) async throws {
        try await remoteService.migrateRemoteToSSH(plan, credential: credential, verify: verify)
    }
    public func credentialConfiguration() async throws -> CredentialConfiguration { return try await remoteService.credentialConfiguration() }
    public func configureKeychainHelper() async throws { try await remoteService.configureKeychainHelper() }
    public func fetch(credential: NetworkCredential? = nil) async throws { try await remoteService.fetch(credential: credential) }
    public func pull(credential: NetworkCredential? = nil) async throws { try await remoteService.pull(credential: credential) }
    public func push(credential: NetworkCredential? = nil) async throws { try await remoteService.push(credential: credential) }
    public func networkPreviewIdentity() async throws -> String { return try await remoteService.networkPreviewIdentity() }
    public func runNetwork(_ operation: NetworkOperation, credential: NetworkCredential? = nil, remoteName: String? = nil, credentialsByRemote: [String: NetworkCredential] = [:], progress: @escaping @Sendable (NetworkProgress) -> Void) async throws -> NetworkOperationResult {
        return try await remoteService.runNetwork(operation, credential: credential, remoteName: remoteName, credentialsByRemote: credentialsByRemote, progress: progress)
    }
    public func gitignoreSnapshot() async throws -> Data? { return try await remoteService.gitignoreSnapshot() }
    public func remoteConfigurations() async throws -> [RepositoryRemoteConfiguration] { return try await remoteService.remoteConfigurations() }
    public static func isValidRemoteURL(_ value: String) -> Bool { return RemoteService.isValidRemoteURL(value) }
    public static func isValidRemoteName(_ value: String) -> Bool { return RemoteService.isValidRemoteName(value) }
    public func fetchAllRemoteBranches(remote: String, credential: NetworkCredential? = nil) async throws -> FetchOperationOutcome {
        return try await remoteService.fetchAllRemoteBranches(remote: remote, credential: credential)
    }
    public func unfetchedRemoteBranches(remote: String, credential: NetworkCredential? = nil) async throws -> [String] {
        return try await remoteService.unfetchedRemoteBranches(remote: remote, credential: credential)
    }
    public func fetchRemoteBranches(remote: String, branches: [String], credential: NetworkCredential? = nil) async throws {
        try await remoteService.fetchRemoteBranches(remote: remote, branches: branches, credential: credential)
    }
    public func firstPushRequest() async throws -> FirstBranchPushRequest? { return try await remoteService.firstPushRequest() }
    public func pushFirstBranch(_ request: FirstBranchPushRequest, remote: String, remoteBranch: String, credential: NetworkCredential? = nil) async throws {
        try await remoteService.pushFirstBranch(request, remote: remote, remoteBranch: remoteBranch, credential: credential)
    }
    func fetchTrackingSnapshot(remote: String? = nil) async throws -> [String: String] { return try await remoteService.fetchTrackingSnapshot(remote: remote) }
    func fetchOutcome(before: [String: String], remote: String? = nil, authentication: NetworkAuthentication.CommandOptions = .configured, excludedUpstreamRemotes: Set<String> = []) async throws -> FetchOperationOutcome {
        return try await remoteService.fetchOutcome(before: before, remote: remote, authentication: authentication, excludedUpstreamRemotes: excludedUpstreamRemotes)
    }
    public func repairUpstream(_ expected: MissingRemoteUpstream, trackingBranch: String, credential: NetworkCredential? = nil) async throws {
        try await remoteService.repairUpstream(expected, trackingBranch: trackingBranch, credential: credential)
    }
    public func backgroundFetch(credentialsByRemote: [String: NetworkCredential] = [:]) async throws {
        try await remoteService.backgroundFetch(credentialsByRemote: credentialsByRemote)
    }
    public func localNetworkPreflight(_ operation: NetworkOperation) async throws -> LocalNetworkPreflight? {
        return try await remoteService.localNetworkPreflight(operation)
    }
    public func cachedForcePushPreview() async throws -> ForcePushPreview? { return try await remoteService.cachedForcePushPreview() }
    public func prepareForcePush(credential: NetworkCredential? = nil) async throws -> ForcePushPreview {
        return try await remoteService.prepareForcePush(credential: credential)
    }
    public func preparePush(credential: NetworkCredential? = nil, verifyRemote: Bool = false) async throws -> ForcePushPreview? {
        return try await remoteService.preparePush(credential: credential, verifyRemote: verifyRemote)
    }
    public func forcePush(_ preview: ForcePushPreview, credential: NetworkCredential? = nil, progress: @escaping @Sendable (NetworkProgress) -> Void) async throws -> NetworkOperationResult {
        return try await remoteService.forcePush(preview, credential: credential, progress: progress)
    }
    public func addRemote(name: String, fetchURL: String, pushURL: String? = nil) async throws { try await remoteService.addRemote(name: name, fetchURL: fetchURL, pushURL: pushURL) }
    public func updateRemoteURL(expected: RepositoryRemoteConfiguration, fetchIndex: Int, fetchURL: String, pushURL: String?) async throws {
        try await remoteService.updateRemoteURL(expected: expected, fetchIndex: fetchIndex, fetchURL: fetchURL, pushURL: pushURL)
    }
}
