import Foundation

public enum BoundedProcessError: Error { case timedOut }

/// A cancellable subprocess with bounded lifetime and discarded diagnostics.
/// Intended for providers that return their result in an explicitly named file.
public final class BoundedProcess: Sendable {
    public init() {}

    public func run(executable: URL, arguments: [String], directory: URL, environment: [String: String],
                    input: URL, timeout: TimeInterval = 90) async throws -> Int32 {
        let cancellation = SubprocessCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await Task.detached(priority: Task.currentPriority) {
                let pid = try Subprocess.start(executable: executable.path, arguments: arguments, directory: directory,
                    environment: environment, input: input, cancellation: cancellation)
                do {
                    let exit = try Subprocess.wait(for: pid, timeout: max(0.01, timeout), cancellation: cancellation)
                    return exit.signal == 0 ? exit.code : exit.signal
                } catch SubprocessError.timedOut {
                    throw BoundedProcessError.timedOut
                }
            }.value
        } onCancel: { cancellation.cancel() }
    }
}
