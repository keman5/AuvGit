import Foundation

/// The single security-policy boundary for Git execution.
///
/// Every command the app runs goes through `GitProcess.run`, which consults
/// this type before spawning Git. Callers must not re-implement these checks
/// locally: transport allowlisting, credential-lease scoping, log/error
/// redaction, and untrusted-repository configuration defences all live here
/// so a new call site cannot accidentally bypass them.
enum GitSecurityPolicy {
    /// Command-executing transports are never needed by the GUI; a pasted
    /// URL or an untrusted repository config must not upgrade them to code
    /// execution, including during automatic background fetch.
    static let transportArguments = ["-c", "protocol.ext.allow=never", "-c", "protocol.fd.allow=never"]

    static let transportRejection = "Custom Git transports such as ext:: are not allowed."

    /// `transportArguments` are prepended by `GitProcess`, but Git applies
    /// later `-c` values over earlier ones, so a caller-supplied override
    /// (or an include that smuggles one in) would silently re-enable a
    /// command-executing transport. Reject such global options outright
    /// instead of trusting every call site. `protocol.file.allow` stays
    /// available: a user-typed local submodule/clone source is deliberate.
    static func validateTransportArguments(_ arguments: [String]) throws {
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--" { return }
            if argument == "-c" || argument == "--config-env" {
                if index + 1 < arguments.count { try validateConfigAssignment(arguments[index + 1]) }
                index += 2
                continue
            }
            if argument.hasPrefix("--config-env=") {
                try validateConfigAssignment(String(argument.dropFirst("--config-env=".count)))
                index += 1
                continue
            }
            if argument == "-C" || argument == "--git-dir" || argument == "--work-tree"
                || argument == "--exec-path" || argument == "--namespace" || argument == "--super-prefix" {
                index += 2
                continue
            }
            if argument.hasPrefix("-") { index += 1; continue }
            return // first non-option is the subcommand; the rest is data
        }
    }

    private static func validateConfigAssignment(_ assignment: String) throws {
        let parts = assignment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let key = parts[0].lowercased()
        let value = parts.count > 1 ? String(parts[1]).lowercased() : nil
        // An include can carry a protocol override past the prepended -c
        // values; no internal caller needs command-scope includes.
        if key == "include.path" || (key.hasPrefix("includeif.") && key.hasSuffix(".path")) {
            throw GitError(transportRejection)
        }
        guard key == "protocol.allow" || key == "protocol.ext.allow" || key == "protocol.fd.allow" else { return }
        // A bare `-c protocol.ext.allow` means boolean true in Git.
        guard value == "never" else { throw GitError(transportRejection) }
    }

    /// Reject command-executing transports (`ext::`, `fd::`, any `scheme::`)
    /// and unknown URL schemes before a pasted or configured source reaches
    /// Git. Local paths and scp-like `user@host:path` / `host:path` remain
    /// valid. This is the allowlist for user-typed clone/remote/submodule
    /// sources; repository-configured remotes are additionally pinned by
    /// `transportArguments` at execution time.
    static func validateCloneSource(_ source: String) throws {
        let invalid = GitError("Invalid clone source. Use an https, http, ssh, git or file URL, a user@host:path address, or a local path. Custom Git transports such as ext:: are not allowed.")
        guard !source.isEmpty, !source.hasPrefix("-"),
              source.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
        if source.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*::"#, options: .regularExpression) != nil { throw invalid }
        if source.contains("://") {
            guard let components = URLComponents(string: source),
                  let scheme = components.scheme?.lowercased(),
                  ["https", "http", "ssh", "git", "file"].contains(scheme),
                  components.query == nil, components.fragment == nil else { throw invalid }
            if scheme == "file" {
                guard components.host == nil || components.host?.isEmpty == true || components.host == "localhost",
                      components.path.hasPrefix("/") else { throw invalid }
            } else {
                guard let host = components.host, !host.isEmpty, !components.path.isEmpty else { throw invalid }
            }
            return
        }
        if let colon = source.firstIndex(of: ":"), !source[..<colon].contains("/") {
            // scp-like SSH address. A local relative path with a colon must
            // contain a slash before the colon (for example ./a:b).
            let authority = String(source[..<colon])
            let path = String(source[source.index(after: colon)...])
            let host: String
            if let at = authority.lastIndex(of: "@") {
                let user = String(authority[..<at])
                guard !user.isEmpty, user.range(of: #"^[A-Za-z0-9._%+-]+$"#, options: .regularExpression) != nil else { throw invalid }
                host = String(authority[authority.index(after: at)...])
            } else { host = authority }
            let validHost = host.range(of: #"^[A-Za-z0-9][A-Za-z0-9.-]*$"#, options: .regularExpression) != nil
                || (host.hasPrefix("[") && host.hasSuffix("]") && host.count > 2)
            guard validHost, !path.isEmpty,
                  path.rangeOfCharacter(from: .whitespaces) == nil else { throw invalid }
            return
        }
        // Local absolute, ~/ or relative path.
    }

    /// Automatic (background) operations must never execute commands named
    /// by the repository's own config: credential helpers, askpass,
    /// proxy/vcs helpers, hooks, ext/fd transports. A stored credential
    /// lease is re-added by the caller after this chain clears helpers.
    static let untrustedRepositoryArguments = transportArguments + [
        "-c", "credential.helper=", "-c", "core.askPass=/usr/bin/false",
        "-c", "core.gitProxy=", "-c", "core.hooksPath=/dev/null",
    ]

    /// Clear any repository-configured proxy command for one remote. Via
    /// the environment, not `-c`, so remote names containing "=" are not
    /// split at the first "=".
    static func clearingRemoteProxyEnvironment(remote: String, base: [String: String]) throws -> [String: String] {
        var environment = base
        let configCount = Int(environment["GIT_CONFIG_COUNT"]
            ?? ProcessInfo.processInfo.environment["GIT_CONFIG_COUNT"] ?? "") ?? 0
        let nextCount = configCount.addingReportingOverflow(1)
        guard configCount >= 0, !nextCount.overflow else {
            throw GitError("Invalid Git configuration count.")
        }
        environment["GIT_CONFIG_COUNT"] = String(nextCount.partialValue)
        environment["GIT_CONFIG_KEY_\(configCount)"] = "remote." + remote + ".proxy"
        environment["GIT_CONFIG_VALUE_\(configCount)"] = ""
        return environment
    }

    /// Background SSH must ignore repository `core.sshCommand` entirely: it
    /// can smuggle `-oProxyCommand=<arbitrary command>`. Only the user's
    /// own environment/preference command is used, and only when it is a
    /// plain noninteractive ssh. Returns nil for non-SSH endpoints.
    static func backgroundSSHCommand(endpoint: String) throws -> String? {
        guard ["ssh://", "git+ssh://", "ssh+git://"].contains(where: endpoint.hasPrefix)
            || (!endpoint.contains("://") && !endpoint.hasPrefix("/") && endpoint.contains(":")) else { return nil }
        let environment = GitRuntimePreferences.shared.environment(ProcessInfo.processInfo.environment)
        let ssh = environment["GIT_SSH_COMMAND"] ?? (environment["GIT_SSH"] ?? "ssh")
        guard let executable = ["ssh", "/usr/bin/ssh", "/opt/homebrew/bin/ssh", "/usr/local/bin/ssh"]
            .first(where: { ssh == $0 || ssh.hasPrefix($0 + " ") }) else {
            // ponytail: custom SSH wrappers need a noninteractive contract before background use.
            throw GitError("Background refresh requires a noninteractive SSH command.")
        }
        return executable + " -oBatchMode=yes" + ssh.dropFirst(executable.count) + SSHHostKeyTrust.sshOptions
    }

    /// `protocol.file.allow` for submodule clones may only come from the
    /// user's own global/system configuration. Reading the merged value
    /// would let an untrusted repository opt itself in through its local
    /// config, so the local scope is never consulted here.
    static func fileTransportAllowed(global: String?, system: String?) -> Bool {
        (global ?? system)?.trimmingCharacters(in: .whitespacesAndNewlines) == "always"
    }

    static func userAllowsFileTransport(at directory: URL) async -> Bool {
        func value(_ scope: String) async -> String? {
            try? await GitProcess.run(at: directory, arguments: ["config", scope, "--get", "protocol.file.allow"],
                                      allowedCodes: [0, 1]).text
        }
        return fileTransportAllowed(global: await value("--global"), system: await value("--system"))
    }

    /// A credential lease is only ever minted for the endpoint it will be
    /// presented to: HTTPS credentials require an HTTPS remote, SSH
    /// credentials an SSH remote. The lease itself is additionally scoped
    /// to the exact host (see `httpsCredentialScope`).
    static func requireCredentialScope(endpoint: RemoteEndpoint, credential: NetworkCredential) throws {
        switch credential {
        case .https:
            guard endpoint.transport == .https else { throw GitError("HTTPS credentials require an HTTPS remote.") }
        case .ssh:
            guard endpoint.transport == .ssh else { throw GitError("SSH credentials require an SSH remote.") }
        }
    }

    /// Host scope for an HTTPS credential helper: the helper is registered
    /// under `credential.https://<scope>.helper` and answers only for this
    /// exact host (and non-default port), never for other remotes.
    static func httpsCredentialScope(host: String, port: Int) -> String {
        host.lowercased() + (port == 443 ? "" : ":\(port)")
    }

    /// Redaction for anything leaving the execution layer (log records,
    /// progress, thrown errors). Enforced in `GitProcess.run` so callers
    /// cannot forget it; known credential values plus common secret shapes.
    static func redact(_ value: String, credentials: [String] = GitCommandLog.privateCredentials) -> String {
        GitCommandLog.redact(value, credentials: credentials)
    }

    /// Thrown errors keep their diagnostic shape (including the remote URL,
    /// whose userinfo `GitError` already strips) but never secret values.
    static func redactErrorText(_ value: String) -> String {
        GitCommandLog.redact(value, credentials: GitCommandLog.privateCredentials, includingRemoteURLs: false)
    }
}
