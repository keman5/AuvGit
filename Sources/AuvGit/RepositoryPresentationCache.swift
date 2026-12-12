import Foundation
import CryptoKit
import GitCore

// Display-only persisted state; validate the repository and refresh before enabling mutations.
struct RepositoryPresentationSnapshot: Codable, Sendable {
    var files: [GitFile] = []
    var branches: [GitBranch] = []
    var remoteNames: [String]? = nil
    var branch = ""
    var stashes: [GitStash] = []
    var commits: [GitCommit] = []
    var commitFiles: [GitCommitFile] = []
    var tree: [WorkspaceFileNode]? = nil
    var loadedCount = 0
    var hasMore = false
    var observedState: RepositoryChangeState? = nil
    var historyState: String? = nil
    var mainHistoryHead: String? = nil
    var historyScope: [String]? = nil
    var localUnpushedCommitHashes: Set<String>? = nil
    var diffText = ""
    var diffIdentity: String? = nil
    var diffFilename: String? = nil
    var diffLeft: String? = nil
    var diffRight: String? = nil
    var diffTitle = ""
    var diffArguments: [String] = []
    var workspaceStatusFailure: String? = nil
    var graphHeadCommitID: String? = nil
}

final class RepositoryPresentationCache: @unchecked Sendable {
    static let shared = RepositoryPresentationCache()
    private let directory: URL
    private let maximumEntries: Int
    private let maximumBytes: Int
    // Register saves and removals in call order. Encoding and decoding run off the queue.
    private let mutations = DispatchQueue(label: "AuvGit.RepositoryPresentationCache")
    private var pendingSaves: [String: UUID] = [:]
    var hasPendingSaves: Bool {
        get async {
            await withCheckedContinuation { continuation in
                mutations.async { continuation.resume(returning: !self.pendingSaves.isEmpty) }
            }
        }
    }
    private struct Entry: Codable, Sendable {
        let version: Int
        let repository: String
        let snapshot: RepositoryPresentationSnapshot
    }
    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AuvGit/RepositoryPresentation", isDirectory: true), maximumEntries: Int = 32, maximumBytes: Int = 128 * 1024 * 1024) {
        self.directory = directory
        self.maximumEntries = maximumEntries
        self.maximumBytes = maximumBytes
    }
    private func file(for repository: URL) -> URL {
        let hash = SHA256.hash(data: Data(repository.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hash + ".json")
    }
    func load(repository: URL) async -> RepositoryPresentationSnapshot? {
        let file = file(for: repository), byteLimit = maximumBytes
        // A read requested after removal observes the deletion. Encoding never holds up reads.
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            mutations.async { ready.resume() }
        }
        return await Task.detached(priority: .userInitiated) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let size = attributes[.size] as? Int, size <= byteLimit,
                  let data = try? Data(contentsOf: file),
                  let entry = try? JSONDecoder().decode(Entry.self, from: data), (1...3).contains(entry.version),
                  entry.repository == repository.standardizedFileURL.path else { return nil }
            // LRU touch, throttled: eviction order only needs hour-level
            // recency, and a filesystem write on every load is waste.
            if let modified = attributes[.modificationDate] as? Date, Date().timeIntervalSince(modified) > 3600 {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            }
            var snapshot = entry.snapshot
            if entry.version == 1 { snapshot.localUnpushedCommitHashes = nil }
            if entry.version < 3 { snapshot.historyState = nil }
            snapshot.files = GitFile.mergingWorktreeStatuses(snapshot.files)
            return snapshot
        }.value
    }
    @discardableResult
    func save(_ snapshot: RepositoryPresentationSnapshot, for repository: URL) -> Task<Void, Error> {
        submit { completion in
            let file = self.file(for: repository), version = UUID()
            self.pendingSaves[file.path] = version
            let entry = Entry(version: 3, repository: repository.standardizedFileURL.path, snapshot: snapshot)
            Task.detached(priority: .utility) {
                let encoded = Result { try JSONEncoder().encode(entry) }
                self.mutations.async {
                    guard self.pendingSaves[file.path] == version else { completion.finish(); return }
                    self.pendingSaves.removeValue(forKey: file.path)
                    do {
                        try self.write(encoded.get(), to: file)
                        completion.finish()
                    } catch { completion.finish(throwing: error) }
                }
            }
        }
    }

    @discardableResult
    func remove(repository: URL) -> Task<Void, Error> {
        submit { completion in
            let file = self.file(for: repository)
            self.pendingSaves.removeValue(forKey: file.path)
            do {
                try self.removeFile(file)
                completion.finish()
            } catch { completion.finish(throwing: error) }
        }
    }

    private func submit(_ mutation: @escaping @Sendable (AsyncThrowingStream<Never, Error>.Continuation) -> Void) -> Task<Void, Error> {
        let (completion, continuation) = AsyncThrowingStream<Never, Error>.makeStream()
        mutations.async { mutation(continuation) }
        return Task { for try await _ in completion {} }
    }

    private func write(_ data: Data, to file: URL) throws {
        guard maximumEntries > 0, data.count <= maximumBytes else {
            try removeFile(file)
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
            .filter { $0.pathExtension == "json" }
            .map { file in (file, try file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])) }
            .sorted { ($0.1.contentModificationDate ?? .distantPast) < ($1.1.contentModificationDate ?? .distantPast) }
        var count = files.count, bytes = files.reduce(0) { $0 + ($1.1.fileSize ?? 0) }
        for (old, values) in files where count > maximumEntries || bytes > maximumBytes {
            try FileManager.default.removeItem(at: old)
            count -= 1; bytes -= values.fileSize ?? 0
        }
    }
    private func removeFile(_ file: URL) throws {
        do { try FileManager.default.removeItem(at: file) }
        catch {
            let error = error as NSError
            if error.domain != NSCocoaErrorDomain || ![NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) { throw error }
        }
    }
}
