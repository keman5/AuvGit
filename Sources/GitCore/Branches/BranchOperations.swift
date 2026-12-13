import Foundation

extension RefService {
    public func branches() async throws -> [GitBranch] {
        let output = try await run(["for-each-ref", "--format=%(HEAD)%00%(refname)%00%(symref)%00%(upstream:short)%00%(worktreepath)%00%(upstream:track)", "refs/heads", "refs/remotes"])
        // Parse the NUL token stream, not lines: a worktree path may contain
        // newlines. Records are newline-terminated, so each track field (which
        // never contains a newline) carries the next record's HEAD marker.
        let tokens = fields(output.data)
        var result: [GitBranch] = []
        var head = tokens.first ?? ""
        var index = 1
        while index + 4 < tokens.count {
            let refname = tokens[index], symref = tokens[index + 1], upstreamShort = tokens[index + 2]
            let worktree = tokens[index + 3], trackAndNext = tokens[index + 4]
            index += 5
            let currentHead = head
            let track: String
            if let newline = trackAndNext.lastIndex(of: "\n") {
                track = String(trackAndNext[..<newline])
                head = String(trackAndNext[trackAndNext.index(after: newline)...])
            } else { track = trackAndNext; head = "" }
            guard symref.isEmpty, refname.hasPrefix("refs/heads/") || refname.hasPrefix("refs/remotes/") else { continue }
            let remote = refname.hasPrefix("refs/remotes/")
            let upstream = remote || upstreamShort.isEmpty ? nil : upstreamShort
            let inSync = upstream != nil && track.isEmpty
            result.append(GitBranch(name: String(refname.dropFirst(remote ? 13 : 11)), isCurrent: currentHead == "*", isRemote: remote,
                             upstream: upstream, worktreePath: worktree.isEmpty ? nil : worktree,
                             ahead: inSync ? 0 : Self.trackingCount(track, direction: "ahead"),
                             behind: inSync ? 0 : Self.trackingCount(track, direction: "behind")))
        }
        return result
    }
    public func currentBranch() async throws -> String {
        let symbolic = try await run(["symbolic-ref", "--quiet", "--short", "HEAD"], allowedCodes: [0, 1])
        if symbolic.code == 0 { return symbolic.text.trimmingCharacters(in: .newlines) }
        return "Detached " + (try await run(["rev-parse", "--short", "HEAD"])).text.trimmingCharacters(in: .newlines)
    }

    public func checkout(branch: String) async throws { _ = try await run(["switch", "--", branch]) }
    /// `switch -c` creates the ref only when checkout succeeds, including on the
    /// retry after an overwrite refusal. Never reset an existing local branch.
    public func checkoutNewTrackingBranch(name: String, remoteReference: String) async throws {
        try await validateBranch(name)
        guard remoteReference.hasPrefix("refs/remotes/") else { throw GitError("Invalid remote branch") }
        _ = try await validatedCommit(remoteReference)
        _ = try await run(["switch", "--track=direct", "-c", name, "--", remoteReference])
    }
    public func createBranch(name: String) async throws { try await validateBranch(name); _ = try await run(["switch", "-c", name]) }

    public func renameBranch(oldName: String, newName: String) async throws {
        guard oldName != newName else { return }
        try await validateBranch(oldName); try await validateBranch(newName)
        _ = try await run(["branch", "-m", "--", oldName, newName])
    }
    public func deleteBranch(name: String, force: Bool = false, expectedHash: String? = nil, releasingWorktree: String? = nil) async throws {
        try await validateBranch(name)
        let hash = try await validatedCommit("refs/heads/" + name)
        if let expectedHash, hash != expectedHash { throw GitError("Branch changed since deletion was confirmed. Review it before deleting.") }
        let registrations = try await context.workspace.worktrees().filter { $0.branch == name }
        let active = registrations.filter { !$0.isPrunable }
        if let target = active.first, !RepositoryLocation.matches(URL(fileURLWithPath: target.path), url) {
            guard active.count == 1 else { throw GitError("Branch is used by multiple worktrees: " + name) }
            guard let releasingWorktree, releasingWorktree == target.path, expectedHash == hash else {
                throw BranchDeletionNeedsWorktreeRelease(name: name, hash: hash, path: target.path)
            }
            guard let linked = await context.workspace.openWorktreeIfAvailable(target),
                  try await linked.currentBranch() == name,
                  try await linked.workflowRevision("HEAD") == hash else {
                throw GitError("Worktree changed; review the branch before deleting: " + target.path)
            }
            _ = try await GitProcess.run(at: linked.url, arguments: ["switch", "--detach"])
        } else if releasingWorktree != nil {
            throw GitError("Worktree changed; review the branch before deleting: " + (releasingWorktree ?? ""))
        }
        for registration in registrations where registration.isPrunable && !registration.isLocked {
            guard (try? FileManager.default.attributesOfItem(atPath: registration.path)) == nil else {
                throw GitError("Worktree path exists; review it before deleting the branch: " + registration.path)
            }
            _ = try await run(["worktree", "remove", "--", registration.path])
        }
        if force {
            // A worktree is detached while rebasing or bisecting, but Git
            // still reserves its original branch. update-ref does not apply
            // branch -D's protection, so check those reservations explicitly.
            for worktree in try await context.workspace.worktrees() where !worktree.isPrunable && !worktree.isBare {
                guard let linked = await context.workspace.openWorktreeIfAvailable(worktree) else {
                    throw GitError("Cannot check whether the branch is in use: " + worktree.path)
                }
                let output = try await linked.workflowRead(["rev-parse", "--absolute-git-dir"])
                let directory = output.hasSuffix("\n") ? String(output.dropLast()) : output
                for marker in ["rebase-merge/head-name", "rebase-apply/head-name", "BISECT_START"] {
                    let file = URL(fileURLWithPath: directory).appendingPathComponent(marker)
                    guard FileManager.default.fileExists(atPath: file.path) else { continue }
                    let reserved = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .newlines)
                    guard reserved != name && reserved != "refs/heads/" + name else {
                        throw GitError("Cannot delete a branch used by an in-progress operation: " + name)
                    }
                }
            }
            // Compare-and-swap: a branch advanced after confirmation must
            // not be force-deleted at its new tip.
            guard try await currentBranch() != name else {
                throw GitError("Cannot delete the current branch: " + name)
            }
            let expected = expectedHash ?? hash
            let result = try await GitProcess.run(at: url, arguments: [
                "update-ref", "-d", "refs/heads/" + name, expected
            ], allowedCodes: [0, 1, 128])
            guard result.code == 0 else {
                throw GitError("Branch changed since deletion was confirmed. Review it before deleting.")
            }
            // `branch -D` also removes branch configuration; mirror that.
            _ = try? await GitProcess.run(at: url, arguments: [
                "config", "--local", "--remove-section", "branch." + name
            ], allowedCodes: [0, 1, 5, 128])
            return
        }
        do { _ = try await run(["branch", "-d", "--", name]) }
        catch let error as GitError {
            if error.message.contains("is not fully merged") { throw BranchDeletionNeedsForce(name: name, hash: hash) }
            throw error
        }
    }
    public func createBranch(name: String, startPoint: String, switchAfterCreation: Bool = false) async throws {
        try await validateBranch(name)
        let tracksRemote = startPoint.hasPrefix("refs/remotes/")
        let commit = try await validatedCommit(startPoint)
        // Creating the ref for an unborn HEAD first makes Git compare the empty
        // index to that commit even when the following checkout is refused.
        let symbolicHead = try await run(["symbolic-ref", "--quiet", "HEAD"], allowedCodes: [0, 1])
        if symbolicHead.text.trimmingCharacters(in: .newlines) == "refs/heads/" + name {
            guard switchAfterCreation else { throw GitError("Cannot create the current branch without checking it out.") }
            if tracksRemote {
                _ = try await run(["switch", "--track=direct", "-c", name, "--", startPoint])
            } else {
                _ = try await run(["switch", "-c", name, "--", commit])
            }
            return
        }
        if tracksRemote {
            _ = try await run(["branch", "--track=direct", "--", name, startPoint])
        } else {
            _ = try await run(["branch", "--", name, commit])
        }
        if switchAfterCreation {
            do { try await checkout(branch: name) }
            catch { throw GitError("Branch created: " + name + ". Could not switch; your changes are preserved.\n" + error.localizedDescription) }
        }
    }

    public func checkoutCommit(hash: String) async throws {
        let commit = try await validatedCommit(hash)
        _ = try await run(["switch", "--detach", commit])
    }

    static func trackingCount(_ text: String, direction: String) -> Int? {
        guard !text.isEmpty, !text.contains("gone") else { return nil }
        let fields = text.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: ",")
        for field in fields {
            let words = field.split(separator: " ")
            if words.count == 2, words[0] == direction { return Int(words[1]) }
        }
        return 0
    }
}
