import SwiftUI
import AppKit
import GitCore

@MainActor
final class RemoteAuthenticationCoordinator: ObservableObject {
    @Published var request: RemoteAuthenticationRequest?
    @Published private(set) var submissionError: String?
    @Published private(set) var isSubmitting = false
    private let credentials: RemoteCredentialStore
    private var presentationGeneration = UUID()
    // Retain only the account name between retries, never the rejected secret.
    private var lastHTTPSAttempt: (repository: URL, endpoint: RemoteEndpoint, username: String)?
    private var rejectedStoredCredential: (endpoint: RemoteEndpoint, username: String)?

    init(credentials: RemoteCredentialStore = .shared) { self.credentials = credentials }

    private func resolveTarget(for repository: GitRepository, operation: NetworkOperation, remoteName: String?) async -> RemoteAuthenticationTarget? {
        try? await GitCommandLog.$suppressRoutineReads.withValue(true) {
            try await repository.remoteAuthenticationTarget(for: operation, remoteName: remoteName)
        }
    }

    func credential(for repository: GitRepository, operation: NetworkOperation, remoteName: String? = nil,
                    preferring supplied: NetworkCredential? = nil) async -> NetworkCredential? {
        if let supplied { return supplied }
        guard let target = await resolveTarget(for: repository, operation: operation, remoteName: remoteName) else { return nil }
        let username = credentials.preferredUsername(for: target.endpoint) ?? target.endpoint.username
        guard let username else { return nil }
        return try? credentials.load(for: target.endpoint, username: username)
    }

    @discardableResult
    func presentIfNeeded(error: Error, repository: GitRepository, operation: NetworkOperation, remoteName: String? = nil,
                         isCurrent: () -> Bool,
                         retry: @escaping @MainActor (RemoteAuthenticationRetryContext) -> Void) async -> Bool {
        guard !Task.isCancelled, !isSubmitting, isCurrent() else { return false }
        let generation = UUID()
        presentationGeneration = generation
        guard let target = await resolveTarget(for: repository, operation: operation, remoteName: remoteName),
              !Task.isCancelled, !isSubmitting, presentationGeneration == generation, isCurrent(),
              NetworkAuthenticationPolicy.prompt(for: error, endpoint: target.endpoint) != nil
                || (target.endpoint.transport == .ssh
                    && NetworkAuthenticationPolicy.isHostKeyFailure(error)) else { return false }
        let attempted = lastHTTPSAttempt.flatMap {
            $0.repository == repository.url && $0.endpoint == target.endpoint ? $0.username : nil
        }
        let preferred = attempted ?? credentials.preferredUsername(for: target.endpoint) ?? target.endpoint.username
        var privateKey: URL?
        var preferredSSHUsername: String?
        if target.endpoint.transport == .ssh {
            preferredSSHUsername = preferred
            if let preferred, case let .ssh(_, key, _)? = try? credentials.load(for: target.endpoint, username: preferred) { privateKey = key }
        } else if let candidate = target.endpoint.convertingToSSH(username: "git", port: 22) {
            preferredSSHUsername = credentials.preferredUsername(for: candidate)
            if let preferredSSHUsername,
               case let .ssh(_, key, _)? = try? credentials.load(for: candidate, username: preferredSSHUsername) { privateKey = key }
        }
        // A stored credential the server explicitly rejected is deleted if
        // the user cancels, so the next operation does not repeat the loop.
        if let preferred, credentials.preferredUsername(for: target.endpoint) == preferred,
           (try? credentials.load(for: target.endpoint, username: preferred)) != nil,
           NetworkAuthenticationPolicy.credentialWasRejected(error)
            || NetworkAuthenticationPolicy.prompt(for: error, endpoint: target.endpoint) == .ssh,
           !NetworkAuthenticationPolicy.isHostKeyFailure(error) {
            rejectedStoredCredential = (target.endpoint, preferred)
        } else {
            rejectedStoredCredential = nil
        }
        var hostKeyLines: [String] = []
        var hostKeyFingerprints: [String] = []
        if NetworkAuthenticationPolicy.isHostKeyFailure(error) {
            if NetworkAuthenticationPolicy.isChangedHostKey(error) {
                submissionError = networkText("hostKeyChanged")
            } else {
                hostKeyLines = (try? await SSHHostKeyTrust.scan(host: target.endpoint.host,
                                                                port: target.endpoint.port)) ?? []
                hostKeyFingerprints = hostKeyLines.compactMap(SSHHostKeyTrust.fingerprint(forKeyscanLine:))
                submissionError = networkText(hostKeyLines.isEmpty ? "hostKeyVerificationFailed" : "hostKeyTrustPrompt")
            }
            guard !Task.isCancelled, presentationGeneration == generation, isCurrent() else { return false }
        } else {
            submissionError = target.endpoint.transport == .https && NetworkAuthenticationPolicy.credentialWasRejected(error)
                ? networkText("httpsCredentialRejected") : nil
        }
        request = RemoteAuthenticationRequest(repository: repository, operation: operation, remoteName: remoteName, target: target,
                                              preferredUsername: preferred, preferredSSHUsername: preferredSSHUsername,
                                              privateKey: privateKey, hostKeyLines: hostKeyLines,
                                              hostKeyFingerprints: hostKeyFingerprints, retry: retry)
        return true
    }

    /// Trust the scanned host key in the app-owned known-hosts file, then
    /// retry the original operation. Changed keys are never offered here.
    func trustHostKey(requestID: UUID, isCurrent: () -> Bool) async {
        guard let request, request.id == requestID, !request.hostKeyLines.isEmpty,
              !isSubmitting, isCurrent() else { return }
        do {
            try SSHHostKeyTrust.trust(lines: request.hostKeyLines)
        } catch {
            submissionError = OperationFailure.message(error, repository: request.repository.url)
            return
        }
        let username = credentials.preferredUsername(for: request.endpoint) ?? request.endpoint.username
        let stored = username.flatMap { try? credentials.load(for: request.endpoint, username: $0) } ?? nil
        self.request = nil
        submissionError = nil
        rejectedStoredCredential = nil
        request.retry(.init(credential: stored, credentialSaveTarget: nil, remoteChanged: false))
    }

    func submit(_ submission: RemoteAuthenticationSubmission, requestID: UUID, isCurrent: () -> Bool) async {
        guard let request, request.id == requestID, !isSubmitting, !Task.isCancelled, isCurrent() else { return }
        if case let .https(_, password) = submission.credential {
            if let key = NetworkAuthenticationPolicy.tokenValidationMessageKey(password, endpoint: request.endpoint) {
                submissionError = networkText(key)
                return
            }
        }
        let generation = presentationGeneration
        func canContinue() -> Bool {
            !Task.isCancelled && presentationGeneration == generation && self.request?.id == request.id && isCurrent()
        }
        isSubmitting = true
        submissionError = nil
        defer {
            isSubmitting = false
            if self.request?.id == request.id, !canContinue() {
                self.request = nil
                submissionError = nil
            }
        }
        do {
            let remoteChanged: Bool
            if request.endpoint.transport == .https, case let .ssh(username, _, _) = submission.credential,
               let port = submission.sshPort {
                let plan = try await GitCommandLog.$suppressRoutineReads.withValue(true) {
                    try await request.repository.remoteSSHMigrationPlan(for: request.operation, username: username,
                                                                        port: port, remoteName: request.remoteName)
                }
                guard canContinue() else { return }
                guard plan.source == request.target else {
                    submissionError = networkText("authenticationTargetChanged")
                    return
                }
                try await perform(with: submission.credential) {
                    try await request.repository.migrateRemoteToSSH(plan, credential: submission.credential)
                    try credentials.save(submission.credential, for: plan.replacement)
                }
                remoteChanged = true
            } else {
                let current = await resolveTarget(for: request.repository, operation: request.operation, remoteName: request.remoteName)
                guard canContinue() else { return }
                guard current == request.target else {
                    submissionError = networkText("authenticationTargetChanged")
                    return
                }
                if case let .https(username, _) = submission.credential {
                    lastHTTPSAttempt = (request.repository.url, request.endpoint, username)
                }
                remoteChanged = false
            }
            guard canContinue() else { return }
            self.request = nil
            request.retry(.init(credential: submission.credential, credentialSaveTarget: remoteChanged ? nil : request.target, remoteChanged: remoteChanged))
        } catch {
            guard canContinue() else { return }
            submissionError = OperationFailure.message(error, repository: request.repository.url)
        }
    }

    func cancel() {
        presentationGeneration = UUID()
        guard !isSubmitting else { return }
        lastHTTPSAttempt = nil
        if request != nil, let rejected = rejectedStoredCredential {
            try? credentials.delete(for: rejected.endpoint, username: rejected.username)
        }
        rejectedStoredCredential = nil
        if request != nil { request = nil }
        if submissionError != nil { submissionError = nil }
    }

    func save(_ credential: NetworkCredential, for repository: GitRepository, operation: NetworkOperation,
              remoteName: String? = nil, expected: RemoteAuthenticationTarget) async throws {
        let current = await resolveTarget(for: repository, operation: operation, remoteName: remoteName)
        try Task.checkCancellation()
        guard current == expected else { throw GitError(networkText("authenticationTargetChanged")) }
        try credentials.save(credential, for: expected.endpoint)
    }

    func perform<T>(with credential: NetworkCredential?, _ operation: () async throws -> T) async throws -> T {
        guard case let .ssh(_, key, _)? = credential else { return try await operation() }
        let accessed = key.startAccessingSecurityScopedResource()
        defer { if accessed { key.stopAccessingSecurityScopedResource() } }
        return try await operation()
    }
}

extension RepositoryStore {
    func canPresentAuthentication(for repository: GitRepository) -> Bool {
        self.repository === repository && pendingRepositoryPath == nil
    }
}
