import Foundation
import CryptoKit

public enum NetworkOperation: String, CaseIterable, Sendable { case fetch, pull, pushPreview, push }
public struct NetworkProgress: Equatable, Sendable {
    public let message: String
    public let fraction: Double?
}
public enum GitProgressParser {
    public static func parse(_ line: String) -> NetworkProgress? {
        let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let safe = GitCommandLog.redact(clean)
        let regex = try! NSRegularExpression(pattern: #"(\d{1,3})%"#)
        if let match = regex.firstMatch(in: safe, range: NSRange(location: 0, length: safe.utf16.count)), let value = Double((safe as NSString).substring(with: match.range(at: 1))) {
            return NetworkProgress(message: safe, fraction: min(1, max(0, value / 100)))
        }
        return NetworkProgress(message: safe, fraction: nil)
    }
    /// Retains the original URL-only sanitization for callers of this API.
    public static func redact(_ text: String) -> String { GitCommandLog.redactRemoteURLs(text) }
}
final class ProgressLines: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = ""
    private let callback: @Sendable (NetworkProgress) -> Void
    init(_ callback: @escaping @Sendable (NetworkProgress) -> Void) { self.callback = callback }
    func accept(_ chunk: String) {
        lock.lock()
        pending += chunk
        let pieces = pending.components(separatedBy: CharacterSet.newlines)
        pending = pieces.last ?? ""
        if pending.utf16.count > 65_536 { pending = "" }
        let events = pieces.dropLast().compactMap(GitProgressParser.parse)
        lock.unlock()
        events.forEach(callback)
    }
    func finish() { lock.lock(); let value = pending; pending = ""; lock.unlock(); if let event = GitProgressParser.parse(value) { callback(event) } }
}
public struct NetworkOperationResult: Sendable {
    public let output: String
    public let pullOutcome: PullOperationOutcome?
    public let fetchOutcome: FetchOperationOutcome?
    /// Remotes that failed during a multi-remote fetch while others succeeded.
    public let failedRemotes: [String]
    public init(output: String, pullOutcome: PullOperationOutcome? = nil, fetchOutcome: FetchOperationOutcome? = nil,
                failedRemotes: [String] = []) {
        self.output = output; self.pullOutcome = pullOutcome; self.fetchOutcome = fetchOutcome
        self.failedRemotes = failedRemotes
    }
}
/// A fetch failure attributed to one remote, so authentication prompts and
/// retries target that remote instead of the branch's default remote.
public struct NetworkRemoteFailure: LocalizedError, Sendable {
    public let remote: String
    public let message: String
    public var errorDescription: String? { "Fetch from remote '\(remote)' failed: " + message }
    public init(remote: String, message: String) { self.remote = remote; self.message = message }
}
public struct CredentialConfiguration: Sendable {
    public let helpers: [String]
    public let sshAgentAvailable: Bool
}
