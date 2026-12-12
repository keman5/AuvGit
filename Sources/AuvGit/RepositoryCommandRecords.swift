import Combine
import Foundation
import GitCore

/// Routine command completions update the log without invalidating the workspace.
///
/// Retention is bounded by both count and retained bytes. User commands are
/// evicted as whole operation groups so a summary never keeps a partial set
/// of children; evicted operation ids are remembered so the UI can say the
/// details expired instead of implying no commands ran. Application failures
/// live in the user bucket (see GitCommandLog.applicationFailure) so routine
/// read churn cannot push them out.
@MainActor
final class RepositoryCommandRecords: ObservableObject {
    private static let routineLimit = 300
    static let userLimit = 1000
    private static let routineByteLimit = 8 * 1024 * 1024
    private static let userByteLimit = 16 * 1024 * 1024

    @Published private(set) var reads: [GitCommandRecord] = []
    @Published private(set) var userCommands: [GitCommandRecord] = []
    /// Bumped on every mutation; keys the details/commands caches.
    private(set) var version = 0
    private var evictedOperationIDs: [UUID] = []
    private var detailsCache: (key: String, value: [GitCommandRecord])?
    private var commandsCache: [UUID: (key: String, value: [GitCommandRecord])] = [:]

    func record(_ command: GitCommandRecord) {
        if command.userInitiated {
            userCommands.insert(command, at: 0)
            evictUserCommandGroupsIfNeeded(protecting: command.operationID)
        } else {
            Self.prepend(command, to: &reads, limit: Self.routineLimit, byteLimit: Self.routineByteLimit)
        }
        version += 1
    }

    /// Records an application failure once: the same directory and message
    /// inside a short window is a duplicate delivery, not a new failure.
    func recordApplicationFailure(directory: URL?, message: String) {
        let path = directory?.path ?? ""
        let duplicate = userCommands.contains {
            $0.operation == "Application operation" && $0.directory == path && $0.error == message
                && Date().timeIntervalSince($0.date) < 2
        }
        guard !duplicate else { return }
        record(GitCommandLog.applicationFailure(directory: directory, message: message))
    }

    /// Drops application-failure rows that duplicate a finished user
    /// operation's own summary (same message, same directory, recorded while
    /// the operation ran), so one failure is not listed twice.
    func removeApplicationFailures(message: String, directory: String, since: Date) {
        let before = userCommands.count
        userCommands.removeAll {
            $0.operation == "Application operation" && $0.directory == directory
                && $0.error == message && $0.date >= since.addingTimeInterval(-1)
        }
        if userCommands.count != before { version += 1 }
    }

    /// Removes child commands whose summary has been evicted, so they do
    /// not linger as orphan rows.
    func pruneChildren(ofOperationIDs ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let before = userCommands.count
        userCommands.removeAll { $0.operationID.map(ids.contains) ?? false }
        if userCommands.count != before { version += 1 }
    }

    func detailsEvicted(for operation: GitCommandRecord) -> Bool {
        guard let id = operation.operationID else { return false }
        return evictedOperationIDs.contains(id)
    }

    func clear() {
        reads = []; userCommands = []; evictedOperationIDs = []
        detailsCache = nil; commandsCache = [:]
        version += 1
    }

    /// Prepends and trims by count and retained bytes. Returns evicted
    /// records (oldest first) so callers can prune dependent rows.
    @discardableResult
    static func prepend(_ record: GitCommandRecord, to records: inout [GitCommandRecord], limit: Int, byteLimit: Int = .max) -> [GitCommandRecord] {
        records.insert(record, at: 0)
        var evicted: [GitCommandRecord] = []
        while records.count > limit || (records.count > 1 && records.reduce(0) { $0 + $1.retainedByteCount } > byteLimit) {
            evicted.append(records.removeLast())
        }
        return evicted
    }

    /// Whole-group eviction for user commands beyond the prepend trim:
    /// when the oldest records belong to an operation, remove that
    /// operation's children together and remember the eviction. The group
    /// currently receiving commands is trimmed record-by-record instead.
    private func evictUserCommandGroupsIfNeeded(protecting currentOperationID: UUID?) {
        while userCommands.count > Self.userLimit
                || (userCommands.count > 1 && userCommands.reduce(0) { $0 + $1.retainedByteCount } > Self.userByteLimit) {
            guard let oldest = userCommands.last else { return }
            guard let groupID = oldest.operationID, groupID != currentOperationID else {
                // Oldest is ungrouped or belongs to the active operation:
                // drop just it, but still mark its operation as evicted.
                if let groupID = oldest.operationID { markEvicted(groupID) }
                userCommands.removeLast()
                continue
            }
            markEvicted(groupID)
            userCommands.removeAll { $0.operationID == groupID }
        }
    }

    private func markEvicted(_ id: UUID) {
        if !evictedOperationIDs.contains(id) {
            evictedOperationIDs.append(id)
            if evictedOperationIDs.count > 512 { evictedOperationIDs.removeFirst(evictedOperationIDs.count - 512) }
        }
    }

    func details(including other: RepositoryCommandRecords?) -> [GitCommandRecord] {
        let key = "\(version)/\(other?.version ?? -1)"
        if let detailsCache, detailsCache.key == key { return detailsCache.value }
        let value = (reads + userCommands + (other?.reads ?? []) + (other?.userCommands ?? []))
            .filter(uniqueIDs())
            .sorted { $0.date > $1.date }
        detailsCache = (key, value)
        return value
    }

    func commands(for operation: GitCommandRecord, including other: RepositoryCommandRecords?) -> [GitCommandRecord] {
        guard operation.command.isEmpty, let id = operation.operationID else { return [] }
        let key = "\(version)/\(other?.version ?? -1)"
        if let cached = commandsCache[id], cached.key == key { return cached.value }
        let value = (userCommands + (other?.userCommands ?? []))
            .filter { $0.operationID == id && !$0.command.isEmpty }
            .filter(uniqueIDs())
            .sorted { $0.date < $1.date }
        commandsCache[id] = (key, value)
        return value
    }

    private func uniqueIDs() -> (GitCommandRecord) -> Bool {
        var seen = Set<UUID>()
        return { seen.insert($0.id).inserted }
    }

    /// Pure search filter for the log list.
    static func filter(_ records: [GitCommandRecord], query: String) -> [GitCommandRecord] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return records }
        return records.filter {
            $0.operation.lowercased().contains(needle)
                || $0.command.lowercased().contains(needle)
                || ($0.error?.lowercased().contains(needle) ?? false)
                || $0.output.lowercased().contains(needle)
        }
    }
}
