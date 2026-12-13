import Foundation

/// Facade forwarders to `StashService`; the public API is unchanged.
extension GitRepository {
    public func renameStash(reference: String, message: String) async throws -> String {
        return try await stashService.renameStash(reference: reference, message: message)
    }
    public func renameStash(_ selected: GitStash, message: String) async throws -> String { return try await stashService.renameStash(selected, message: message) }
    public func dropStash(ref: String) async throws { try await stashService.dropStash(ref: ref) }
    public func dropStashes(_ selected: [GitStash]) async throws { try await stashService.dropStashes(selected) }
    public func stashDiff(ref: String) async throws -> String { return try await stashService.stashDiff(ref: ref) }
    public func stashes() async throws -> [GitStash] { return try await stashService.stashes() }
    public func stash(message: String) async throws { try await stashService.stash(message: message) }
    public func applyStash(ref: String) async throws { try await stashService.applyStash(ref: ref) }
    public func applyStash(_ selected: GitStash) async throws { try await stashService.applyStash(selected) }
}
