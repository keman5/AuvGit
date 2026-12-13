import Foundation
import GitCore

/// Phase 1 of the architecture refactor (docs/architecture/refactor-plan.md):
/// every user write operation is described once as an `OperationIntent` and
/// executed by `OperationPipeline`, instead of each call site open-coding
/// precondition checks, execution, verification and failure handling inside
/// `RepositoryStore.operation`.
///
/// The pipeline deliberately does not own presentation state: busy flags,
/// the operation log, progress, activity recording and the post-operation
/// refresh stay in `RepositoryStore`, which builds the intent and consumes
/// the `OperationOutcome`. Cancellation keeps flowing through the existing
/// user-operation task handle, so the footer cancel button is unchanged.

/// How much of the repository snapshot an operation invalidates.
enum RefreshScope: Equatable, Sendable {
    /// No refresh; the caller refreshes something narrower itself
    /// (e.g. `performRepositoryContextOperation`'s sidebar context).
    case none
    /// File status only. `paths == nil` refreshes every path.
    case filesOnly(paths: [String]?)
    /// Full snapshot refresh (files, branches, history, ...).
    case full

    /// Maps the legacy `operation(refreshFilesOnly:fileStatusPaths:)` flags.
    static func legacy(refreshFilesOnly: Bool, fileStatusPaths: [String]?) -> RefreshScope {
        refreshFilesOnly ? .filesOnly(paths: fileStatusPaths) : .full
    }

    var isFilesOnly: Bool {
        if case .filesOnly = self { return true }
        return false
    }

    /// The scope actually applied after the operation finishes. A failed
    /// files-only operation widens to every path: the partial write may
    /// have touched files outside the requested set, so the narrow list
    /// can no longer be trusted. This preserves the pre-pipeline behavior.
    func applied(failed: Bool) -> RefreshScope {
        guard failed, case .filesOnly = self else { return self }
        return .filesOnly(paths: nil)
    }
}

/// The pipeline stage an operation stopped in.
enum OperationStage: Equatable, Sendable {
    case precondition
    case execution
    case verification
}

/// Failure taxonomy for user operations. The store still reports the
/// underlying error verbatim; the kind exists so logging, recovery UI and
/// later phases can branch on *why* an operation failed without string
/// matching. See the error taxonomy in the refactor plan.
enum OperationFailureKind: Equatable, Sendable {
    /// The confirmed state no longer holds; nothing was executed.
    case preconditionFailed
    /// The operation itself failed; it may have partially applied.
    case executionFailed
    /// The operation ran but the expected end state does not hold.
    case verificationFailed
    /// The user cancelled (footer cancel button / task cancellation).
    case cancelled
    /// The intent's cooperative timeout fired and cancelled the work.
    case timedOut

    static func classify(_ error: Error, stage: OperationStage) -> OperationFailureKind {
        if error is CancellationError || (error as? PullRecoveryFailure)?.cancelled == true {
            return .cancelled
        }
        switch stage {
        case .precondition: return .preconditionFailed
        case .execution: return .executionFailed
        case .verification: return .verificationFailed
        }
    }
}

/// Thrown (as the outcome failure) when an intent's timeout cancels work
/// that then unwinds with `CancellationError`. Work that ignores
/// cancellation and completes anyway still reports success: a finished
/// write must not be misreported as timed out.
struct OperationTimeoutError: LocalizedError, Sendable {
    let operationName: String
    let timeout: TimeInterval
    var errorDescription: String? {
        "Operation timed out after \(Int(timeout))s: \(operationName)"
    }
}

/// One user write operation, described declaratively.
///
/// `precondition` re-checks the state the user confirmed (fingerprints,
/// expected HEAD, leases) immediately before executing, closing the gap
/// between confirmation and execution. `verify` checks the expected end
/// state after execution; a verify failure is reported as an operation
/// failure even though the body itself did not throw.
struct OperationIntent {
    let name: String
    let refreshScope: RefreshScope
    /// Whether execution waits for background sync to wind down first.
    /// Files-only operations never wait (see `RepositoryStore.operation`).
    let waitForBackgroundSync: Bool
    /// Cooperative timeout in seconds; `nil` (every current caller) means
    /// no pipeline timeout — GitProcess keeps its own per-command limits
    /// and the user cancel button remains the escape hatch.
    let timeout: TimeInterval?
    let precondition: ((GitRepository) async throws -> Void)?
    let verify: ((GitRepository) async throws -> Void)?
    let body: (GitRepository) async throws -> Void

    init(name: String,
         refreshScope: RefreshScope,
         waitForBackgroundSync: Bool = true,
         timeout: TimeInterval? = nil,
         precondition: ((GitRepository) async throws -> Void)? = nil,
         verify: ((GitRepository) async throws -> Void)? = nil,
         body: @escaping (GitRepository) async throws -> Void) {
        self.name = name
        self.refreshScope = refreshScope
        self.waitForBackgroundSync = waitForBackgroundSync
        self.timeout = timeout
        self.precondition = precondition
        self.verify = verify
        self.body = body
    }
}

/// The result of running an intent. `failure` is the exact error the
/// pre-pipeline code would have surfaced; `failureKind`/`stage` classify it.
struct OperationOutcome {
    let failure: Error?
    let failureKind: OperationFailureKind?
    /// Stage the operation stopped in; `nil` on success.
    let stage: OperationStage?
    var succeeded: Bool { failure == nil }

    static let success = OperationOutcome(failure: nil, failureKind: nil, stage: nil)

    static func failed(_ error: Error, stage: OperationStage) -> OperationOutcome {
        OperationOutcome(failure: error,
                         failureKind: OperationFailureKind.classify(error, stage: stage),
                         stage: stage)
    }
}

/// Executes intents: precondition re-check → body → verification, with
/// cancellation honored between stages and failures classified.
///
/// `@MainActor` for phase 1 so intent closures keep exactly the isolation
/// they had inside `RepositoryStore.operation` (whose task inherits the
/// main actor); the awaits inside still suspend off the main thread for
/// Git work. Moving execution off the main actor is a later phase and
/// must not change call-site semantics.
@MainActor
enum OperationPipeline {
    static func execute(_ intent: OperationIntent, on repository: GitRepository) async -> OperationOutcome {
        guard let timeout = intent.timeout else {
            return await runStages(intent, on: repository)
        }
        let flag = TimeoutFlag()
        let work = Task { await runStages(intent, on: repository) }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            flag.fire()
            work.cancel()
        }
        let outcome = await work.value
        timer.cancel()
        if flag.fired, outcome.failureKind == .cancelled {
            return OperationOutcome(
                failure: OperationTimeoutError(operationName: intent.name, timeout: timeout),
                failureKind: .timedOut,
                stage: outcome.stage)
        }
        return outcome
    }

    private static func runStages(_ intent: OperationIntent, on repository: GitRepository) async -> OperationOutcome {
        if let precondition = intent.precondition {
            do {
                try Task.checkCancellation()
                try await precondition(repository)
            } catch {
                return .failed(error, stage: .precondition)
            }
        }
        do {
            try Task.checkCancellation()
            try await intent.body(repository)
        } catch {
            return .failed(error, stage: .execution)
        }
        if let verify = intent.verify {
            do {
                try Task.checkCancellation()
                try await verify(repository)
            } catch {
                return .failed(error, stage: .verification)
            }
        }
        return .success
    }

    /// Lock-protected one-shot flag shared with the timeout task.
    private final class TimeoutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var fired: Bool { lock.withLock { value } }
        func fire() { lock.withLock { value = true } }
    }
}
