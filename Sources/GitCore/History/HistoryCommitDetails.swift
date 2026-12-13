import Foundation

extension HistoryService {
    public func commitFiles(hash: String) async throws -> [GitCommitFile] {
        let revision = try await validatedCommit(hash)
        let tokens = fields(try await run(["show", "--format=", "--root", "--first-parent", "--name-status", "-M", "-z", revision, "--"]).data)
        var result: [GitCommitFile] = [], i = 0, seen = Set<String>()
        while i + 1 < tokens.count {
            let status = tokens[i]; i += 1
            guard !status.isEmpty else { continue }
            let first = tokens[i]; i += 1
            let rename = status.hasPrefix("R") || status.hasPrefix("C")
            let path: String
            if rename && i < tokens.count { path = tokens[i]; i += 1 } else { path = first }
            if seen.insert(path).inserted { result.append(GitCommitFile(path: path, status: status, originalPath: rename ? first : nil)) }
        }
        return result
    }
    public func commitLineStats(hash: String) async throws -> GitCommitLineStats {
        let revision = try await validatedCommit(hash)
        let records = fields(try await run(["show", "--format=", "--root", "--first-parent", "--numstat", "--no-ext-diff", "--no-textconv", "-M", "-z", revision, "--"]).data)
        var additions = 0, deletions = 0, index = 0
        while index < records.count {
            let record = records[index]; index += 1
            if record.isEmpty { continue }
            let fields = record.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 3, fields[0] == "-" || Int(fields[0]) != nil,
                  fields[1] == "-" || Int(fields[1]) != nil else { continue }
            additions += Int(fields[0]) ?? 0
            deletions += Int(fields[1]) ?? 0
            // A rename record has an empty path field; the old and new paths
            // follow as their own records and must not be counted as stats
            // even when a path itself looks like "1\t2\tname".
            if fields.count == 3, fields[2].isEmpty { index += 2 }
        }
        return GitCommitLineStats(additions: additions, deletions: deletions)
    }
}
