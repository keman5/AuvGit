import Foundation
import CryptoKit
import Darwin

public struct TrashedRepositoryFile: Sendable, Codable {
    public let originalPath: String
    public let trashURL: URL
    let repositoryURL: URL
}
public struct WorkspaceFileNode: Identifiable, Sendable, Codable {
    public let path: String
    public var id: String { path }
    public let isDirectory: Bool
    public let children: [WorkspaceFileNode]
    public init(path: String, isDirectory: Bool, children: [WorkspaceFileNode]) {
        self.path = path; self.isDirectory = isDirectory; self.children = children
    }
}

/// Captures extended attributes so an atomic rewrite does not silently drop
/// them together with the replaced inode.
enum FileAttributePreservation {
    static func extendedAttributes(of file: URL) -> [(String, Data)] {
        let size = listxattr(file.path, nil, 0, 0)
        guard size > 0 else { return [] }
        var names = [CChar](repeating: 0, count: size)
        guard listxattr(file.path, &names, size, 0) > 0 else { return [] }
        return names.split(separator: 0).compactMap { rawName in
            let name = String(decoding: rawName.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let length = getxattr(file.path, name, nil, 0, 0, 0)
            guard length >= 0 else { return nil }
            var value = [UInt8](repeating: 0, count: length)
            guard getxattr(file.path, name, &value, length, 0, 0) == length else { return nil }
            return (name, Data(value))
        }
    }

    static func restoreExtendedAttributes(_ attributes: [(String, Data)], to file: URL) {
        for (name, value) in attributes {
            value.withUnsafeBytes { bytes in
                _ = setxattr(file.path, name, bytes.baseAddress, value.count, 0, 0)
            }
        }
    }

    /// Atomic write that keeps the previous file's POSIX permissions and
    /// extended attributes instead of resetting them to defaults.
    static func writePreservingAttributes(_ data: Data, to file: URL) throws {
        let existing = try? FileManager.default.attributesOfItem(atPath: file.path)
        let extended = existing == nil ? [] : extendedAttributes(of: file)
        try data.write(to: file, options: .atomic)
        if let permissions = existing?[.posixPermissions] {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: file.path)
        }
        restoreExtendedAttributes(extended, to: file)
    }
}

extension WorkspaceService {
    private nonisolated func managedURL(_ path: String, allowMissing: Bool = false, allowLeafSymlink: Bool = false) throws -> URL {
        let parts = try RepositoryFilePath.components(path)
        var file = url
        for (index, part) in parts.enumerated() {
            file.appendPathComponent(part)
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
                let isLeaf = index == parts.count - 1
                guard attrs[.type] as? FileAttributeType != .typeSymbolicLink || (isLeaf && allowLeafSymlink) else {
                    throw GitError("Symbolic links cannot be managed by this operation.")
                }
            } catch {
                let failure = error as NSError
                if allowMissing && index == parts.count - 1 && failure.domain == NSCocoaErrorDomain && (failure.code == NSFileNoSuchFileError || failure.code == NSFileReadNoSuchFileError) { break }
                throw error
            }
        }
        // Re-check the resolved parent immediately before the caller acts, so
        // a parent swapped for a symlink out of the repository after the
        // component walk is still rejected (narrows the TOCTOU window).
        let parent = file.deletingLastPathComponent()
        if (try? FileManager.default.attributesOfItem(atPath: parent.path)) != nil {
            let resolvedParent = parent.resolvingSymlinksInPath().path
            let resolvedRoot = url.resolvingSymlinksInPath().path
            guard resolvedParent == resolvedRoot || resolvedParent.hasPrefix(resolvedRoot + "/") else {
                throw GitError("Path is outside repository")
            }
        }
        return file
    }

    /// Creates missing parent directories for a repository-relative path,
    /// refusing to traverse a symlink or a non-directory component.
    private nonisolated func ensureParentDirectory(for parts: [String]) throws {
        var directory = url
        for part in parts.dropLast() {
            directory.appendPathComponent(part)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: directory.path) {
                guard attrs[.type] as? FileAttributeType == .typeDirectory else {
                    throw GitError("A parent of the destination is not a directory: " + part)
                }
            } else {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            }
        }
    }

    private nonisolated func sameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let left = try? lhs.resourceValues(forKeys: keys).fileResourceIdentifier,
              let right = try? rhs.resourceValues(forKeys: keys).fileResourceIdentifier else { return false }
        return left.isEqual(right)
    }

    public nonisolated func renameWorkspaceFile(path: String, destination: String) throws {
        let source = try managedURL(path, allowLeafSymlink: true)
        guard path != destination else { return }
        let destinationParts = try RepositoryFilePath.components(destination)
        try ensureParentDirectory(for: destinationParts)
        let target = try managedURL(destination, allowMissing: true, allowLeafSymlink: true)
        if (try? FileManager.default.attributesOfItem(atPath: target.path)) != nil {
            // A case-only rename on a case-insensitive volume resolves to the
            // same file; route it through a temporary name instead of
            // refusing it as an overwrite.
            guard sameFile(source, target) else { throw GitError("The destination already exists.") }
            let temporary = target.deletingLastPathComponent()
                .appendingPathComponent(".auvgit-rename-" + UUID().uuidString)
            try FileManager.default.moveItem(at: source, to: temporary)
            do { try FileManager.default.moveItem(at: temporary, to: target) }
            catch {
                try? FileManager.default.moveItem(at: temporary, to: source)
                throw error
            }
            return
        }
        try FileManager.default.moveItem(at: source, to: target)
    }

    /// Permanent deletion of a directory is recursive and also removes
    /// ignored/untracked contents, so it requires an explicit opt-in from a
    /// confirmation that named the directory.
    public nonisolated func permanentlyDeleteWorkspaceFile(path: String, allowDirectory: Bool = false) throws {
        let file = try managedURL(path, allowLeafSymlink: true)
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        if attrs[.type] as? FileAttributeType == .typeDirectory, !allowDirectory {
            throw GitError("Refusing to permanently delete a directory without explicit confirmation: " + path)
        }
        try FileManager.default.removeItem(at: file)
    }

    /// Splits delete targets into files and directories so a confirmation can
    /// name directories (whose deletion is recursive) explicitly.
    public nonisolated func workspaceDeleteTargets(paths: [String]) throws -> (files: [String], directories: [String]) {
        var files: [String] = [], directories: [String] = []
        for path in paths.sorted() {
            let file = try managedURL(path, allowLeafSymlink: true)
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            if attrs[.type] as? FileAttributeType == .typeDirectory { directories.append(path) }
            else { files.append(path) }
        }
        return (files, directories)
    }

    /// Content/state fingerprint of confirmation targets. Recorded when a
    /// destructive confirmation is shown and rechecked before acting, so an
    /// external edit made while the dialog was open is not silently swept
    /// into the confirmed discard/delete.
    public nonisolated func workspaceTargetFingerprint(paths: [String]) throws -> String {
        var hasher = SHA256()
        func update(_ value: String) { hasher.update(data: Data((value + "\0").utf8)) }
        func describe(_ file: URL, label: String) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path) else {
                update(label + ":missing"); return
            }
            let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970.bitPattern
            update("\(label):\(String(describing: attrs[.type])):\(String(describing: attrs[.size])):\(modified.map(String.init) ?? "-"):\(String(describing: attrs[.systemFileNumber]))")
            guard attrs[.type] as? FileAttributeType == .typeDirectory,
                  let enumerator = FileManager.default.enumerator(at: file,
                      includingPropertiesForKeys: [.isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
                      options: []) else { return }
            for case let child as URL in enumerator {
                let values = try? child.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
                if values?.isSymbolicLink == true { enumerator.skipDescendants() }
                let relative = String(child.path.dropFirst(file.path.count))
                let childModified = values?.contentModificationDate?.timeIntervalSince1970.bitPattern
                update("\(label)\(relative):\(values?.fileSize ?? -1):\(childModified.map(String.init) ?? "-")")
            }
        }
        for path in Set(paths).sorted() {
            _ = try RepositoryFilePath.components(path)
            describe(url.appendingPathComponent(path), label: path)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public nonisolated func verifyWorkspaceTargets(paths: [String], fingerprint: String?) throws {
        guard let fingerprint else { return }
        guard try workspaceTargetFingerprint(paths: paths) == fingerprint else {
            throw GitError("The selected files changed since this was confirmed. Review them and try again.")
        }
    }

    public func discardWorkspace(paths: [String], expectedFingerprint: String? = nil) async throws {
        guard !paths.isEmpty else { return }
        try verifyWorkspaceTargets(paths: paths, fingerprint: expectedFingerprint)
        let entries = Dictionary(try await status().map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var ordinary: [String] = []
        var conflicts: [String] = []
        var untracked: [String] = []
        var symlinks: [String] = []
        // Preflight every target before mutating anything.
        for path in Set(paths).sorted() {
            guard let file = entries[path], file.isUnstaged || file.isConflict else { throw GitError("Cannot discard this worktree path: " + path) }
            if file.isUntracked {
                let leaf = try managedURL(path, allowLeafSymlink: true)
                let attributes = try FileManager.default.attributesOfItem(atPath: leaf.path)
                switch attributes[.type] as? FileAttributeType {
                case .typeRegular: untracked.append(path)
                case .typeSymbolicLink: symlinks.append(path)
                default: throw GitError("Only regular untracked files and symbolic links can be discarded.")
                }
            } else if file.isConflict { conflicts.append(path) }
            else { ordinary.append(path) }
        }
        var completed: [String] = []
        var failures: [(String, Error)] = []
        // Ordinary tracked files are independent of conflict handling: during
        // an active merge/rebase the conflict group is rejected, but the
        // ordinary group (and untracked files) still discard.
        if !ordinary.isEmpty {
            do { try await discardWorktree(paths: ordinary); completed += ordinary }
            catch { failures += ordinary.map { ($0, error) } }
        }
        if !conflicts.isEmpty {
            do { try await discardWorktree(paths: conflicts, includeConflicts: true); completed += conflicts }
            catch { failures += conflicts.map { ($0, error) } }
        }
        // Untracked files have no index/HEAD copy to restore from, so they go
        // to the Trash instead of being permanently deleted.
        for path in untracked {
            do { _ = try trashWorkspaceFile(path: path); completed.append(path) }
            catch { failures.append((path, error)) }
        }
        for path in symlinks {
            do {
                let leaf = try managedURL(path, allowLeafSymlink: true)
                let attributes = try FileManager.default.attributesOfItem(atPath: leaf.path)
                guard attributes[.type] as? FileAttributeType == .typeSymbolicLink else {
                    throw GitError("Cannot discard this worktree path: " + path)
                }
                try FileManager.default.removeItem(at: leaf)
                completed.append(path)
            } catch { failures.append((path, error)) }
        }
        guard failures.isEmpty else {
            func list(_ values: [String]) -> String {
                values.count > 10 ? values.prefix(10).joined(separator: ", ") + ", …" : values.joined(separator: ", ")
            }
            let failed = failures.map { "\($0.0) (\($0.1.localizedDescription))" }
            throw GitError("Discard partially completed. Completed \(completed.count): \(list(completed)). Failed \(failures.count): \(list(failed))")
        }
    }
    public nonisolated func trashWorkspaceFile(path: String) throws -> TrashedRepositoryFile {
        let file = try managedURL(path, allowLeafSymlink: true)
        var result: NSURL?
        try FileManager.default.trashItem(at: file, resultingItemURL: &result)
        guard let result else { throw GitError("The system did not return the trash location.") }
        return TrashedRepositoryFile(originalPath: path, trashURL: result as URL, repositoryURL: url)
    }
    public nonisolated func restoreWorkspaceFile(_ item: TrashedRepositoryFile) throws {
        guard item.repositoryURL.standardizedFileURL == url.standardizedFileURL else { throw GitError("This trash item belongs to a different repository.") }
        let parts = try RepositoryFilePath.components(item.originalPath)
        try ensureParentDirectory(for: parts)
        let target = try managedURL(item.originalPath, allowMissing: true, allowLeafSymlink: true)
        guard (try? FileManager.default.attributesOfItem(atPath: target.path)) == nil else { throw GitError("The destination already exists.") }
        try FileManager.default.moveItem(at: item.trashURL, to: target)
    }
    public func ignoredWorkspacePaths() async throws -> [String] {
        let output = try await GitProcess.run(at: url, arguments: ["ls-files", "--others", "--ignored", "--exclude-standard", "-z"])
        return output.data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.sorted()
    }
    public func workspaceTree() async throws -> [WorkspaceFileNode] {
        let output = try await GitProcess.run(at: url, arguments: ["ls-files", "--cached", "--others", "--exclude-standard", "-z"])
        let paths = Set(output.data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
        return Self.workspaceTree(paths: paths)
    }
    static func workspaceTree(paths: Set<String>) -> [WorkspaceFileNode] {
        var children: [String: Set<String>] = [:]
        var directories: Set<String> = []
        for path in paths {
            let components = path.split(separator: "/")
            var prefix = ""
            for (index, component) in components.enumerated() {
                let name = String(component)
                children[prefix, default: []].insert(name)
                prefix = prefix.isEmpty ? name : prefix + "/" + name
                if index < components.count - 1 { directories.insert(prefix) }
            }
        }
        func nodes(prefix: String) -> [WorkspaceFileNode] {
            (children[prefix] ?? []).sorted().map { name in
                let path = prefix.isEmpty ? name : prefix + "/" + name
                let directory = directories.contains(path)
                return WorkspaceFileNode(path: path, isDirectory: directory, children: directory ? nodes(prefix: path) : [])
            }
        }
        return nodes(prefix: "")
    }
    public nonisolated func ignoreWorkspacePath(_ path: String, directory: Bool) throws {
        try ignoreWorkspacePaths([path], directory: directory)
    }
    /// Validates the whole batch and writes .gitignore once, so a bad target
    /// cannot leave a partially updated ignore file behind.
    public nonisolated func ignoreWorkspacePaths(_ paths: [String], directory: Bool = false) throws {
        guard !paths.isEmpty else { return }
        for path in paths {
            _ = try managedURL(path, allowLeafSymlink: true)
            guard !path.contains("\n"), !path.contains("\r") else { throw GitError("Paths containing newlines cannot be represented in .gitignore.") }
        }
        let file = try managedURL(".gitignore", allowMissing: true)
        let existing = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : Data()
        guard var text = String(data: existing, encoding: .utf8) else { throw GitError("The .gitignore file must use UTF-8.") }
        var lines = Set(text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
        var additions: [String] = []
        for path in paths {
            // Root anchoring and escaping make wildcard characters literal, including trailing spaces.
            var pattern = "/"
            for character in path {
                if "\\*?[]#! ".contains(character) { pattern.append("\\") }
                pattern.append(character)
            }
            if directory { pattern += "/" }
            if lines.insert(pattern).inserted { additions.append(pattern) }
        }
        guard !additions.isEmpty else { return }
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        text += additions.joined(separator: "\n") + "\n"
        try FileAttributePreservation.writePreservingAttributes(Data(text.utf8), to: file)
    }
    public nonisolated func saveGitignore(text: String, expected: Data?) throws {
        let file = try managedURL(".gitignore", allowMissing: true)
        let current = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
        guard current == expected else { throw GitError("The .gitignore file changed. Reload before saving.") }
        guard !text.contains("\0") else { throw GitError("The .gitignore file must use UTF-8.") }
        guard Data(text.utf8) != (current ?? Data()) else { return }
        try FileAttributePreservation.writePreservingAttributes(Data(text.utf8), to: file)
    }
}
