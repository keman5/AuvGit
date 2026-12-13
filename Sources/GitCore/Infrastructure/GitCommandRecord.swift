import Foundation
import Darwin

public enum GitCommandRecordStatus: Sendable {
    case completed, failed, cancelled, expectedNonZeroExit, inProgress
}

public struct GitCommandRecord: Identifiable, Sendable {
    public let id = UUID()
    public let date: Date
    public let directory: String
    public let command: String
    public let output: String
    public let error: String?
    public let duration: TimeInterval
    public let exitCode: Int32?
    public let operation: String
    public let cancelled: Bool
    public let userInitiated: Bool
    public let operationID: UUID?
    /// The command was allowed to exit non-zero (diff/grep/rev-parse probes);
    /// such records must not be presented as plain successes.
    public let expectedNonZeroExit: Bool
    /// Placeholder for a user operation that has begun but not finished.
    public let inProgress: Bool
    private let archive: GitLogArchive?
    public let previewTruncated: Bool
    public var status: GitCommandRecordStatus {
        if inProgress { return .inProgress }
        if cancelled { return .cancelled }
        if error != nil { return .failed }
        if let exitCode, exitCode != 0 { return expectedNonZeroExit ? .expectedNonZeroExit : .failed }
        return .completed
    }
    /// Retained in-memory size of the preview fields, for retention budgets.
    public var retainedByteCount: Int {
        command.utf8.count + output.utf8.count + (error?.utf8.count ?? 0) + operation.utf8.count + directory.utf8.count
    }
    public var fullOutputAvailable: Bool { !previewTruncated || archive?.available == true }
    public var fullOutput: String { archive?.read()?.output ?? output }
    public var fullError: String? { archive?.read()?.error ?? error }
    public func fullContents() -> (output: String, error: String?, complete: Bool) {
        guard let contents = archive?.read() else { return (output, error, !previewTruncated) }
        return (contents.output, contents.error, true)
    }
    init(date: Date, directory: String, command: String, output: String, error: String?, duration: TimeInterval, exitCode: Int32?, operation: String, cancelled: Bool = false, userInitiated: Bool = false, operationID: UUID? = nil, expectedNonZeroExit: Bool = false, inProgress: Bool = false) {
        self.date = date; self.directory = directory; self.command = command
        self.duration = duration; self.exitCode = exitCode; self.operation = operation; self.cancelled = cancelled; self.userInitiated = userInitiated; self.operationID = operationID
        self.expectedNonZeroExit = expectedNonZeroExit; self.inProgress = inProgress
        previewTruncated = output.count > 32_768 || (error?.count ?? 0) > 32_768
        self.output = String(output.prefix(32_768)); self.error = error.map { String($0.prefix(32_768)) }
        archive = previewTruncated ? GitLogArchive(output: output, error: error) : nil
    }
}

/// Files belong to their record and disappear when its final copy is released.
/// A per-process budget also evicts old archives while records remain visible.
/// Encoding and writing happen on a background queue so recording a large
/// command never blocks the caller (which may be the main actor); readers
/// wait for the pending write instead of observing a partial file.
/// File names carry the owning pid: startup cleanup and budget eviction only
/// touch this process's files, plus day-old leftovers of processes that are
/// no longer alive, so a second running instance cannot lose its archives.
/// Lock-guarded shared mutable state. `OSAllocatedUnfairLock` would need
/// `import os`, which is outside GitCore's framework boundary, so this is
/// the checked-by-construction equivalent: the value is only reachable
/// inside `withLock`. Unchecked because the compiler cannot verify that.
final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}

final class GitLogArchive: @unchecked Sendable {
    struct Contents: Codable { let output: String; let error: String? }
    private static let writer = DispatchQueue(label: "AuvGit.GitLogArchive", qos: .utility)
    private static let budget = 64 * 1024 * 1024
    static var ownPrefix: String { "auvgit-log-\(ProcessInfo.processInfo.processIdentifier)-" }
    // The archive registry is shared mutable state; every access goes
    // through this lock.
    private static let files = LockedValue(initialFiles())
    private static func initialFiles() -> [(URL, Int)] {
        let manager = FileManager.default
        let urls = (try? manager.contentsOfDirectory(at: manager.temporaryDirectory, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey])) ?? []
        return urls.filter { $0.lastPathComponent.hasPrefix("auvgit-log-") }.sorted {
            ((try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) < ((try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast)
        }.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey]) else { return nil }
            let age = Date().timeIntervalSince(values.creationDate ?? .distantPast)
            if shouldCleanArchiveFile(name: url.lastPathComponent, age: age) {
                try? manager.removeItem(at: url); return nil
            }
            // Only this process's files count against its budget or get evicted.
            guard url.lastPathComponent.hasPrefix(ownPrefix) else { return nil }
            return (url, values.fileSize ?? 0)
        }
    }
    /// A leftover is removable only when it is over a day old and its owning
    /// process is gone (or it predates pid-tagged names). Live foreign
    /// instances and this process's own files are never cleaned up here.
    static func shouldCleanArchiveFile(name: String, age: TimeInterval) -> Bool {
        guard age > 86400 else { return false }
        let rest = name.dropFirst("auvgit-log-".count)
        guard let dash = rest.firstIndex(of: "-"), let pid = Int32(rest[..<dash]) else { return true }
        if pid == ProcessInfo.processInfo.processIdentifier { return false }
        return kill(pid, 0) != 0 && errno == ESRCH
    }
    private let url: URL
    private let stateLock = NSLock()
    private var writeFinished = false
    private var writeFailed = false
    private var released = false
    private let writeDone = DispatchSemaphore(value: 0)
    init?(output: String, error: String?) {
        // Reserve budget synchronously with an upper-bound size estimate;
        // the exact encoded size replaces it once the write lands.
        let estimate = output.utf8.count + (error?.utf8.count ?? 0) + 64
        guard estimate <= Self.budget else { return nil }
        url = FileManager.default.temporaryDirectory.appendingPathComponent(Self.ownPrefix + UUID().uuidString)
        Self.files.withLock { files in
            files.removeAll { !FileManager.default.fileExists(atPath: $0.0.path) }
            while files.reduce(estimate, { $0 + $1.1 }) > Self.budget || files.count >= 200 {
                let oldest = files.removeFirst(); try? FileManager.default.removeItem(at: oldest.0)
            }
            files.append((url, estimate))
        }
        let contents = Contents(output: output, error: error)
        let fileURL = url
        Self.writer.async { [weak self] in
            var size: Int?
            if let data = try? JSONEncoder().encode(contents), data.count <= Self.budget,
               FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600]),
               let handle = try? FileHandle(forWritingTo: fileURL) {
                do { try handle.write(contentsOf: data); size = data.count } catch { size = nil }
                try? handle.close()
            }
            guard let self else { try? FileManager.default.removeItem(at: fileURL); return }
            self.stateLock.lock()
            self.writeFinished = true
            self.writeFailed = size == nil
            let released = self.released
            self.stateLock.unlock()
            if let size {
                Self.files.withLock { files in
                    if let index = files.firstIndex(where: { $0.0 == self.url }) { files[index].1 = size }
                }
            }
            if size == nil || released { try? FileManager.default.removeItem(at: self.url) }
            self.writeDone.signal()
        }
    }
    var available: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        if !writeFinished { return true }
        return !writeFailed && FileManager.default.fileExists(atPath: url.path)
    }
    func read() -> Contents? {
        stateLock.lock(); let finished = writeFinished; stateLock.unlock()
        if !finished { writeDone.wait(); writeDone.signal() }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Contents.self, from: data)
    }
    deinit {
        stateLock.lock(); released = true; let finished = writeFinished; stateLock.unlock()
        Self.files.withLock { $0.removeAll { $0.0 == url } }
        if finished { try? FileManager.default.removeItem(at: url) }
        // A pending writer removes the file itself once it lands.
    }
}
