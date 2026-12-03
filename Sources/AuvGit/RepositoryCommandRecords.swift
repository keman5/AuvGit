import Combine
import Foundation
import GitCore

/// Routine command completions update the log without invalidating the workspace.
@MainActor
final class RepositoryCommandRecords: ObservableObject {
    private static let routineLimit = 300
    static let userLimit = 1000

    @Published private(set) var reads: [GitCommandRecord] = []
    @Published private(set) var userCommands: [GitCommandRecord] = []

    func record(_ command: GitCommandRecord) {
        if command.userInitiated {
            Self.prepend(command, to: &userCommands, limit: Self.userLimit)
        } else {
            Self.prepend(command, to: &reads, limit: Self.routineLimit)
        }
    }

    func recordApplicationFailure(directory: URL?, message: String) {
        guard !reads.prefix(3).contains(where: { $0.error == message }) else { return }
        record(GitCommandLog.applicationFailure(directory: directory, message: message))
    }

    static func prepend(_ record: GitCommandRecord, to records: inout [GitCommandRecord], limit: Int) {
        records.insert(record, at: 0)
        if records.count > limit { records.removeLast(records.count - limit) }
    }

    func details(including other: RepositoryCommandRecords?) -> [GitCommandRecord] {
        (reads + userCommands + (other?.reads ?? []) + (other?.userCommands ?? []))
            .filter(uniqueIDs())
            .sorted { $0.date > $1.date }
    }

    func commands(for operation: GitCommandRecord, including other: RepositoryCommandRecords?) -> [GitCommandRecord] {
        guard operation.command.isEmpty, let id = operation.operationID else { return [] }
        return (userCommands + (other?.userCommands ?? []))
            .filter { $0.operationID == id }
            .filter(uniqueIDs())
            .sorted { $0.date < $1.date }
    }

    private func uniqueIDs() -> (GitCommandRecord) -> Bool {
        var seen = Set<UUID>()
        return { seen.insert($0.id).inserted }
    }
}
