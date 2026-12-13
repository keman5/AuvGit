import Foundation
import Darwin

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
    static func redact(_ value: String, credentials: [String], includingRemoteURLs: Bool = true) -> String {
        var text = value
        for credential in credentials where !credential.isEmpty { text = text.replacingOccurrences(of: credential, with: "[redacted]") }
        if text.contains("PRIVATE KEY") {
            text = text.replacingOccurrences(of: #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#,
                                             with: "[redacted private key]", options: .regularExpression)
            text = text.replacingOccurrences(of: #"-----BEGIN [A-Z ]*PRIVATE KEY-----(?:\s*[A-Za-z0-9+/=]{16,})+"#,
                                             with: "[redacted private key]", options: .regularExpression)
        }
        if includingRemoteURLs { text = redactRemoteURLs(text) }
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
