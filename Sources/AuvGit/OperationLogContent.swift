import Foundation
import GitCore

/// Captured on the main actor; archive reads and formatting happen on the loader actor.
struct OperationLogSnapshot: Sendable {
    let records: [GitCommandRecord]
    let exitLabel: String
    let expiredMessage: String
    let captureLimitMessage: String
    var completedLabel = "Completed"
    var failedLabel = "Failed"
    var cancelledLabel = "Cancelled"
    var runningLabel = "Running"
    var incompleteMessage = "Some output is missing or was truncated to fit the size limit."
    var locale = Locale.current
    var identity: [UUID] { records.map(\.id) }

    func statusLabel(for record: GitCommandRecord) -> String {
        switch record.status {
        case .completed: return completedLabel
        case .failed: return failedLabel
        case .cancelled: return cancelledLabel
        case .inProgress: return runningLabel
        case .expectedNonZeroExit: return exitLabel + ": \(record.exitCode ?? 0)"
        }
    }
    /// Header lines shared by preview, full view, copy and export so every
    /// surface carries the same status, duration and localized date.
    func headerLines(for record: GitCommandRecord) -> [String] {
        var lines = [record.date.formatted(Date.FormatStyle(date: .abbreviated, time: .standard).locale(locale)),
                     record.operation,
                     statusLabel(for: record) + " · " + String(format: "%.2fs", record.duration),
                     record.directory, record.command]
        if let code = record.exitCode { lines.append(exitLabel + ": \(code)") }
        return lines
    }
}

struct OperationLogContent: Sendable {
    let text: String
    let pages: [String]
    let complete: Bool

    static func pages(for text: String, limit: Int = 32_768) -> [String] {
        precondition(limit > 0)
        var pages: [String] = []
        var start = text.startIndex
        while start < text.endIndex {
            let end = text.index(start, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
            pages.append(String(text[start..<end]))
            start = end
        }
        return pages.isEmpty ? [""] : pages
    }
}

struct OperationLogPreview: Sendable {
    let text: String
    let truncated: Bool
    let fullOutputAvailable: Bool
}

/// Cancellation token for a streaming export: superseding an export cancels
/// its token, and the exporter checks it before the final rename so a
/// superseded export never lands on the destination.
final class OperationLogExportToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

actor OperationLogContentLoader {
    static let shared = OperationLogContentLoader()
    /// Total budget for one assembled full-output text (copy/view). Export
    /// streams to disk under the same budget instead of building the string.
    static let totalByteLimit = 64 * 1024 * 1024
    private var cache: [String: OperationLogContent] = [:]
    private var order: [String] = []
    private var bytes = 0
    private let budget = 8 * 1024 * 1024

    /// Preview assembly is bounded (32K of already-retained prefixes) and
    /// touches no archives, so it runs synchronously off the loader actor:
    /// a large load/export can never queue previews behind it.
    nonisolated func preview(_ snapshot: OperationLogSnapshot, limit: Int = 32_768) throws -> OperationLogPreview {
        try Self.makePreview(snapshot, limit: limit)
    }

    static func makePreview(_ snapshot: OperationLogSnapshot, limit: Int = 32_768) throws -> OperationLogPreview {
        precondition(limit > 0)
        // Reserve room for every later record's header so one large parent
        // output cannot crowd all child commands out of the preview.
        let headers = snapshot.records.map { snapshot.headerLines(for: $0) }
        let headerCosts = headers.map { min($0.joined(separator: "\n").count, 1024) }
        var text = "", remaining = limit
        var truncated = snapshot.records.contains(where: \.previewTruncated)
        for (index, record) in snapshot.records.enumerated() {
            try Task.checkCancellation()
            let reserve = headerCosts[(index + 1)...].reduce(0, +)
            var parts = headers[index]
            if !record.output.isEmpty { parts.append(record.output) }
            if let error = record.error { parts.append(error) }
            if record.error?.contains("32 MB display limit") == true { parts.append(snapshot.captureLimitMessage) }
            for (partIndex, part) in parts.enumerated() {
                let isHeader = partIndex < headers[index].count
                let allowance = isHeader ? remaining : max(0, remaining - reserve)
                let value = text.isEmpty ? part : "\n" + part
                if allowance <= 0 {
                    if !value.isEmpty { truncated = true }
                    continue
                }
                let end = value.index(value.startIndex, offsetBy: allowance, limitedBy: value.endIndex) ?? value.endIndex
                let fragment = value[..<end]
                text.append(contentsOf: fragment)
                remaining -= fragment.count
                if end != value.endIndex { truncated = true }
            }
        }
        return OperationLogPreview(text: text, truncated: truncated,
            fullOutputAvailable: snapshot.records.allSatisfy(\.fullOutputAvailable))
    }

    /// Assembles the full text under a total byte budget. Over-budget
    /// content is truncated and reported incomplete instead of growing
    /// without bound; pages are only built when the caller displays them.
    func load(_ snapshot: OperationLogSnapshot, includePages: Bool = true) throws -> OperationLogContent {
        try Task.checkCancellation()
        let key = snapshot.identity.map(\.uuidString).joined(separator: ",") + snapshot.exitLabel + snapshot.expiredMessage + snapshot.captureLimitMessage + snapshot.completedLabel + snapshot.locale.identifier
        // Availability is checked even for cached content so expired archives cannot be exported.
        let available = snapshot.records.allSatisfy(\.fullOutputAvailable)
        if includePages, available, let cached = cache[key] { return cached }
        var text = ""
        var complete = true
        for record in snapshot.records {
            try Task.checkCancellation()
            let contents = record.fullContents()
            complete = complete && contents.complete
            var lines = snapshot.headerLines(for: record)
            if !contents.output.isEmpty { lines.append(contents.output) }
            if let error = contents.error { lines.append(error) }
            if !contents.complete { lines.append(snapshot.expiredMessage) }
            if record.error?.contains("32 MB display limit") == true { lines.append(snapshot.captureLimitMessage) }
            for line in lines {
                let chunk = text.isEmpty ? line : "\n" + line
                let room = Self.totalByteLimit - text.utf8.count
                if chunk.utf8.count <= room {
                    text += chunk
                } else {
                    if room > 0 { text += String(decoding: Array(chunk.utf8.prefix(room)), as: UTF8.self) }
                    complete = false
                    break
                }
            }
            if !complete, text.utf8.count >= Self.totalByteLimit { break }
        }
        if !complete { text += "\n" + snapshot.incompleteMessage }
        try Task.checkCancellation()
        let result = OperationLogContent(text: text,
            pages: includePages ? OperationLogContent.pages(for: text) : [], complete: complete)
        if includePages {
            // Pages retain their own storage as well as the complete text.
            let cost = text.utf8.count * 2
            if complete && cost <= budget {
                while bytes + cost > budget || order.count >= 4 {
                    let oldest = order.removeFirst()
                    if let removed = cache.removeValue(forKey: oldest) { bytes -= removed.text.utf8.count * 2 }
                }
                cache[key] = result; order.append(key); bytes += cost
            }
        }
        return result
    }

    /// Streams records to a temporary file next to the destination and
    /// renames it into place only when complete and not superseded.
    /// Returns false when the content is incomplete (expired archive or
    /// over the total budget); nothing is written to the destination then.
    func export(_ snapshot: OperationLogSnapshot, to destination: URL, token: OperationLogExportToken) throws -> Bool {
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".auvgit-log-export-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: temporary)
        var written = 0
        var complete = true
        var first = true
        func write(_ value: String) throws {
            let chunk = first ? value : "\n" + value
            first = false
            let data = Data(chunk.utf8)
            if written + data.count > Self.totalByteLimit {
                let room = Self.totalByteLimit - written
                if room > 0 { try handle.write(contentsOf: data.prefix(room)); written += room }
                complete = false
                return
            }
            try handle.write(contentsOf: data)
            written += data.count
        }
        for record in snapshot.records {
            try Task.checkCancellation()
            if token.isCancelled { try? handle.close(); return false }
            let contents = record.fullContents()
            complete = complete && contents.complete
            for line in snapshot.headerLines(for: record) { try write(line) }
            if !contents.output.isEmpty { try write(contents.output) }
            if let error = contents.error { try write(error) }
            if !contents.complete { try write(snapshot.expiredMessage) }
            if record.error?.contains("32 MB display limit") == true { try write(snapshot.captureLimitMessage) }
            if !complete, written >= Self.totalByteLimit { break }
        }
        if !complete { try write(snapshot.incompleteMessage) }
        try handle.close()
        try Task.checkCancellation()
        guard complete, !token.isCancelled else { return false }
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
        return true
    }
}
