import Foundation
import GitCore

struct WorkspaceFileRow: Identifiable, Sendable {
    let path: String
    let file: GitFile?
    var id: String { path }
    var isIgnored: Bool { file == nil }
    let name: String
    let directory: String
    let statusKey: String
    init(path: String, file: GitFile?) {
        self.path = path; self.file = file
        // Use the same status parts as the badge, including its staged prefix.
        statusKey = file.map { WorkspaceFileStatus($0).keys.joined(separator: " ") } ?? "!"
        if path.hasSuffix("/") || path.contains("//") {
            name = (path as NSString).lastPathComponent
            directory = (path as NSString).deletingLastPathComponent
        } else if let slash = path.lastIndex(of: "/") {
            name = String(path[path.index(after: slash)...])
            directory = slash == path.startIndex ? "/" : String(path[..<slash])
        } else {
            name = path; directory = ""
        }
    }
    var worktreeKey: String { file?.worktreeStatus ?? " " }
    var indexKey: String { file?.indexStatus ?? " " }
}

struct WorkspaceFilePreparation: Equatable, Sendable {
    struct Sort: Equatable, Sendable {
        enum Column: Sendable { case path, name, directory, status, worktree, index }
        let column: Column
        let ascending: Bool
    }
    let repository: String?
    let files: [GitFile]
    let ignoredPaths: [String]
    let filter: String
    let filterCase: String
    let category: WorkspaceStatusFilter
    let showHidden: Bool
    let showIgnored: Bool
    let sort: [Sort]

    /// Buffer identity first: the snapshot, store and pane all share one
    /// files array on a switch, so cache lookups must not rescan thousands
    /// of elements on every layout pass to prove it.
    static func == (lhs: WorkspaceFilePreparation, rhs: WorkspaceFilePreparation) -> Bool {
        lhs.repository == rhs.repository
            && (sameArrayBuffer(lhs.files, rhs.files) || lhs.files == rhs.files)
            && (sameArrayBuffer(lhs.ignoredPaths, rhs.ignoredPaths) || lhs.ignoredPaths == rhs.ignoredPaths)
            && lhs.filter == rhs.filter && lhs.filterCase == rhs.filterCase
            && lhs.category == rhs.category && lhs.showHidden == rhs.showHidden
            && lhs.showIgnored == rhs.showIgnored && lhs.sort == rhs.sort
    }

    struct Result: Sendable {
        let rows: [WorkspaceFileRow]
        let paths: Set<String>
        let counts: [WorkspaceStatusFilter: Int]
    }
    func prepare() throws -> Result {
        // Single-pass local counters: the allCases/includes/dictionary
        // version allocated per file and dominated cold-switch preparation
        // of thousands of rows in debug builds. Semantics match
        // WorkspaceStatusFilter.includes exactly.
        var all = 0, modified = 0, added = 0, deleted = 0, conflict = 0, untracked = 0, renamed = 0, staged = 0
        var rows: [WorkspaceFileRow] = []
        rows.reserveCapacity(files.count)
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let unfiltered = query.isEmpty && showHidden
        func visible(_ path: String) -> Bool {
            (showHidden || !WorkspaceStatusFilter.isHiddenPath(path)) && (query.isEmpty || AuvGitPreferences.matches(path, query: query, caseMode: filterCase))
        }
        for (offset, file) in files.enumerated() {
            if offset % 256 == 0 { try Task.checkCancellation() }
            guard showHidden || !WorkspaceStatusFilter.isHiddenPath(file.path) else { continue }
            all += 1
            if file.isConflict {
                conflict += 1
            } else {
                let index = file.indexStatus, worktree = file.worktreeStatus
                if index == "M" || index == "T" || worktree == "M" || worktree == "T" { modified += 1 }
                if index == "D" || worktree == "D" { deleted += 1 }
                if index == "R" || worktree == "R" { renamed += 1 }
                if file.isUntracked {
                    untracked += 1
                } else if index == "A" || worktree == "A" {
                    added += 1
                }
                if file.isStaged { staged += 1 }
            }
            if (category == .all || category.includes(file)), unfiltered || visible(file.path) {
                rows.append(WorkspaceFileRow(path: file.path, file: file))
            }
        }
        var counts: [WorkspaceStatusFilter: Int] = [:]
        for (item, count) in [(WorkspaceStatusFilter.all, all), (.modified, modified), (.added, added),
                              (.deleted, deleted), (.conflict, conflict), (.untracked, untracked),
                              (.renamed, renamed), (.staged, staged)] where count > 0 {
            counts[item] = count
        }
        if showIgnored, category == .all {
            let existing = Set(files.map(\.path))
            for (offset, path) in ignoredPaths.enumerated() {
                if offset % 256 == 0 { try Task.checkCancellation() }
                if !existing.contains(path), visible(path) { rows.append(WorkspaceFileRow(path: path, file: nil)) }
            }
        }
        func value(_ row: WorkspaceFileRow, _ column: Sort.Column) -> String {
            switch column {
            case .path: return row.path
            case .name: return row.name
            case .directory: return row.directory
            case .status: return row.statusKey
            case .worktree: return row.worktreeKey
            case .index: return row.indexKey
            }
        }
        func precedes(_ lhs: WorkspaceFileRow, _ rhs: WorkspaceFileRow) -> Bool {
            for order in sort {
                let comparison: ComparisonResult
                switch order.column {
                case .path, .name, .directory: comparison = value(lhs, order.column).localizedStandardCompare(value(rhs, order.column))
                case .status, .worktree, .index: comparison = value(lhs, order.column).compare(value(rhs, order.column))
                }
                if comparison != .orderedSame { return order.ascending ? comparison == .orderedAscending : comparison == .orderedDescending }
            }
            return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
        // Git status already arrives in path order, so the default sort is
        // usually a no-op: an O(n) adjacent check avoids an O(n log n)
        // localized-compare sort of thousands of rows on a cold switch.
        let alreadyOrdered = zip(rows, rows.dropFirst()).allSatisfy { !precedes($1, $0) }
        if !alreadyOrdered { rows.sort(by: precedes) }
        try Task.checkCancellation()
        return Result(rows: rows, paths: Set(rows.map(\.path)), counts: counts)
    }
}

final class WorkspaceFilePreparationCache: @unchecked Sendable {
    static let shared = WorkspaceFilePreparationCache()
    private let condition = NSCondition()
    private var entries: [(WorkspaceFilePreparation, WorkspaceFilePreparation.Result)] = []
    private var inFlight: [(WorkspaceFilePreparation, UUID)] = []
    func cached(_ request: WorkspaceFilePreparation) -> WorkspaceFilePreparation.Result? {
        condition.lock()
        defer { condition.unlock() }
        guard let index = entries.firstIndex(where: { $0.0 == request }) else { return nil }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry.1
    }
    func prepare(_ request: WorkspaceFilePreparation) throws -> WorkspaceFilePreparation.Result {
        try Task.checkCancellation()
        // Coalesce duplicate preparations: a cold switch starts one from
        // the snapshot loader and another from the files pane, and running
        // both only contends for CPU. Waiters pick up the cached result,
        // or take over if the leader was cancelled or failed.
        let token = UUID()
        while true {
            if let result = cached(request) { return result }
            condition.lock()
            if inFlight.contains(where: { $0.0 == request }) {
                _ = condition.wait(until: Date().addingTimeInterval(0.005))
                condition.unlock()
                try Task.checkCancellation()
                continue
            }
            inFlight.append((request, token))
            condition.unlock()
            break
        }
        defer {
            condition.lock()
            inFlight.removeAll { $0.1 == token }
            condition.broadcast()
            condition.unlock()
        }
        let result = try request.prepare()
        condition.lock()
        // Keep a few visited repositories without retaining unbounded large status snapshots.
        if request.files.count + request.ignoredPaths.count + result.rows.count <= 50_000 {
            entries.removeAll { $0.0.repository == request.repository }
            entries.append((request, result))
            while entries.count > 32 || entries.reduce(0, { $0 + $1.0.files.count + $1.0.ignoredPaths.count + $1.1.rows.count }) > 50_000 { entries.removeFirst() }
        }
        condition.unlock()
        return result
    }
}
