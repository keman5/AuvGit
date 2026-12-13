import Foundation

public struct GitError: LocalizedError, Sendable {
    public let message: String
    public let exitCode: Int32?
    /// Captured output prefix retained when the full output exceeded the
    /// capture limit, so the operation log keeps the beginning of it.
    public let capturedOutput: String?
    public var errorDescription: String? { message }
    public var isOutsideRepository: Bool { exitCode == 128 && message.hasPrefix("fatal: not a git repository (or any of the parent directories):") }
    public init(_ message: String, exitCode: Int32? = nil, capturedOutput: String? = nil) {
        self.exitCode = exitCode
        self.capturedOutput = capturedOutput
        self.message = message.replacingOccurrences(of: #"(https?://)[^/\s@]+@"#, with: "$1[redacted]@", options: .regularExpression)
    }
}

/// Coarse failure classification for Git errors, shared by the UI layer's
/// `OperationFailure` presentation and by retry/authentication decisions.
/// Classification is derived from the exit code and the (already redacted)
/// message; it never changes the message shown to the user.
public enum GitErrorCategory: String, CaseIterable, Sendable {
    case outsideRepository
    case invalidInput
    case transportPolicy
    case authentication
    case network
    case conflict
    case permission
    case outputLimit
    case timeout
    case cancelled
    case unknown
}

public extension GitError {
    var category: GitErrorCategory {
        if isOutsideRepository { return .outsideRepository }
        let text = message.lowercased()
        if message == GitSecurityPolicy.transportRejection
            || text.contains("custom git transports") { return .transportPolicy }
        if text.contains("timed out") { return .timeout }
        if text.contains("32 mb display limit") { return .outputLimit }
        if text.hasPrefix("invalid ") || text.contains("is not allowed")
            || text.contains("must be a single line") { return .invalidInput }
        if text.contains("authentication failed") || text.contains("permission denied (publickey")
            || text.contains("could not read username") || text.contains("terminal prompts disabled") {
            return .authentication
        }
        if text.contains("could not resolve host") || text.contains("connection refused")
            || text.contains("connection timed out") || text.contains("network is unreachable")
            || text.contains("connection closed") || text.contains("connection reset") {
            return .network
        }
        if text.contains("conflict") || text.contains("unmerged") { return .conflict }
        if text.contains("permission denied") || text.contains("operation not permitted")
            || text.contains("read-only file system") { return .permission }
        return .unknown
    }

    /// Whether retrying after supplying credentials could succeed.
    var maySucceedWithCredentials: Bool { category == .authentication }

    /// Whether the failure is transient network trouble worth a later retry.
    var isTransientNetworkFailure: Bool { category == .network || category == .timeout }
}

/// Mapping interface for the UI layer: any error crossing into presentation
/// can be classified without the UI re-parsing Git diagnostics.
public enum GitFailureClassification {
    public static func category(of error: Error) -> GitErrorCategory {
        if error is CancellationError { return .cancelled }
        if let gitError = error as? GitError { return gitError.category }
        if error is NetworkRemoteFailure { return .network }
        return .unknown
    }
}
