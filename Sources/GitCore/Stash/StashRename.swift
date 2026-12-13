import Foundation
import Darwin

extension StashService {
    func renameStash(reference: String, message: String) async throws -> String {
        try await renameStash(reference: reference, expectedHash: nil, message: message)
    }
    func renameStash(_ selected: GitStash, message: String) async throws -> String {
        try await renameStash(reference: selected.ref, expectedHash: selected.hash, message: message)
    }
    private func renameStash(reference: String, expectedHash: String?, message: String) async throws -> String {
        guard !message.isEmpty, !message.contains("\0"), !message.contains("\n"), !message.contains("\r"), reference.hasPrefix("stash@{"), reference.hasSuffix("}"), let index = Int(reference.dropFirst(7).dropLast()), index >= 0 else { throw GitError("Invalid stash reference or message") }
        let refPath = try await workflowRead(["rev-parse", "--git-path", "refs/stash"]).trimmingCharacters(in: .newlines)
        let logPath = try await workflowRead(["rev-parse", "--git-path", "logs/refs/stash"]).trimmingCharacters(in: .newlines)
        func resolved(_ path: String) -> URL { path.hasPrefix("/") ? URL(fileURLWithPath: path) : url.appendingPathComponent(path) }
        let lock = resolved(refPath + ".lock")
        let descriptor = Darwin.open(lock.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw GitError("Stash reference is locked by another Git operation") }
        defer { Darwin.close(descriptor); try? FileManager.default.removeItem(at: lock) }
        let log = resolved(logPath)
        // Atomic replacement would silently replace a symlinked reflog with a
        // regular file (and drop ACLs/xattrs); refuse instead of writing through.
        var logStat = stat()
        guard lstat(log.path, &logStat) == 0 else { throw GitError("Stash reflog is missing") }
        guard (logStat.st_mode & S_IFMT) != S_IFLNK else {
            throw GitError("Stash reflog is a symbolic link; renaming is not supported for this repository layout.")
        }
        let data = try Data(contentsOf: log)
        guard let text = String(data: data, encoding: .utf8) else { throw GitError("Stash reflog is not UTF-8") }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let changed = "Stash selection changed. Refresh and select the stashes again."
        guard index < lines.count else { throw GitError(expectedHash == nil ? "Unknown stash reference" : changed) }
        let position = lines.count - 1 - index
        guard let tab = lines[position].firstIndex(of: "\t") else { throw GitError("Invalid stash reflog") }
        if let expectedHash {
            let fields = lines[position][..<tab].split(separator: " ", maxSplits: 2)
            guard fields.count == 3, fields[1] == expectedHash else { throw GitError(changed) }
        }
        guard String(lines[position][lines[position].index(after: tab)...]) != message else { return "" }
        lines[position] = String(lines[position][...tab]) + message
        // Only a reflog message changes: OIDs, order, identity and timestamps stay intact.
        // Holding refs/stash.lock prevents Git reference writers during atomic replacement.
        guard try Data(contentsOf: log) == data else { throw GitError("Stash reflog changed while renaming; retry") }
        let permissions = try FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions]
        let replacement = Data((lines.joined(separator: "\n") + "\n").utf8)
        try replacement.write(to: log, options: .atomic)
        if let permissions { try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: log.path) }
        // A writer that does not hold refs/stash.lock (for example reflog
        // expiry) can still race the replacement; surface that instead of
        // silently resurrecting or dropping entries.
        guard try Data(contentsOf: log) == replacement else {
            throw GitError("Stash reflog changed while renaming; refresh and verify the stash list.")
        }
        return "Renamed " + reference
    }
}
