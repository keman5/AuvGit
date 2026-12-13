import Foundation

public enum GitFailureSummary {
    // Regex is not Sendable, so it cannot be shared static state; this is
    // only built on the failure-summary path.
    private static var closedEndpoint: Regex<(Substring, Substring, Substring)> {
        #/^(?:Connection closed|Connection reset) by (\S+) port ([0-9]+)$/#
    }

    public static func message(for message: String, localize: (String) -> String) -> String? {
        guard let key = key(for: message) else { return nil }
        let summary = localize(key)
        if key == "SSH connection closed" || key == "SSH connection reset" {
            let endpoint = GitCommandLog.redact(message).split(whereSeparator: \.isNewline).lazy
                .compactMap { $0.trimmingCharacters(in: .whitespaces).wholeMatch(of: closedEndpoint) }.first
            let detail: String
            if let endpoint {
                let format = key == "SSH connection closed"
                    ? "SSH connection closed by %@ on port %@."
                    : "SSH connection reset by %@ on port %@."
                detail = String(format: localize(format), String(endpoint.1), String(endpoint.2))
            } else {
                detail = summary
            }
            if message.localizedCaseInsensitiveContains("could not read from remote repository") {
                return detail + "\n\n" + localize("Could not read the remote repository. Check your access rights and confirm the repository exists.")
            }
            return detail
        }
        guard key == "Remote rejected the push" else { return summary }
        let lines = GitCommandLog.redact(message).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let remote = lines.filter { $0.lowercased().hasPrefix("remote:") }.map { String($0.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Enumerating objects:") && !$0.hasPrefix("Counting objects:") && !$0.hasPrefix("Compressing objects:") && !$0.hasPrefix("Total ") && !$0.hasPrefix("Resolving deltas:") }
        let allReasons = remote.isEmpty ? lines.filter { $0.lowercased().contains("[remote rejected]") }
            : remote.filter { $0.lowercased().hasPrefix("error:") } + remote.filter { !$0.lowercased().hasPrefix("error:") }
        // Bound the one-line summary; the full text stays in the log detail.
        var reasons = Array(allReasons.prefix(3))
        var truncated = allReasons.count > reasons.count
        while reasons.joined(separator: " · ").count > 300, reasons.count > 1 {
            reasons.removeLast(); truncated = true
        }
        var joined = reasons.joined(separator: " · ")
        if joined.count > 300 { joined = String(joined.prefix(300)); truncated = true }
        return summary + ": " + joined + (truncated ? "…" : "")
    }
    public static func key(for message: String) -> String? {
        let text = message.lowercased()
        let firstLine = text.split(separator: "\n").first?.trimmingCharacters(in: .whitespacesAndNewlines)
        let retainedHelperOutput = "git exited but an external helper kept its output stream open"
        if firstLine == retainedHelperOutput || firstLine == retainedHelperOutput + "." {
            return "External Git helper did not close its output stream"
        }
        let mergeMessages = [
            "Merge commits must use a merge instruction; converting one to pick would flatten topology",
            "Merge requires a commit and label", "Merge source must be a merge commit", "Merge requires existing labels",
            "Select a valid mainline parent for the merge commit", "Mainline parent is only valid for merge commits",
            "Resolve the existing local conflicts before pulling.",
            "Finish the current merge, rebase, cherry-pick or revert before pulling."
        ]
        if let key = mergeMessages.first(where: { text == $0.lowercased() }) { return key }
        if text.contains("you have not concluded your merge") { return "Finish or abort the current merge before continuing" }
        if text.contains("finish or abort the active git operation before resetting") { return "Finish or abort the active Git operation before resetting" }
        if text.contains("repository or head changed. reopen the reset confirmation.") { return "Repository or HEAD changed. Reopen the reset confirmation." }
        if text.hasPrefix("remote branch changed; fetch updates and confirm deletion again") { return "Remote branch changed; fetch updates and confirm deletion again" }
        if text.contains("stale info") { return "Remote changed; preview and confirm force push again" }
        if text.contains("branch or push configuration changed") { return "Branch or push configuration changed; preview and confirm force push again" }
        if text.contains("[remote rejected]") || text.split(separator: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("remote: error:") }) { return "Remote rejected the push" }
        if text.contains("ssl certificate") || text.contains("certificate verify failed") || text.contains("certificate verification failed") || text.contains("ssl connect error") || text.contains("tls handshake") { return "TLS certificate verification failed" }
        if text.contains("proxy authentication") || text.contains("could not resolve proxy") || text.contains("failed to connect to proxy") || text.contains("proxy connect aborted") || text.contains("http code 407") { return "Proxy connection or authentication failed" }
        if text.contains("host key verification failed") || text.contains("remote host identification has changed") { return "SSH host key verification failed" }
        if text.contains("failed to sign") || text.contains("gpg failed") || text.contains("signing failed") { return "Commit signing failed" }
        // Anchor hook matching: a path or commit message merely mentioning
        // a hook name is not a hook rejection without failure context.
        let hookNames = ["pre-commit", "pre-receive", "pre-push", "commit-msg", "post-receive", "prepare-commit-msg"]
        if text.contains("hook declined") || text.contains("hook failed") || text.contains("hook rejected")
            || (hookNames.contains(where: { text.contains($0) })
                && ["declined", "failed", "rejected", "exited with", "non-zero"].contains(where: { text.contains($0) })) {
            return "Git hook rejected the operation"
        }
        if text.contains("git-lfs") || text.contains("git lfs") { return "Git LFS operation failed" }
        if text.contains("no space left") || text.contains("disk full") { return "Disk is full" }
        if text.contains("not a git repository") { return "Not a Git repository" }
        if text.contains("unknown index entry format") || text.contains("unsupported ce_mode") || text.contains("index file corrupt") || text.contains("index file smaller than expected") || text.contains("bad signature") && text.contains("index") {
            return "Git index is corrupt; workspace changes are unavailable."
        }
        if text.contains("could not read username") || text.contains("could not read password") || text.contains("authentication failed") || text.contains("invalid username or token") || text.contains("http basic: access denied") || text.contains("askpass") { return "Authentication required" }
        if text.contains("permission denied (publickey") { return "SSH authentication failed" }
        if text.contains("couldn't find remote ref") || text.contains("no such ref was fetched") {
            return "The tracked remote branch is unavailable. Fetch and choose an existing tracking branch."
        }
        if text.contains("branch or upstream changed. fetch again before setting a tracking branch.") {
            return "Branch or upstream changed. Fetch again before setting a tracking branch."
        }
        if text.contains("no upstream branch") || text.contains("no tracking information") { return "No upstream branch configured" }
        if text.contains("non-fast-forward") || text.contains("fetch first") || text.contains("not possible to fast-forward") { return "Remote and local branches have diverged" }
        // "timed out" inside a path or message is not a timeout; require a
        // transport/operation context or a trailing diagnostic shape.
        if text.range(of: #"(?:operation|connection|connect|ssh|fetch|push|pull)[^\n]*timed out|(?:recv|read) (?:failure: )?(?:operation )?timed out|timed out after [0-9]+|timed out\.?\s*$"#, options: .regularExpression) != nil {
            return "Git operation timed out"
        }
        let hasSSHTransportClue = text.contains("ssh:") || text.contains("kex_exchange_identification")
            || text.contains("ssh_exchange_identification") || text.contains("ssh_dispatch_run_fatal")
            || text.contains(" port 22")
            // "Connection closed by <host> port <n>" is OpenSSH's own
            // phrasing; on a non-22 (e.g. proxy) port it is the only clue,
            // and the endpoint detail must survive into the summary.
            || text.range(of: #"(?:^|\n)\s*connection (?:closed|reset) by \S+ port [0-9]+"#, options: .regularExpression) != nil
        if text.contains("connection closed by") {
            return hasSSHTransportClue ? "SSH connection closed" : "Cannot connect to remote"
        }
        if text.contains("connection reset by") {
            return hasSSHTransportClue ? "SSH connection reset" : "Cannot connect to remote"
        }
        if text.contains("could not resolve host") || text.contains("could not resolve hostname") || text.contains("connection refused")
            || text.contains("remote end hung up unexpectedly") || text.contains("no route to host") || text.contains("network is unreachable") || text.contains("failed to connect") {
            return "Cannot connect to remote"
        }
        if text.contains("repository not found") || text.contains("does not appear to be a git repository")
            || text.contains("could not read from remote repository") || text.contains("the requested url returned error: 404") {
            return "Could not read the remote repository. Check your access rights and confirm the repository exists."
        }
        if text.contains("unable to access") { return "Cannot connect to remote" }
        if text.contains("would be overwritten") { return "Local changes would be overwritten" }
        if text.contains("index.lock") { return "Repository is locked by another Git operation" }
        if text.contains("unknown revision") || text.contains("bad revision") || text.contains("not a valid object") || text.contains("needed a single revision") || text.contains("pathspec") { return "Revision or path not found" }
        if text.contains("unable to auto-detect email") || text.contains("author identity unknown") || text.contains("empty ident") { return "Git author identity is not configured" }
        if text.contains("unmerged") || text.contains("resolve your current index") || text.contains("merge conflict") || text.contains("automatic merge failed") { return "Resolve conflicts before continuing" }
        let permissionLine = text.split(separator: "\n").contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed == "permission denied" || trimmed.hasPrefix("fatal:") && trimmed.contains("permission denied")
                || trimmed.hasPrefix("error:") && trimmed.contains("permission denied")
                || trimmed.contains(": permission denied") || trimmed.hasSuffix("permission denied.")
        }
        if permissionLine || text.contains("operation not permitted") || text.contains("read-only file system") { return "Permission denied" }
        return nil
    }
}
