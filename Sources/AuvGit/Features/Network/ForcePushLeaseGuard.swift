import GitCore

/// Phase 1 leftover, wired in phase 7a: re-check the confirmed
/// force-push lease at operation execution time, mirroring the
/// history-reset precondition/verify pattern. GitCore still checks
/// the lease atomically with force-with-lease; this guard only
/// fails earlier, with the same message, when the locally cached
/// preview proves the confirmed pin is already stale. When the push
/// mapping is not locally cacheable there is nothing to compare and
/// the atomic GitCore lease remains the only check, as before.
enum ForcePushLeaseGuard {
    static func precondition(repository: GitRepository, preview: ForcePushPreview) async throws {
        guard let current = try await repository.cachedForcePushPreview(),
              current.remote == preview.remote,
              current.remoteBranch == preview.remoteBranch else { return }
        guard current.localCommit == preview.localCommit,
              current.remoteCommit == preview.remoteCommit else {
            throw GitError("The branch or push configuration changed after confirmation. Preview the push again.")
        }
    }

    static func verify(repository: GitRepository, preview: ForcePushPreview) async throws {
        // After a successful push the tracking ref moves to the local
        // commit, so the cached preview disappears or pins a different
        // remote commit. The exact confirmed pin surviving means the
        // push did not take effect.
        guard let current = try await repository.cachedForcePushPreview(),
              current.remote == preview.remote,
              current.remoteBranch == preview.remoteBranch,
              current.localCommit == preview.localCommit,
              current.remoteCommit == preview.remoteCommit else { return }
        throw GitError("The branch or push configuration changed after confirmation. Preview the push again.")
    }
}
