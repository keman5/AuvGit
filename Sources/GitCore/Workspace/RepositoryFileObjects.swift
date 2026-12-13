import Foundation

enum RepositoryIndexStage: Int, Sendable {
    case index = 0, base, ours, theirs
}

struct RepositoryFileObject: Hashable, Sendable {
    let mode: String
    let oid: String

    var isRegularFile: Bool { mode == "100644" || mode == "100755" }

    static func treeEntries(_ listing: Data) -> [(path: String, object: Self)] {
        records(in: listing).map { path, fields in
            (path, Self(mode: String(fields[0]), oid: String(fields[2])))
        }
    }

    static func indexEntries(_ listing: Data, path: String) -> [RepositoryIndexStage: Self] {
        var entries: [RepositoryIndexStage: Self] = [:]
        for (name, fields) in records(in: listing) where name.utf8.elementsEqual(path.utf8) {
            guard let number = Int(fields[2]), let stage = RepositoryIndexStage(rawValue: number) else { continue }
            entries[stage] = Self(mode: String(fields[0]), oid: String(fields[1]))
        }
        return entries
    }

    private static func records(in listing: Data) -> [(String, [Substring])] {
        listing.split(separator: 0).compactMap { record in
            guard let tab = record.firstIndex(of: 9) else { return nil }
            let fields = String(decoding: record[..<tab], as: UTF8.self).split(separator: " ")
            guard fields.count == 3 else { return nil }
            let path = String(decoding: record[record.index(after: tab)...], as: UTF8.self)
            return (path, fields)
        }
    }
}

struct RepositoryComparisonSources: Sendable {
    let head: RepositoryFileObject?
    let index: [RepositoryIndexStage: RepositoryFileObject]
    let status: GitFile?
}

extension WorkspaceService {
    func comparisonSources(path: String) async throws -> RepositoryComparisonSources {
        async let head = headFileObject(path: path)
        async let index = indexFileObjects(path: path)
        let (object, status) = try await head
        return try await RepositoryComparisonSources(head: object, index: index, status: status)
    }

    func headFileObject(path: String) async throws -> (object: RepositoryFileObject?, status: GitFile?) {
        async let headRead = GitProcess.run(at: url, arguments: ["rev-parse", "--verify", "HEAD"], allowedCodes: [0, 128])
        let status = try await status().first { $0.path.utf8.elementsEqual(path.utf8) }
        let head = try await headRead
        let commit = head.code == 0 ? head.text.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let object = try await treeFileObject(commit: commit, path: status?.originalPath ?? path)
        return (object, status)
    }

    func treeFileObject(commit: String?, path: String) async throws -> RepositoryFileObject? {
        guard let commit else { return nil }
        let tree = try await GitProcess.run(at: url, arguments: ["ls-tree", "-z", commit, "--", path])
        return RepositoryFileObject.treeEntries(tree.data).first { $0.path.utf8.elementsEqual(path.utf8) }?.object
    }

    func indexFileObjects(path: String) async throws -> [RepositoryIndexStage: RepositoryFileObject] {
        let listing = try await GitProcess.run(at: url, arguments: ["ls-files", "--stage", "-z", "--", path])
        return RepositoryFileObject.indexEntries(listing.data, path: path)
    }
}
