import Foundation

public struct BlameLine: Identifiable, Sendable {
    public let hash: String
    public let author: String
    public let email: String
    public let date: Date
    public let originalLine: Int
    public let line: Int
    public let code: String
    public var id: Int { line }
}
public struct ReflogEntry: Identifiable, Sendable {
    public let id: Int
    public let hash: String
    public let selector: String
    public let author: String
    public let email: String
    public let date: Date
    public let action: String
}
public extension GitRepository {
    func blameLines(path: String, revision: String = "HEAD") async throws -> [BlameLine] {
        try workflowPath(path)
        let hash = try await workflowRevision(revision)
        return HistoryInspectionParser.blame(try await workflowRead(["blame", "--line-porcelain", hash, "--", path]))
    }
    func reflogEntries(limit: Int = 1000) async throws -> [ReflogEntry] {
        // Bounded read: an unbounded reflog can exceed the output limit.
        // Unit-separator fields + NUL records keep newlines in %gs intact.
        HistoryInspectionParser.reflog(try await workflowRead(["reflog", "--all", "-n", String(max(0, limit)), "--date=unix", "-z", "--format=%H%x1f%gD%x1f%gn%x1f%ge%x1f%gs"]))
    }
}
public enum HistoryInspectionParser {
    public static func blame(_ text: String) -> [BlameLine] {
        var result: [BlameLine] = []
        var hash = "", author = "", email = "", timestamp: Double = 0, original = 0, line = 0
        var hasHeader = false
        for entry in text.components(separatedBy: "\n") {
            if entry.hasPrefix("\t") {
                // A content line without a recognized header is dropped
                // rather than attributed to the previous line's author.
                if hasHeader {
                    result.append(BlameLine(hash: hash, author: author, email: email, date: Date(timeIntervalSince1970: timestamp), originalLine: original, line: line, code: String(entry.dropFirst())))
                }
                hasHeader = false
                continue
            }
            let fields = entry.split(separator: " ")
            // SHA-1 (40) and SHA-256 (64) object IDs are both valid headers.
            if fields.count >= 3, [40, 64].contains(fields[0].count), fields[0].allSatisfy({ $0.isHexDigit }),
               let a = Int(fields[1]), let b = Int(fields[2]) {
                hash = String(fields[0]); original = a; line = b
                author = ""; email = ""; timestamp = 0; hasHeader = true
            }
            else if entry.hasPrefix("author ") { author = String(entry.dropFirst(7)) }
            else if entry.hasPrefix("author-mail ") { email = String(entry.dropFirst(12)).trimmingCharacters(in: CharacterSet(charactersIn: "<>")) }
            else if entry.hasPrefix("author-time ") { timestamp = Double(entry.dropFirst(12)) ?? 0 }
        }
        return result
    }
    public static func reflog(_ text: String) -> [ReflogEntry] {
        let records = text.contains("\0") ? text.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
                                           : text.split(separator: "\n").map(String.init)
        return records.enumerated().compactMap { index, row in
            let separator: Character = row.contains("\u{1F}") ? "\u{1F}" : "\0"
            let fields = row.split(separator: separator, maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 5 else { return nil }
            let selector = fields[1]
            let timestamp = selector.lastIndex(of: "{").flatMap { Double(selector[selector.index(after: $0)...].dropLast()) }
            // Unparseable dates stay visibly unknown instead of posing as 1970.
            return ReflogEntry(id: index, hash: fields[0], selector: selector, author: fields[2], email: fields[3],
                               date: timestamp.map { Date(timeIntervalSince1970: $0) } ?? .distantPast, action: fields[4])
        }
    }
}
