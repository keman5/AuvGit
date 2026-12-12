import Foundation
import Darwin

public enum GitCommandRecordStatus: Sendable {
    case completed, failed, cancelled, expectedNonZeroExit, inProgress
}

public struct GitCommandRecord: Identifiable, Sendable {
    public let id = UUID()
    public let date: Date
    public let directory: String
    public let command: String
    public let output: String
    public let error: String?
    public let duration: TimeInterval
    public let exitCode: Int32?
    public let operation: String
    public let cancelled: Bool
    public let userInitiated: Bool
    public let operationID: UUID?
    /// The command was allowed to exit non-zero (diff/grep/rev-parse probes);
    /// such records must not be presented as plain successes.
    public let expectedNonZeroExit: Bool
    /// Placeholder for a user operation that has begun but not finished.
    public let inProgress: Bool
    private let archive: GitLogArchive?
    public let previewTruncated: Bool
    public var status: GitCommandRecordStatus {
        if inProgress { return .inProgress }
        if cancelled { return .cancelled }
        if error != nil { return .failed }
        if let exitCode, exitCode != 0 { return expectedNonZeroExit ? .expectedNonZeroExit : .failed }
        return .completed
    }
    /// Retained in-memory size of the preview fields, for retention budgets.
    public var retainedByteCount: Int {
        command.utf8.count + output.utf8.count + (error?.utf8.count ?? 0) + operation.utf8.count + directory.utf8.count
    }
    public var fullOutputAvailable: Bool { !previewTruncated || archive?.available == true }
    public var fullOutput: String { archive?.read()?.output ?? output }
    public var fullError: String? { archive?.read()?.error ?? error }
    public func fullContents() -> (output: String, error: String?, complete: Bool) {
        guard let contents = archive?.read() else { return (output, error, !previewTruncated) }
        return (contents.output, contents.error, true)
    }
    init(date: Date, directory: String, command: String, output: String, error: String?, duration: TimeInterval, exitCode: Int32?, operation: String, cancelled: Bool = false, userInitiated: Bool = false, operationID: UUID? = nil, expectedNonZeroExit: Bool = false, inProgress: Bool = false) {
        self.date = date; self.directory = directory; self.command = command
        self.duration = duration; self.exitCode = exitCode; self.operation = operation; self.cancelled = cancelled; self.userInitiated = userInitiated; self.operationID = operationID
        self.expectedNonZeroExit = expectedNonZeroExit; self.inProgress = inProgress
        previewTruncated = output.count > 32_768 || (error?.count ?? 0) > 32_768
        self.output = String(output.prefix(32_768)); self.error = error.map { String($0.prefix(32_768)) }
        archive = previewTruncated ? GitLogArchive(output: output, error: error) : nil
    }
}

/// Files belong to their record and disappear when its final copy is released.
/// A per-process budget also evicts old archives while records remain visible.
/// Encoding and writing happen on a background queue so recording a large
/// command never blocks the caller (which may be the main actor); readers
/// wait for the pending write instead of observing a partial file.
/// File names carry the owning pid: startup cleanup and budget eviction only
/// touch this process's files, plus day-old leftovers of processes that are
/// no longer alive, so a second running instance cannot lose its archives.
final class GitLogArchive: @unchecked Sendable {
    struct Contents: Codable { let output: String; let error: String? }
    private static let lock = NSLock()
    private static let writer = DispatchQueue(label: "AuvGit.GitLogArchive", qos: .utility)
    private static let budget = 64 * 1024 * 1024
    static var ownPrefix: String { "auvgit-log-\(ProcessInfo.processInfo.processIdentifier)-" }
    private static var files: [(URL, Int)] = {
        let manager = FileManager.default
        let urls = (try? manager.contentsOfDirectory(at: manager.temporaryDirectory, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey])) ?? []
        return urls.filter { $0.lastPathComponent.hasPrefix("auvgit-log-") }.sorted {
            ((try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) < ((try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast)
        }.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey]) else { return nil }
            let age = Date().timeIntervalSince(values.creationDate ?? .distantPast)
            if shouldCleanArchiveFile(name: url.lastPathComponent, age: age) {
                try? manager.removeItem(at: url); return nil
            }
            // Only this process's files count against its budget or get evicted.
            guard url.lastPathComponent.hasPrefix(ownPrefix) else { return nil }
            return (url, values.fileSize ?? 0)
        }
    }()
    /// A leftover is removable only when it is over a day old and its owning
    /// process is gone (or it predates pid-tagged names). Live foreign
    /// instances and this process's own files are never cleaned up here.
    static func shouldCleanArchiveFile(name: String, age: TimeInterval) -> Bool {
        guard age > 86400 else { return false }
        let rest = name.dropFirst("auvgit-log-".count)
        guard let dash = rest.firstIndex(of: "-"), let pid = Int32(rest[..<dash]) else { return true }
        if pid == ProcessInfo.processInfo.processIdentifier { return false }
        return kill(pid, 0) != 0 && errno == ESRCH
    }
    private let url: URL
    private let stateLock = NSLock()
    private var writeFinished = false
    private var writeFailed = false
    private var released = false
    private let writeDone = DispatchSemaphore(value: 0)
    init?(output: String, error: String?) {
        // Reserve budget synchronously with an upper-bound size estimate;
        // the exact encoded size replaces it once the write lands.
        let estimate = output.utf8.count + (error?.utf8.count ?? 0) + 64
        guard estimate <= Self.budget else { return nil }
        url = FileManager.default.temporaryDirectory.appendingPathComponent(Self.ownPrefix + UUID().uuidString)
        Self.lock.lock()
        Self.files.removeAll { !FileManager.default.fileExists(atPath: $0.0.path) }
        while Self.files.reduce(estimate, { $0 + $1.1 }) > Self.budget || Self.files.count >= 200 {
            let oldest = Self.files.removeFirst(); try? FileManager.default.removeItem(at: oldest.0)
        }
        Self.files.append((url, estimate))
        Self.lock.unlock()
        let contents = Contents(output: output, error: error)
        let fileURL = url
        Self.writer.async { [weak self] in
            var size: Int?
            if let data = try? JSONEncoder().encode(contents), data.count <= Self.budget,
               FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600]),
               let handle = try? FileHandle(forWritingTo: fileURL) {
                do { try handle.write(contentsOf: data); size = data.count } catch { size = nil }
                try? handle.close()
            }
            guard let self else { try? FileManager.default.removeItem(at: fileURL); return }
            self.stateLock.lock()
            self.writeFinished = true
            self.writeFailed = size == nil
            let released = self.released
            self.stateLock.unlock()
            if let size {
                Self.lock.lock()
                if let index = Self.files.firstIndex(where: { $0.0 == self.url }) { Self.files[index].1 = size }
                Self.lock.unlock()
            }
            if size == nil || released { try? FileManager.default.removeItem(at: self.url) }
            self.writeDone.signal()
        }
    }
    var available: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        if !writeFinished { return true }
        return !writeFailed && FileManager.default.fileExists(atPath: url.path)
    }
    func read() -> Contents? {
        stateLock.lock(); let finished = writeFinished; stateLock.unlock()
        if !finished { writeDone.wait(); writeDone.signal() }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Contents.self, from: data)
    }
    deinit {
        stateLock.lock(); released = true; let finished = writeFinished; stateLock.unlock()
        Self.lock.lock(); Self.files.removeAll { $0.0 == url }; Self.lock.unlock()
        if finished { try? FileManager.default.removeItem(at: url) }
        // A pending writer removes the file itself once it lands.
    }
}
public enum GitCommandLog {
    @TaskLocal static var privateCredentials: [String] = []
    @TaskLocal public static var suppressRoutineReads = false
    @TaskLocal public static var userInitiated = false
    @TaskLocal public static var operationID: UUID?
    @TaskLocal public static var progress: (@Sendable (NetworkProgress) -> Void)?
    public static let notification = Notification.Name("AuvGitCommandCompleted")
    public static func userOperation(directory: URL?, name: String, started: Date, error: String? = nil, cancelled: Bool = false, operationID: UUID? = nil, output: String = "", inProgress: Bool = false) -> GitCommandRecord {
        // Cancellation is carried by the flag and rendered localized by the
        // presentation layer; no hardcoded English status text in the output.
        GitCommandRecord(date: started, directory: directory?.path ?? "", command: "",
                         output: redact(output), error: error.map(redact),
                         duration: Date().timeIntervalSince(started), exitCode: nil, operation: redact(name), cancelled: cancelled, userInitiated: true, operationID: operationID, inProgress: inProgress)
    }
    public static func applicationFailure(directory: URL?, message: String) -> GitCommandRecord {
        // userInitiated keeps failures in the long-lived user bucket instead
        // of the fast-churning routine-read bucket.
        GitCommandRecord(date: Date(), directory: directory?.path ?? "", command: "",
                         output: "", error: redact(message), duration: 0, exitCode: nil, operation: "Application operation", userInitiated: true)
    }
    public static func redact(_ value: String) -> String {
        redact(value, credentials: privateCredentials)
    }
    /// Best-effort redaction: known credential values plus common secret
    /// shapes. It cannot guarantee that arbitrary file content is secret-free,
    /// and the UI wording says so.
    static func redact(_ value: String, credentials: [String]) -> String {
        var text = value
        for credential in credentials where !credential.isEmpty { text = text.replacingOccurrences(of: credential, with: "[redacted]") }
        if text.contains("PRIVATE KEY") {
            text = text.replacingOccurrences(of: #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#,
                                             with: "[redacted private key]", options: .regularExpression)
            text = text.replacingOccurrences(of: #"-----BEGIN [A-Z ]*PRIVATE KEY-----(?:\s*[A-Za-z0-9+/=]{16,})+"#,
                                             with: "[redacted private key]", options: .regularExpression)
        }
        text = redactRemoteURLs(text)
        let keys = #"(?:password|passwd|pwd|passphrase|access[_-]?token|refresh[_-]?token|id[_-]?token|token|client[_-]?secret|secret|api[_-]?key|private[_-]?key|auth)"#
        let patterns: [(String, String)] = [
            // Authorization with any scheme, then a bare Authorization value.
            (#"(?i)(authorization:\s*\S+\s+)\S+"#, "$1[redacted]"),
            (#"(?i)(authorization:\s*)(?!\S+\s+\[redacted\])(?!\[redacted\])\S+"#, "$1[redacted]"),
            (#"(?i)(\bbearer\s+)[A-Za-z0-9._~+/=-]{8,}"#, "$1[redacted]"),
            // JSON / YAML / env style key-value pairs, quoted value first.
            (#"(?i)(?<![A-Za-z0-9_-])(["']?"# + keys + #"["']?[ \t]*[:=][ \t]*["'])[^"'\n]*(["'])"#, "$1[redacted]$2"),
            (#"(?i)(?<![A-Za-z0-9_-])(["']?"# + keys + #"["']?[ \t]*[:=][ \t]*)[^\s,;}\]]+"#, "$1[redacted]"),
            // --password value style flags.
            (#"(?i)(--(?:password|passwd|pwd|token|secret|api[-_]?key|auth)\s+)\S+"#, "$1[redacted]"),
            // "the password is hunter2" prose, e.g. inside a commit message.
            (#"(?i)\b(password|passwd|pwd|passphrase|token|secret)(\s+is\s+)\S+"#, "$1$2[redacted]"),
            // Well-known token shapes.
            (#"(?:gh[pousr]_[A-Za-z0-9_]+|github_pat_[A-Za-z0-9_]+)"#, "[redacted]"),
            (#"glpat-[A-Za-z0-9_-]{16,}"#, "[redacted]"),
            (#"xox[baprs]-[A-Za-z0-9-]{8,}"#, "[redacted]"),
            (#"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#, "[redacted]"),
            (#"AIza[0-9A-Za-z_-]{35}"#, "[redacted]"),
            (#"\bsk-(?:proj-)?[A-Za-z0-9_-]{20,}"#, "[redacted]"),
            (#"\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#, "[redacted]"),
        ]
        for (pattern, template) in patterns {
            text = text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return text
    }
    static func redactRemoteURLs(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?:https?|ssh|git|ftp|git\+ssh|ssh\+git)://[^\s]+"#, with: "[remote]", options: .regularExpression)
    }
    /// Index of the subcommand: the first argument that is not a global
    /// option. Only global `-c` values are configuration; a `-c` after the
    /// subcommand (switch -c branch, commit -c ...) is ordinary data, and a
    /// path or message that merely equals "config" is not the config command.
    static func subcommandIndex(in arguments: [String]) -> Int? {
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "-c" || argument == "-C" || argument == "--git-dir" || argument == "--work-tree"
                || argument == "--exec-path" || argument == "--namespace" || argument == "--super-prefix" {
                index += 2; continue
            }
            if argument.hasPrefix("-") { index += 1; continue }
            return index
        }
        return nil
    }
    static func record(directory: URL, executable: String, arguments: [String], output: String, error: String?, exitCode: Int32?, started: Date, cancelled: Bool = false, expectedNonZeroExit: Bool = false) {
        let subcommandAt = subcommandIndex(in: arguments)
        let subcommand = subcommandAt.map { arguments[$0] }
        let isConfig = subcommand == "config"
        let isCredential = subcommand == "credential" || (subcommand?.hasPrefix("credential-") ?? false)
        var safeArguments: [String] = []
        var configKeySeen = false
        for (index, argument) in arguments.enumerated() {
            if let subcommandAt, index < subcommandAt, index > 0, arguments[index - 1] == "-c" {
                safeArguments.append("[configuration]"); continue
            }
            if isConfig, let subcommandAt, index > subcommandAt, !argument.hasPrefix("-") {
                if configKeySeen { safeArguments.append("[configuration value]"); continue }
                configKeySeen = true
            }
            safeArguments.append(String(redact(argument).prefix(32_768)))
        }
        // Bound the retained command string: fold long argument lists
        // (e.g. adding tens of thousands of files) and cap total length.
        if safeArguments.count > 64 {
            safeArguments = Array(safeArguments.prefix(64)) + ["[\(safeArguments.count - 64) more arguments]"]
        }
        let quote: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var command = ([executable] + safeArguments).map(quote).joined(separator: " ")
        if command.count > 8192 { command = String(command.prefix(8192)) + "…[truncated]" }
        let sensitive = isConfig || isCredential
        let record = GitCommandRecord(date: started, directory: directory.path,
            command: command,
            output: sensitive ? "[configuration output omitted]" : redact(output),
            // Config errors are diagnostic and safe after redaction; only
            // credential errors stay omitted wholesale.
            error: isCredential ? error.map { _ in "[configuration error omitted]" } : error.map(redact),
            duration: Date().timeIntervalSince(started), exitCode: exitCode,
            operation: subcommand.map(redact) ?? "git", cancelled: cancelled,
            userInitiated: userInitiated, operationID: operationID, expectedNonZeroExit: expectedNonZeroExit)
        NotificationCenter.default.post(name: notification, object: record)
    }
}

/// Redacts a streamed progress feed without leaking secrets that straddle
/// pipe chunk boundaries. Complete lines are redacted and emitted at once;
/// a partial line is held back. A line that grows past the holdback limit
/// emits a redacted prefix, and if that prefix ends inside a secret value
/// the remainder of the value is suppressed until whitespace.
final class RedactingChunkBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let credentials: [String]
    private var pending = ""
    private var suppressingValue = false
    init(credentials: [String]) { self.credentials = credentials }
    private var holdback: Int { max(128, (credentials.map(\.count).max() ?? 0) + 64) }
    func accept(_ chunk: String) -> String {
        lock.lock(); defer { lock.unlock() }
        var input = chunk
        if suppressingValue {
            let rest = input.drop(while: { !$0.isWhitespace })
            suppressingValue = rest.isEmpty
            input = String(rest)
            if input.isEmpty { return "" }
        }
        pending += input
        var emitted = ""
        while let cut = pending.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let line = pending[...cut]
            emitted += GitCommandLog.redact(String(line), credentials: credentials)
            pending = String(pending[pending.index(after: cut)...])
        }
        if pending.count > holdback * 4 {
            var prefix = String(pending.prefix(pending.count - holdback))
            pending = String(pending.dropFirst(prefix.count))
            if let valueStart = Self.openSecretValueStart(in: prefix) {
                suppressingValue = true
                prefix = String(prefix[..<valueStart]) + "[redacted]"
                // The held tail is the continuation of the secret value.
                let rest = pending.drop(while: { !$0.isWhitespace })
                suppressingValue = rest.isEmpty
                pending = String(rest)
            }
            emitted += GitCommandLog.redact(prefix, credentials: credentials)
        }
        return emitted
    }
    func flush() -> String {
        lock.lock(); defer { lock.unlock() }
        let rest = suppressingValue ? "" : GitCommandLog.redact(pending, credentials: credentials)
        pending = ""; suppressingValue = false
        return rest
    }
    /// If `text` ends inside a `key=value` / Authorization / Bearer secret
    /// value, returns where that value starts.
    private static func openSecretValueStart(in text: String) -> String.Index? {
        let pattern = #"(?i)(?:authorization:\s*\S+\s+|\bbearer\s+|(?<![A-Za-z0-9_-])["']?(?:password|passwd|pwd|passphrase|access[_-]?token|refresh[_-]?token|token|client[_-]?secret|secret|api[_-]?key|private[_-]?key|auth)["']?[ \t]*[:=][ \t]*["']?)(\S*)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return range.lowerBound
    }
}
public enum GitFailureSummary {
    private static let closedEndpoint = #/^(?:Connection closed|Connection reset) by (\S+) port ([0-9]+)$/#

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
