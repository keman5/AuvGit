import Foundation

extension RemoteService {
    public func fetch(credential: NetworkCredential? = nil) async throws { _ = try await runNetwork(.fetch, credential: credential, progress: { _ in }) }
    public func pull(credential: NetworkCredential? = nil) async throws { _ = try await runNetwork(.pull, credential: credential, progress: { _ in }) }
    public func push(credential: NetworkCredential? = nil) async throws { _ = try await runNetwork(.push, credential: credential, progress: { _ in }) }
}
