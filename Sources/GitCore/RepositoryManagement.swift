import Foundation
import Darwin

public struct HTTPSCloneCredential: Sendable {
    public let username: String
    public let password: String
    public let saveToKeychain: Bool

    public init(username: String, password: String, saveToKeychain: Bool) {
        self.username = username
        self.password = password
        self.saveToKeychain = saveToKeychain
    }
}

final class HTTPSCredentialLease {
    let directoryURL: URL
    let credentialURL: URL
    let helperURL: URL
    let gitArguments: [String]

    init(source: URL, credential: HTTPSCloneCredential, keychainHelper: URL? = nil) throws {
        guard Self.valid(credential.username), Self.valid(credential.password) else {
            throw GitError("HTTPS username and password or token must be non-empty single-line values.")
        }
        guard let components = URLComponents(url: source, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https", let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true else {
            throw GitError("HTTPS credentials require a valid HTTPS clone URL.")
        }
        let port = components.port ?? 443
        let expectedHost = host.lowercased() + (port == 443 ? "" : ":\(port)")
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("auvgit-credential-" + UUID().uuidString, isDirectory: true)
        let credentialFile = directory.appendingPathComponent("credential")
        let helperFile = directory.appendingPathComponent("helper.sh")
        let storageCommand = keychainHelper.map { Self.shellQuote($0.path) } ?? "/usr/bin/git credential-osxkeychain"
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let response = "username=\(credential.username)\npassword=\(credential.password)\n\n"
            guard manager.createFile(atPath: credentialFile.path, contents: Data(response.utf8), attributes: [.posixPermissions: 0o600]) else {
                throw GitError("Cannot create the temporary HTTPS credential response.")
            }
            let script = """
            #!/bin/sh
            protocol=
            host=
            username=
            password=
            malformed=
            seen='|'
            while IFS= read -r line; do
              [ -z "$line" ] && break
              case "$line" in *=*) ;; *) malformed=1; continue ;; esac
              key=${line%%=*}
              value=${line#*=}
              # Git allows repeated array fields (capability[], wwwauth[], state[]).
              # Scalar identity fields must still be unique.
              case "$key" in
                *'[]') ;;
                *)
                  case "$seen" in *"|$key|"*) malformed=1 ;; esac
                  seen="$seen$key|"
                  ;;
              esac
              case "$key" in
                protocol) protocol=$value ;;
                host) host=$value ;;
                username) username=$value ;;
                password) password=$value ;;
              esac
            done
            host=$(printf '%s' "$host" | /usr/bin/tr '[:upper:]' '[:lower:]')
            \(port == 443 ? "host=${host%:443}" : "")
            [ -z "$malformed" ] || exit 0
            [ "$protocol" = https ] && [ "$host" = \(Self.shellQuote(expectedHost)) ] || exit 0
            case "$1" in
              get) /bin/cat \(Self.shellQuote(credentialFile.path)) ;;
              store)
                \(credential.saveToKeychain ? "" : "exit 0")
                supplied=$(printf 'username=%s\\npassword=%s' "$username" "$password")
                expected=$(/bin/cat \(Self.shellQuote(credentialFile.path)))
                [ "$supplied" = "$expected" ] || exit 0
                # Git approves after authentication; checkout may still fail later.
                { printf 'protocol=https\\nhost=%s\\n' "$host"; /bin/cat \(Self.shellQuote(credentialFile.path)); } | \(storageCommand) store >/dev/null 2>&1 || :
                ;;
              erase) : ;;
            esac
            exit 0

            """
            guard manager.createFile(atPath: helperFile.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]) else {
                throw GitError("Cannot create the temporary HTTPS credential helper.")
            }
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
        directoryURL = directory
        credentialURL = credentialFile
        helperURL = helperFile
        let helperKey = "credential.https://" + expectedHost + ".helper="
        var arguments = ["-c", helperKey]
        arguments += ["-c", helperKey + "!" + Self.shellQuote(helperFile.path)]
        gitArguments = arguments
    }

    func remove() { try? FileManager.default.removeItem(at: directoryURL) }
    deinit { remove() }

    private static func valid(_ value: String) -> Bool {
        !value.isEmpty && !value.contains("\n") && !value.contains("\r") && !value.contains("\0")
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

public extension GitRepository {
    /// Reject command-executing transports (`ext::`, `fd::`, any `scheme::`)
    /// and unknown URL schemes before a pasted or configured source reaches Git.
    /// Local paths and scp-like `user@host:path` / `host:path` remain valid.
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
    static func initialize(at directory: URL, createDirectory: Bool = true) async throws -> GitRepository {
        if createDirectory { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        _ = try await GitProcess.run(at: directory, arguments: ["init"])
        return try await open(directory)
    }
    static func clone(source: String, destination: URL, credential: HTTPSCloneCredential? = nil, sshCredential: NetworkCredential? = nil) async throws -> GitRepository {
        try validateCloneSource(source)
        if credential != nil, URLComponents(string: source)?.scheme?.lowercased() != "https" {
            throw GitError("HTTPS credentials can only be used with an HTTPS clone URL.")
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lease = try credential.map { value in
            guard let sourceURL = URL(string: source) else { throw GitError("HTTPS credentials require a valid HTTPS clone URL.") }
            return try HTTPSCredentialLease(source: sourceURL, credential: value)
        }
        defer { lease?.remove() }
        let sshLease: NetworkCredentialLease?
        if let sshCredential {
            guard credential == nil, case .ssh = sshCredential,
                  let endpoint = RemoteEndpoint.parse(source), endpoint.transport == .ssh else {
                throw GitError("SSH credentials require an SSH clone URL.")
            }
            sshLease = try NetworkCredentialLease(endpoint: endpoint, credential: sshCredential, workingDirectory: destination.deletingLastPathComponent())
        } else { sshLease = nil }
        defer { sshLease?.remove() }
        let authentication = sshLease?.gitArguments ?? lease?.gitArguments ?? NetworkAuthentication.arguments
        // Append to any parent credential scope instead of replacing it.
        _ = try await GitCommandLog.$privateCredentials.withValue(GitCommandLog.privateCredentials + (credential.map { [$0.password] + ($0.username.count >= 4 ? [$0.username] : []) } ?? []) + (sshLease?.privateValues ?? [])) {
            // A plain local path clone discovers the (possibly bare) source
            // in-process, so the parent -c override applies and the local
            // hardlink optimization is kept. A file:// source always goes
            // through upload-pack, which needs the override in the child.
            try await GitProcess.run(at: destination.deletingLastPathComponent(), arguments: authentication + GitProcess.localEndpointArguments(source) + ["clone", "--progress"] + (source.lowercased().hasPrefix("file://") ? GitProcess.localEndpointUploadPackArguments(source) : []) + ["--", source, destination.path], environmentOverrides: sshLease?.environment ?? [:], outputLimitPolicy: .truncateTail)
        }
        return try await open(destination)
    }
    func workflowRevision(_ value: String) async throws -> String {
        guard !value.isEmpty, !value.hasPrefix("-"), !value.contains("\0") else { throw GitError("Invalid revision") }
        return try await GitProcess.run(at: url, arguments: ["rev-parse", "--verify", "--end-of-options", value + "^{commit}"]).text.trimmingCharacters(in: .newlines)
    }
    func workflowRead(_ arguments: [String]) async throws -> String { try await GitProcess.run(at: url, arguments: arguments).text }
    internal func workflowRead(_ arguments: [String], authentication: NetworkAuthentication.CommandOptions,
                      outputLimitPolicy: GitOutputLimitPolicy = .fail) async throws -> String {
        try await GitProcess.run(at: url, arguments: authentication.arguments + arguments,
                                 environmentOverrides: authentication.environment,
                                 outputLimitPolicy: outputLimitPolicy).text
    }
    func setUpstream(branch: String, remoteBranch: String?) async throws {
        guard !branch.isEmpty, !branch.hasPrefix("-"), !branch.contains("\0"), !branch.contains("\n") else { throw GitError("Invalid branch") }
        var args = ["branch"]
        if let remoteBranch {
            guard remoteBranch.hasPrefix("refs/remotes/"), !remoteBranch.contains("\0"), !remoteBranch.contains("\n") else { throw GitError("Invalid remote branch") }
            args.append("--set-upstream-to=" + remoteBranch)
        } else { args.append("--unset-upstream") }
        _ = try await GitProcess.run(at: url, arguments: args + ["--", branch])
    }
    func stopTracking(remoteBranch: String) async throws {
        let output = try await workflowRead(["for-each-ref", "--format=%(refname:short)%09%(upstream)", "refs/heads/"])
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            if fields.count == 2, fields[1] == remoteBranch { try await setUpstream(branch: String(fields[0]), remoteBranch: nil) }
        }
    }
    func compareReferences(_ left: String, _ right: String) async throws -> String {
        let a = try await workflowRevision(left), b = try await workflowRevision(right)
        return try await workflowRead(["diff", "--no-ext-diff", "--no-textconv", "--no-color", a, b, "--"])
    }
    func reflogText() async throws -> String { try await workflowRead(["reflog", "--date=iso", "--all"]) }
    func blameText(path: String, revision: String) async throws -> String {
        try workflowPath(path)
        let hash = try await workflowRevision(revision)
        return try await workflowRead(["blame", "--date=iso", hash, "--", path])
    }
    func interactiveRebase(onto: String, plan: String) async throws -> String {
        let base = try await workflowRevision(onto), head = try await workflowRevision("HEAD")
        var messages: [Int: String] = [:]
        for (index, line) in plan.components(separatedBy: "\n").enumerated() {
            let fields = line.split(separator: " ", maxSplits: 2)
            if fields.count == 3, ["reword", "r"].contains(String(fields[0])) { messages[index] = String(fields[2]) }
        }
        return try await executeRebase(plan: RebasePlan(base: base, head: head, todo: plan), editedTodo: plan, messages: messages, allowExec: false)
    }
    private func workflowShellPath(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }
    func rebaseToolsDirectory() async throws -> URL {
        let path = try await workflowRead(["rev-parse", "--git-path", "auvgit-rebase-tools"]).trimmingCharacters(in: .newlines)
        return path.hasPrefix("/") ? URL(fileURLWithPath: path) : url.appendingPathComponent(path)
    }
    func cleanupRebaseToolsIfFinished() async {
        guard let path = try? await workflowRead(["rev-parse", "--git-path", "rebase-merge"]).trimmingCharacters(in: .newlines) else { return }
        let active = path.hasPrefix("/") ? URL(fileURLWithPath: path) : url.appendingPathComponent(path)
        if !FileManager.default.fileExists(atPath: active.path), let directory = try? await rebaseToolsDirectory() { try? FileManager.default.removeItem(at: directory) }
    }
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
    func workflowPath(_ path: String) throws {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"), !path.split(separator: "/").contains(".."), !path.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) else { throw GitError("Invalid repository path") }
        let target = url.appendingPathComponent(path)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: target.path), attrs[.type] as? FileAttributeType == .typeSymbolicLink { throw GitError("Symbolic link paths are not supported by this operation") }
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath().path
        let root = url.resolvingSymlinksInPath().path
        guard parent == root || parent.hasPrefix(root + "/") else { throw GitError("Path is outside repository") }
    }
    func advancedOperation(_ operation: RepositoryWorkflow, first: String, second: String,
                           credential: NetworkCredential? = nil) async throws -> String {
        func name(_ value: String) throws { guard !value.isEmpty, !value.hasPrefix("-"), !value.contains("\0"), !value.contains("\n") else { throw GitError("Invalid name") } }
        var args: [String]
        switch operation {
        case .rebasePlan:
            return try await generatedRebasePlan(onto: first).todo
        case .interactiveRebase: return try await interactiveRebase(onto: first, plan: second)
        case .stashRename: return try await renameStash(reference: first, message: second)
        case .compare: return try await compareReferences(first, second)
        case .reflog: return try await reflogText()
        case .blame: return try await blameText(path: first, revision: second.isEmpty ? "HEAD" : second)
        case .remoteList: args = ["remote", "-v"]
        case .remoteAdd: try name(first); try name(second); try Self.validateCloneSource(second); args = ["remote", "add", first, second]
        case .remoteRemove: try name(first); args = ["remote", "remove", first]
        case .upstream: try name(first); args = ["branch", "--set-upstream-to=" + first]
        case .trackingBranch: try name(first); try name(second); args = ["switch", "--track", "-c", first, second]
        case .tags: args = ["tag", "-n99"]
        case .tagDelete: try name(first); args = ["tag", "-d", "--", first]
        case .annotatedTag: try name(first); args = ["tag", "-a", first, "-m", second]
        case .aheadBehind: return try await upstreamDivergenceOutput()
        case .pushPreview:
            return try await NetworkAuthentication.withCredential(credential, at: url, endpoint: {
                try await remoteAuthenticationTarget(for: .pushPreview).endpoint
            }) { authentication in
                try await workflowRead(["push", "--dry-run", "--porcelain", "--recurse-submodules=no"],
                                       authentication: authentication)
            }
        case .forcePush: throw GitError("Force push requires a guarded preview. Preview the push again.")
        case .merge: args = ["merge", "--no-edit", try await workflowRevision(first)]
        case .resetSoft, .resetMixed, .resetHard: return try await reset(to: first, mode: operation == .resetSoft ? .soft : operation == .resetMixed ? .mixed : .hard)
        case .mergeContinue: args = ["-c", "core.editor=true", "merge", "--continue"]
        case .mergeAbort: args = ["merge", "--abort"]
        case .rebaseContinue:
            let editor = try await rebaseToolsDirectory().appendingPathComponent("message-editor")
            let result = try await workflowRead(["-c", "core.editor=" + (FileManager.default.fileExists(atPath: editor.path) ? workflowShellPath(editor.path) : "true"), "rebase", "--continue"])
            await cleanupRebaseToolsIfFinished(); return result
        case .rebaseAbort:
            let result = try await workflowRead(["rebase", "--abort"]); await cleanupRebaseToolsIfFinished(); return result
        case .cherryContinue: args = ["-c", "core.editor=true", "cherry-pick", "--continue"]
        case .cherryAbort: args = ["cherry-pick", "--abort"]
        case .revertContinue: args = ["-c", "core.editor=true", "revert", "--continue"]
        case .revertAbort: args = ["revert", "--abort"]
        case .partialStash: let paths = first.split(separator: "\n").map(String.init); guard !paths.isEmpty else { throw GitError("Select at least one path") }; for path in paths { try workflowPath(path) }; args = ["stash", "push", "--include-untracked", "-m", second, "--"] + paths
        case .submodules: args = ["submodule", "status", "--recursive"]
        case .submoduleUpdate:
            // .gitmodules is repository-controlled, so file transport stays
            // blocked unless the user explicitly allowed it in their own
            // configuration; local config alone does not reach the clone
            // child, so forward that explicit opt-in only.
            let fileAllow = try? await workflowRead(["config", "--get", "protocol.file.allow"])
            args = (fileAllow?.trimmingCharacters(in: .whitespacesAndNewlines) == "always"
                    ? ["-c", "protocol.file.allow=always"] : [])
                + ["submodule", "update", "--init", "--recursive"]
        case .submoduleAdd:
            try name(first); try Self.validateCloneSource(first); try workflowPath(second)
            // The user typed this source, so a local path / file URL is a
            // deliberate choice; Git otherwise rejects file transport for
            // submodule clones even when the parent config allows it.
            guard GitProcess.isLocalEndpoint(first) else {
                args = ["submodule", "add", "--", first, second]
                break
            }
            // submodule add has no --upload-pack option, and -c overrides
            // are stripped before the upload-pack grandchild that discovers
            // a bare source. A temporary GIT_CONFIG_GLOBAL (the user's real
            // global config included, then safe.bareRepository relaxed)
            // survives that sanitization for this operation only.
            let globalConfig = try GitProcess.localEndpointGlobalConfig()
            defer { try? FileManager.default.removeItem(at: globalConfig) }
            return try await GitProcess.run(at: url, arguments: [
                "-c", "protocol.file.allow=always", "-c", "safe.bareRepository=all",
                "submodule", "add", "--", first, second
            ], environmentOverrides: ["GIT_CONFIG_GLOBAL": globalConfig.path]).text
        case .lfsStatus: args = ["lfs", "status"]
        case .lfsInstall: args = ["lfs", "install", "--local"]
        case .lfsTrack: try name(first); args = ["lfs", "track", "--", first]
        case .flowStart: try name(first); _ = try await workflowRead(["check-ref-format", "refs/heads/feature/" + first]); args = ["switch", "-c", "feature/" + first, try await workflowRevision(second.isEmpty ? "develop" : second)]
        case .commitTemplate: try name(first); args = ["config", "--local", "commit.template", first]
        case .signingKey: args = ["config", "--local", "user.signingkey", first]
        case .signingEnable: guard ["true", "false"].contains(first) else { throw GitError("Use true or false") }; args = ["config", "--local", "commit.gpgsign", first]
        }
        return try await workflowRead(args)
    }
}
public enum RepositoryWorkflow: String, CaseIterable, Identifiable, Sendable {
    case rebasePlan, interactiveRebase, stashRename, compare, reflog, blame, remoteList, remoteAdd, remoteRemove, upstream, trackingBranch, tags, tagDelete, annotatedTag, aheadBehind, pushPreview, forcePush, merge, resetSoft, resetMixed, resetHard, mergeContinue, mergeAbort, rebaseContinue, rebaseAbort, cherryContinue, cherryAbort, revertContinue, revertAbort, partialStash, submodules, submoduleUpdate, submoduleAdd, lfsStatus, lfsInstall, lfsTrack, flowStart, commitTemplate, signingKey, signingEnable
    public var id: String { rawValue }
    public var writes: Bool { ![Self.rebasePlan, .compare, .reflog, .blame, .remoteList, .tags, .aheadBehind, .pushPreview, .submodules, .lfsStatus].contains(self) }
}

public enum GitResetMode: String, CaseIterable, Sendable { case mixed, soft, hard, keep, merge }
public struct GitResetContext: Equatable, Sendable {
    public let repositoryURL: URL
    public let head: String
    public let reference: String
    public let targetCommit: String?
}
public extension GitRepository {
    func resetContext(for revision: String? = nil) async throws -> GitResetContext {
        for marker in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer"] {
            let path = try await workflowRead(["rev-parse", "--git-path", marker]).trimmingCharacters(in: .newlines)
            let target = path.hasPrefix("/") ? URL(fileURLWithPath: path) : url.appendingPathComponent(path)
            guard !FileManager.default.fileExists(atPath: target.path) else { throw GitError("Finish or abort the active Git operation before resetting") }
        }
        let targetCommit: String?
        if let revision { targetCommit = try await workflowRevision(revision) }
        else { targetCommit = nil }
        return GitResetContext(repositoryURL: url.standardizedFileURL, head: try await workflowRevision("HEAD"), reference: try await workflowRead(["rev-parse", "--symbolic-full-name", "HEAD"]).trimmingCharacters(in: .newlines), targetCommit: targetCommit)
    }
    func reset(to revision: String, mode: GitResetMode, expected: GitResetContext? = nil) async throws -> String {
        let hash = try await workflowRevision(revision)
        let current = try await resetContext()
        if let expected {
            guard expected.repositoryURL == current.repositoryURL, expected.head == current.head, expected.reference == current.reference else {
                throw GitError("Repository or HEAD changed. Reopen the reset confirmation.")
            }
            guard expected.targetCommit == nil || expected.targetCommit == hash else {
                throw GitError("Reset target changed. Reopen the reset confirmation.")
            }
        }
        return try await workflowRead(["reset", "--" + mode.rawValue, hash, "--"])
    }
}
