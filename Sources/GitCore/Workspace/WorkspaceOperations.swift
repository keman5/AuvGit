import Foundation

extension WorkspaceService {
    public func status(paths: [String]? = nil) async throws -> [GitFile] {
        if let paths, paths.isEmpty { return [] }
        let args = ["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all"] + (paths.map { ["--"] + $0 } ?? [])
        let result = GitFile.parseStatus(try await run(args).data)
        if let paths, result.contains(where: { $0.indexStatus == "A" || $0.indexStatus == "D" }) {
            // Restricting porcelain to one end of a rename disguises R as A/D.
            // Discover crossing pairs from HEAD/index, then include both ends in
            // the scoped status. Unrelated working-tree files remain unread.
            let records = fields(try await run(["diff", "--cached", "--name-status", "-M", "--diff-filter=R", "-z"]).data)
            var expanded = Set(paths), index = 0
            while index + 2 < records.count {
                let old = records[index + 1], new = records[index + 2]
                if paths.contains(where: { old == $0 || new == $0 || old.hasPrefix($0 + "/") || new.hasPrefix($0 + "/") }) {
                    expanded.insert(old); expanded.insert(new)
                }
                index += 3
            }
            if expanded != Set(paths) { return try await status(paths: expanded.sorted()) }
        }
        return result
    }

    public func stage(paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        let entries = try await status(paths: paths)
        guard !entries.contains(where: \.isConflict) else {
            throw GitError("Resolve unmerged conflicts before staging.")
        }
        let originals = entries.compactMap(\.originalPath)
        let renameOrigins = Set(entries.compactMap(\.originalPath))
        let tracked = Set(fields(try await run(["ls-files", "-z", "--"] + Array(Set(paths + originals)).sorted()).data))
        let targets = Set(paths + originals).filter { path in
            // Once a rename is staged, its old path is absent from both disk and index.
            !renameOrigins.contains(path) || tracked.contains(path) || (try? FileManager.default.attributesOfItem(atPath: url.appendingPathComponent(path).path)) != nil
        }.sorted()
        var parentTypes: [String: FileAttributeType] = [:]
        let obstructed = Set(targets.filter { path in
            var parent = URL(fileURLWithPath: path, relativeTo: url).deletingLastPathComponent()
            while parent.path.hasPrefix(url.path + "/") {
                let type = parentTypes[parent.path] ?? ((try? FileManager.default.attributesOfItem(atPath: parent.path)[.type]) as? FileAttributeType)
                if let type { parentTypes[parent.path] = type; if type != .typeDirectory { return true } }
                parent.deleteLastPathComponent()
            }
            return false
        })
        // A replaced directory's old children must be removed without traversing its new symlink/file.
        let additions = targets.filter { !obstructed.contains($0) }
        if !additions.isEmpty { _ = try await run(["add", "--"] + additions) }
        let removals = obstructed.filter { tracked.contains($0) }.sorted()
        if !removals.isEmpty {
            do { _ = try await run(["update-index", "--force-remove", "--"] + removals) }
            catch {
                throw GitError("Staging partially completed: additions were staged, but removing replaced paths failed and the index may be partially updated. Refresh and review the staged files. (\(error.localizedDescription))")
            }
        }
    }
    public func unstage(paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        let entries = try await status(paths: paths)
        // Resetting an unmerged path would collapse its three index stages
        // back to HEAD and silently "resolve" the conflict.
        guard !entries.contains(where: \.isConflict) else {
            throw GitError("Resolve unmerged conflicts before unstaging.")
        }
        let selected = Set(paths)
        let originals = entries.filter { selected.contains($0.path) }.compactMap(\.originalPath)
        let head = try await run(["rev-parse", "--verify", "HEAD"], allowedCodes: [0,128])
        let targets = Array(Set(paths + originals)).sorted()
        if head.code == 0 { _ = try await run(["reset", "--quiet", "HEAD", "--"] + targets) }
        else { _ = try await run(["rm", "--cached", "--quiet", "--ignore-unmatch", "--"] + targets) }
    }
    public func commit(message: String, amend: Bool = false) async throws {
        // During rebase/cherry-pick/revert the concluding action is Continue,
        // not an ordinary commit (which would leave the sequencer state
        // behind). A merge concludes with an ordinary commit, never an amend
        // that rewrites the merge base under MERGE_HEAD.
        if let operation = try await operationState() {
            if operation.requiresContinue {
                // An interactive rebase stopped at `edit` is finished by
                // amending HEAD and then Continue; that amend is part of the
                // continue flow, not an ordinary commit. Everything else
                // (ordinary commits, conflict stops, cherry-pick/revert)
                // must still go through Continue.
                var editStopAmend = false
                if operation == .rebase && amend { editStopAmend = try await rebaseStoppedForEdit() }
                if !editStopAmend {
                    throw GitError("A \(operation.rawValue) is in progress. Resolve conflicts and use Continue instead of committing.")
                }
            }
            if amend && operation == .merge { throw GitError("Cannot amend while a merge is in progress. Commit the merge instead.") }
        }
        _ = try await run(["commit"] + (amend ? ["--amend"] : []) + (GitRuntimePreferences.shared.commitCleanup == "default" ? [] : ["--cleanup=" + GitRuntimePreferences.shared.commitCleanup]) + ["-m", message])
    }

    public func discardWorktree(paths: [String], includeConflicts: Bool = false) async throws {
        guard !paths.isEmpty else { return }
        let entries = Dictionary(try await status().map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let tracked = Set(fields(try await run(["ls-files", "-z"]).data))
        for path in paths {
            try validatePath(path)
            guard tracked.contains(path), let entry = entries[path], (!entry.isConflict || includeConflicts), !entry.isUntracked,
                  entry.isUnstaged || entry.isConflict else { throw GitError("Cannot discard this worktree path: " + path) }
        }
        // Ordinary files first: an active operation rejects conflict discard
        // below, but must not block discarding ordinary unstaged changes.
        let ordinary = Set(paths).filter { entries[$0]?.isConflict != true }.sorted()
        if !ordinary.isEmpty { _ = try await run(["restore", "--worktree", "--"] + ordinary) }
        let conflicts = Set(paths).filter { entries[$0]?.isConflict == true }.sorted()
        if !conflicts.isEmpty {
            let context = try await context.history.resetContext()
            // Unmerged entries have no stage-zero version to restore from the index.
            let headPaths = Set(fields(try await run(["ls-tree", "-r", "--name-only", "-z", context.head, "--"] + conflicts).data))
            let present = conflicts.filter { headPaths.contains($0) }, deleted = conflicts.filter { !headPaths.contains($0) }
            if !present.isEmpty { _ = try await run(["restore", "--source=" + context.head, "--staged", "--worktree", "--"] + present) }
            if !deleted.isEmpty { _ = try await run(["rm", "--force", "--"] + deleted) }
        }
    }
}
