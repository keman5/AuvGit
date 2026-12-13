import Foundation

/// Redacts a streamed progress feed without leaking secrets that straddle
/// pipe chunk boundaries. Complete lines are redacted and emitted at once;
/// a partial line is held back. A line that grows past the holdback limit
/// emits a redacted prefix, and if that prefix ends inside a secret value
/// the remainder of the value is suppressed until whitespace.
final class RedactingChunkBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let credentials: [String]
    private var pending = ""
    private var suppressingValue = false
    init(credentials: [String]) { self.credentials = credentials }
    private var holdback: Int { max(128, (credentials.map(\.count).max() ?? 0) + 64) }
    func accept(_ chunk: String) -> String {
        lock.lock(); defer { lock.unlock() }
        var input = chunk
        if suppressingValue {
            let rest = input.drop(while: { !$0.isWhitespace })
            suppressingValue = rest.isEmpty
            input = String(rest)
            if input.isEmpty { return "" }
        }
        pending += input
        var emitted = ""
        while let cut = pending.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let line = pending[...cut]
            emitted += GitCommandLog.redact(String(line), credentials: credentials)
            pending = String(pending[pending.index(after: cut)...])
        }
        if pending.count > holdback * 4 {
            var prefix = String(pending.prefix(pending.count - holdback))
            pending = String(pending.dropFirst(prefix.count))
            if let valueStart = Self.openSecretValueStart(in: prefix) {
                suppressingValue = true
                prefix = String(prefix[..<valueStart]) + "[redacted]"
                // The held tail is the continuation of the secret value.
                let rest = pending.drop(while: { !$0.isWhitespace })
                suppressingValue = rest.isEmpty
                pending = String(rest)
            }
            emitted += GitCommandLog.redact(prefix, credentials: credentials)
        }
        return emitted
    }
    func flush() -> String {
        lock.lock(); defer { lock.unlock() }
        let rest = suppressingValue ? "" : GitCommandLog.redact(pending, credentials: credentials)
        pending = ""; suppressingValue = false
        return rest
    }
    /// If `text` ends inside a `key=value` / Authorization / Bearer secret
    /// value, returns where that value starts.
    private static func openSecretValueStart(in text: String) -> String.Index? {
        let pattern = #"(?i)(?:authorization:\s*\S+\s+|\bbearer\s+|(?<![A-Za-z0-9_-])["']?(?:password|passwd|pwd|passphrase|access[_-]?token|refresh[_-]?token|token|client[_-]?secret|secret|api[_-]?key|private[_-]?key|auth)["']?[ \t]*[:=][ \t]*["']?)(\S*)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return range.lowerBound
    }
}
