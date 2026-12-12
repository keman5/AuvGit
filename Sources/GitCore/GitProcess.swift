import Foundation
import Darwin

public struct GitError: LocalizedError, Sendable {
    public let message: String
    public let exitCode: Int32?
    /// Captured output prefix retained when the full output exceeded the
    /// capture limit, so the operation log keeps the beginning of it.
    public let capturedOutput: String?
    public var errorDescription: String? { message }
    public var isOutsideRepository: Bool { exitCode == 128 && message.hasPrefix("fatal: not a git repository (or any of the parent directories):") }
    public init(_ message: String, exitCode: Int32? = nil, capturedOutput: String? = nil) {
        self.exitCode = exitCode
        self.capturedOutput = capturedOutput
        self.message = message.replacingOccurrences(of: #"(https?://)[^/\s@]+@"#, with: "$1[redacted]@", options: .regularExpression)
    }
}
struct GitOutput: Sendable {
    let data: Data; let error: String; let code: Int32
    var truncated = false
    var text: String { String(decoding: data, as: UTF8.self) }
}
/// Read commands need complete output; network writes only display it, so a
/// huge progress/hook stream must not turn a successful push into a failure.
enum GitOutputLimitPolicy: Sendable { case fail, truncateTail }
private final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    private var overflow = false
    private var truncated = false
    private var prefixComplete = false
    private let policy: GitOutputLimitPolicy
    init(policy: GitOutputLimitPolicy = .fail) { self.policy = policy }
    var completedPrefix: Bool { lock.lock(); defer { lock.unlock() }; return prefixComplete }
    func read(_ handle: FileHandle, onChunk: (@Sendable (String) -> Void)? = nil, prefixBytes: Int? = nil) {
        defer { try? handle.close() }
        while true {
            let chunk = prefixBytes.map { handle.readData(ofLength: max(1, $0 - bytes.count)) } ?? handle.availableData
            if chunk.isEmpty { break }
            lock.lock()
            switch policy {
            case .fail:
                let remaining = max(0, 32 * 1024 * 1024 - bytes.count)
                bytes.append(chunk.prefix(remaining))
                if chunk.count > remaining { overflow = true }
            case .truncateTail:
                bytes.append(chunk)
                if bytes.count > 4 * 1024 * 1024 {
                    bytes = Data(bytes.suffix(1024 * 1024))
                    truncated = true
                }
            }
            lock.unlock()
            onChunk?(String(decoding: chunk, as: UTF8.self))
            if let prefixBytes, bytes.count >= prefixBytes {
                lock.lock(); prefixComplete = true; lock.unlock()
                return
            }
        }
    }
    func result() -> (Data, Bool, Bool) { lock.lock(); defer { lock.unlock() }; return (bytes, overflow, truncated) }
}
enum GitProcess {
    private static let workers = DispatchQueue(label: "AuvGit.GitProcess", attributes: .concurrent)
    static var defaultSSHCommand: String { "ssh -oBatchMode=yes" + SSHHostKeyTrust.sshOptions }
    /// A pinned endpoint the user explicitly confirmed (first push, branch
    /// deletion, force push, a typed clone/submodule source) may be a local
    /// bare repository. Reaching it spawns receive-pack/upload-pack, which
    /// discovers the bare repository implicitly, and a user's
    /// `safe.bareRepository=explicit` hardening rejects that.
    ///
    /// A plain `-c safe.bareRepository=all` on the parent command does NOT
    /// fix this: Git strips GIT_CONFIG_PARAMETERS (and GIT_CONFIG_COUNT /
    /// GIT_DIR) from the environment of local transport children, so the
    /// override never reaches the process doing the discovery. Pushing by
    /// remote name has the same problem; no GIT_DIR is passed either.
    ///
    /// Instead the override is given directly to the pack process through
    /// --receive-pack/--upload-pack. Command scope is protected
    /// configuration, so it overrides a global/system `explicit` for that
    /// one confirmed local endpoint only. These options must never be added
    /// for a non-local endpoint: over SSH the command would run on the
    /// server. Ordinary fetch/push/pull and background fetch deliberately
    /// do not relax the setting; their destination comes from repository
    /// configuration rather than a confirmed, pinned endpoint.
    static func isLocalEndpoint(_ endpoint: String) -> Bool {
        if endpoint.lowercased().hasPrefix("file://") { return true }
        if endpoint.contains("://") { return false }
        // scp-like user@host:path / host:path is SSH, not a local path. A
        // colon after a slash (./a:b, /tmp/a:b) is a local path.
        if let colon = endpoint.firstIndex(of: ":"),
           !endpoint[..<colon].contains("/") { return false }
        return !endpoint.isEmpty
    }
    /// Parent-process override only, for commands that discover the local
    /// source themselves (plain-path clone's local optimization, submodule
    /// add's clone child). It does not reach transport children; use the
    /// pack arguments below for those.
    static func localEndpointArguments(_ endpoint: String) -> [String] {
        isLocalEndpoint(endpoint) ? ["-c", "safe.bareRepository=all"] : []
    }
    private static func packArguments(_ endpoint: String, option: String, pack: String) -> [String] {
        guard isLocalEndpoint(endpoint) else { return [] }
        // Git runs this through a shell and appends the quoted endpoint
        // path, so the executable path must be shell-quoted. Use the same
        // Git the parent command runs, not whatever PATH resolves to.
        let executable = "'" + GitRuntimePreferences.shared.executablePath
            .replacingOccurrences(of: "'", with: "'\\''") + "'"
        return [option + "=" + executable + " -c safe.bareRepository=all " + pack]
    }
    /// Insert after the `push` subcommand.
    static func localEndpointReceivePackArguments(_ endpoint: String) -> [String] {
        packArguments(endpoint, option: "--receive-pack", pack: "receive-pack")
    }
    /// Insert after the `ls-remote`/`fetch`/`clone` subcommand.
    static func localEndpointUploadPackArguments(_ endpoint: String) -> [String] {
        packArguments(endpoint, option: "--upload-pack", pack: "upload-pack")
    }
    /// A temporary global config that includes the user's real global
    /// config and then relaxes safe.bareRepository, for commands with no
    /// pack option whose transport grandchild still needs the override
    /// (submodule add). GIT_CONFIG_GLOBAL survives transport environment
    /// sanitization, unlike -c/GIT_CONFIG_COUNT. The caller owns deleting
    /// the returned file. Only for a user-typed local source.
    static func localEndpointGlobalConfig() throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        var includes: [String] = []
        if let configured = environment["GIT_CONFIG_GLOBAL"] {
            if !configured.isEmpty, configured != "/dev/null" { includes = [configured] }
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let xdg = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
                ?? home.appendingPathComponent(".config")
            // Git reads the XDG file first, then ~/.gitconfig.
            for candidate in [xdg.appendingPathComponent("git/config"),
                              home.appendingPathComponent(".gitconfig")]
            where FileManager.default.fileExists(atPath: candidate.path) {
                includes.append(candidate.path)
            }
        }
        func quoted(_ path: String) -> String {
            "\"" + path.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        // Includes are processed inline, so the safe setting after them
        // wins over an `explicit` in the user's global config while every
        // other global setting is preserved.
        let contents = includes.map { "[include]\n\tpath = " + quoted($0) + "\n" }.joined()
            + "[safe]\n\tbareRepository = all\n"
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("auvgit-global-" + UUID().uuidString + ".gitconfig")
        guard FileManager.default.createFile(atPath: file.path, contents: Data(contents.utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw GitError("Cannot create a temporary Git configuration.")
        }
        return file
    }
    /// True when `directory` itself is a bare repository layout (HEAD,
    /// objects/, refs/, and no .git entry). Commands run there were aimed
    /// at that repository explicitly, so implicit bare discovery is the
    /// intended operation, not an embedded-repository accident.
    static func isBareRepositoryDirectory(_ directory: URL) -> Bool {
        let files = FileManager.default
        func isDirectory(_ name: String) -> Bool {
            var directoryFlag: ObjCBool = false
            return files.fileExists(atPath: directory.appendingPathComponent(name).path, isDirectory: &directoryFlag)
                && directoryFlag.boolValue
        }
        return !files.fileExists(atPath: directory.appendingPathComponent(".git").path)
            && files.fileExists(atPath: directory.appendingPathComponent("HEAD").path)
            && isDirectory("objects") && isDirectory("refs")
    }
    static func run(at directory: URL, arguments: [String], allowedCodes: Set<Int32> = [0], timeout: TimeInterval? = nil, executable: String? = nil, progress: (@Sendable (String) -> Void)? = nil, outputFile: URL? = nil, outputPrefixBytes: Int? = nil, inputFile: URL? = nil, literalPathspecs: Bool = true, environmentOverrides: [String: String] = [:], noninteractive: Bool = false, sshCommand: String? = nil, outputLimitPolicy: GitOutputLimitPolicy = .fail, logOutputDescription: String? = nil) async throws -> GitOutput {
        let cancellation = SubprocessCancellation()
        let started = Date()
        let commandExecutable = executable ?? GitRuntimePreferences.shared.executablePath
        let preferences = GitRuntimePreferences.shared
        let proxyArguments = preferences.proxyMode == "inherit" ? [] : ["-c", "http.proxy=" + (preferences.proxyMode == "manual" ? preferences.proxyURL : "")]
        // Command-executing transports are never needed by the GUI; a pasted
        // URL or an untrusted repository config must not upgrade them to code
        // execution, including during automatic background fetch.
        let transportArguments = ["-c", "protocol.ext.allow=never", "-c", "protocol.fd.allow=never"]
        // A command aimed directly at a bare repository directory must not
        // be rejected by safe.bareRepository=explicit implicit-discovery
        // hardening; the directory was chosen explicitly. Scoped to this
        // one command, and only when the target itself is bare layout.
        let bareArguments = isBareRepositoryDirectory(directory) ? ["-c", "safe.bareRepository=all"] : []
        let actualArguments = ["--no-pager"] + transportArguments + bareArguments + proxyArguments + arguments
        let logCommand = !GitCommandLog.suppressRoutineReads
        let operationProgress = logCommand ? GitCommandLog.progress : nil
        let privateCredentials = GitCommandLog.privateCredentials
        let lines = operationProgress.map(ProgressLines.init)
        defer { lines?.finish() }
        let command = arguments.enumerated().first { index, argument in
            !argument.hasPrefix("-") && (index == 0 || arguments[index - 1] != "-c")
        }?.element ?? "git"
        operationProgress?(NetworkProgress(message: "git " + GitCommandLog.redact(command), fraction: nil))
        // Buffer streamed progress so a credential split across pipe chunks
        // is redacted as a whole before it reaches any progress consumer.
        let progressBuffer = RedactingChunkBuffer(credentials: privateCredentials)
        let emitProgress: @Sendable (String) -> Void = { safeChunk in
            guard !safeChunk.isEmpty else { return }
            progress?(safeChunk)
            if !["config", "credential", "diff", "show", "log"].contains(command) { lines?.accept(safeChunk) }
        }
        let streamedProgress: @Sendable (String) -> Void = { chunk in
            emitProgress(progressBuffer.accept(chunk))
        }
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let qos: DispatchQoS = Task.currentPriority >= .userInitiated ? .userInitiated : .utility
                // Waiting for the process and its pipes blocks. Keep that work off Swift's cooperative executor.
                let result: GitOutput = try await withCheckedThrowingContinuation { continuation in
                    workers.async(qos: qos) {
                        continuation.resume(with: Result {
                            try runBlocking(at: directory, arguments: actualArguments, allowedCodes: allowedCodes,
                                timeout: timeout ?? GitRuntimePreferences.shared.timeout, executable: commandExecutable,
                                progress: streamedProgress, outputFile: outputFile, outputPrefixBytes: outputPrefixBytes,
                                inputFile: inputFile, literalPathspecs: literalPathspecs, environmentOverrides: environmentOverrides,
                                noninteractive: noninteractive, sshCommand: sshCommand,
                                outputLimitPolicy: outputLimitPolicy, cancellation: cancellation)
                        })
                    }
                }
                emitProgress(progressBuffer.flush())
                if logCommand {
                    let loggedOutput: String
                    if let outputFile {
                        let size = (try? FileManager.default.attributesOfItem(atPath: outputFile.path)[.size] as? NSNumber)?.intValue ?? 0
                        loggedOutput = "[output written to file: \(logOutputDescription ?? outputFile.lastPathComponent) (\(size) bytes)]"
                            + (result.error.isEmpty ? "" : "\n" + result.error)
                    } else {
                        loggedOutput = result.text + "\n" + result.error
                    }
                    GitCommandLog.record(directory: directory, executable: commandExecutable, arguments: actualArguments, output: loggedOutput, error: nil, exitCode: result.code, started: started, expectedNonZeroExit: allowedCodes != [0])
                }
                return result
            } catch {
                emitProgress(progressBuffer.flush())
                let wasCancelled = error is CancellationError
                if logCommand {
                    GitCommandLog.record(directory: directory, executable: commandExecutable, arguments: actualArguments,
                        output: (error as? GitError)?.capturedOutput ?? "",
                        error: wasCancelled ? nil : error.localizedDescription,
                        exitCode: (error as? GitError)?.exitCode, started: started,
                        cancelled: wasCancelled, expectedNonZeroExit: allowedCodes != [0])
                }
                if !GitCommandLog.privateCredentials.isEmpty, !wasCancelled {
                    if let gitError = error as? GitError {
                        throw GitError(GitCommandLog.redact(gitError.message), exitCode: gitError.exitCode,
                                       capturedOutput: gitError.capturedOutput.map(GitCommandLog.redact))
                    }
                    let redacted = GitCommandLog.redact(error.localizedDescription)
                    if redacted != error.localizedDescription { throw GitError(redacted) }
                }
                throw error
            }
        } onCancel: { cancellation.cancel() }
    }
    static func runToFile(at directory: URL, arguments: [String], outputFile: URL) async throws {
        try Task.checkCancellation()
        var existing = stat()
        if lstat(outputFile.path, &existing) == 0 { throw GitError("Streaming export destination already exists.") }

        let stagingDirectory = outputFile.deletingLastPathComponent()
            .appendingPathComponent(".auvgit-export-" + UUID().uuidString, isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: stagingDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: stagingDirectory) }

        let partial = stagingDirectory.appendingPathComponent("output")
        _ = try await run(at: directory, arguments: arguments, outputFile: partial, logOutputDescription: outputFile.lastPathComponent)
        try Task.checkCancellation()
        guard renamex_np(partial.path, outputFile.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw GitError("Streaming export destination already exists.") }
            throw GitError("Cannot create streaming export file.")
        }
    }
    private static func runBlocking(at directory: URL, arguments: [String], allowedCodes: Set<Int32>, timeout: TimeInterval?, executable: String, progress: (@Sendable (String) -> Void)?, outputFile: URL?, outputPrefixBytes: Int?, inputFile: URL?, literalPathspecs: Bool, environmentOverrides: [String: String], noninteractive: Bool, sshCommand: String?, outputLimitPolicy: GitOutputLimitPolicy, cancellation: SubprocessCancellation) throws -> GitOutput {
        let prefixLimit = outputPrefixBytes.map { min(32 * 1024 * 1024, max(1, $0)) }
        if cancellation.isCancelled { throw CancellationError() }
        var environment = GitRuntimePreferences.shared.environment(ProcessInfo.processInfo.environment)
        for (key, value) in environmentOverrides { environment[key] = value }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_LITERAL_PATHSPECS"] = literalPathspecs ? "1" : nil
        // Reuse explicitly configured GUI authentication providers when inherited.
        // The fallback keeps unattended commands from opening an interactive prompt.
        if environment["GIT_ASKPASS"] == nil { environment["GIT_ASKPASS"] = "/usr/bin/false" }
        if environment["SSH_ASKPASS"] == nil { environment["SSH_ASKPASS"] = "/usr/bin/false" }
        if environment["GIT_SSH_COMMAND"] == nil { environment["GIT_SSH_COMMAND"] = defaultSSHCommand }
        if noninteractive {
            environment["GIT_ASKPASS"] = "/usr/bin/false"
            environment["SSH_ASKPASS"] = "/usr/bin/false"
            environment["SSH_ASKPASS_REQUIRE"] = "never"
            environment["GCM_INTERACTIVE"] = "Never"
        }
        if let sshCommand { environment["GIT_SSH_COMMAND"] = sshCommand }
        var searchPaths = (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").components(separatedBy: ":")
        for path in ["/opt/homebrew/bin", "/usr/local/bin"] where !searchPaths.contains(path) { searchPaths.append(path) }
        environment["PATH"] = searchPaths.joined(separator: ":"); environment["LC_ALL"] = "C"
        var destinationFD: Int32 = -1
        if let outputFile {
            destinationFD = Darwin.open(outputFile.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard destinationFD >= 0 else { throw GitError("Cannot create streaming export file.") }
        }
        defer { if destinationFD >= 0 { close(destinationFD) } }
        var stdoutFD = [Int32](repeating: 0, count: 2), stderrFD = [Int32](repeating: 0, count: 2)
        guard Darwin.pipe(&stdoutFD) == 0 else { throw GitError("Cannot create Git output pipe.") }
        guard Darwin.pipe(&stderrFD) == 0 else { close(stdoutFD[0]); close(stdoutFD[1]); throw GitError("Cannot create Git error pipe.") }
        let pid: pid_t
        do {
            pid = try Subprocess.start(executable: executable, arguments: arguments, directory: directory,
                environment: environment, input: inputFile, stdout: destinationFD >= 0 ? destinationFD : stdoutFD[1],
                stderr: stderrFD[1], cancellation: cancellation)
        } catch {
            for fd in stdoutFD + stderrFD { close(fd) }
            if case SubprocessError.start(let code) = error {
                throw GitError("Cannot start Git: \(String(cString: strerror(code))).")
            }
            throw error
        }
        close(stdoutFD[1]); close(stderrFD[1])

        let out = Capture(policy: outputLimitPolicy), err = Capture(policy: outputLimitPolicy), readers = DispatchGroup()
        let stdoutHandle = FileHandle(fileDescriptor: stdoutFD[0], closeOnDealloc: true)
        let stderrHandle = FileHandle(fileDescriptor: stderrFD[0], closeOnDealloc: true)
        readers.enter()
        DispatchQueue.global().async { out.read(stdoutHandle, prefixBytes: prefixLimit); readers.leave() }
        readers.enter()
        DispatchQueue.global().async { err.read(stderrHandle, onChunk: progress); readers.leave() }
        let exit: SubprocessExit
        do {
            exit = try Subprocess.wait(for: pid, timeout: timeout, cancellation: cancellation, readers: readers,
                                       stopWhen: { out.completedPrefix })
        } catch SubprocessError.wait(let code) {
            throw GitError("Cannot wait for Git: \(String(cString: strerror(code))).")
        } catch SubprocessError.reap(let code) {
            throw GitError("Cannot collect Git exit status: \(String(cString: strerror(code))).")
        } catch SubprocessError.retainedOutput {
            throw GitError("Git exited but an external helper kept its output stream open.")
        } catch SubprocessError.timedOut {
            throw GitError("Git operation timed out after \(Int(timeout ?? 0)) seconds.")
        }
        let (data, oversized, outTruncated) = out.result(), (errorData, errorOversized, errTruncated) = err.result()
        if oversized || errorOversized {
            // Keep the captured beginning for the log instead of discarding
            // everything that was read before the limit tripped.
            let prefix = [String(decoding: data.prefix(1024 * 1024), as: UTF8.self),
                          String(decoding: errorData.prefix(1024 * 1024), as: UTF8.self)]
                .filter { !$0.isEmpty }.joined(separator: "\n")
            throw GitError("Git output exceeds the 32 MB display limit.",
                           capturedOutput: prefix + "\n[output truncated at capture limit]")
        }
        let code = exit.signal == 0 ? exit.code : 128 + exit.signal
        let truncated = outTruncated || errTruncated
        var errorText = String(decoding: errorData, as: UTF8.self)
        if truncated { errorText += "\n[Output truncated; only the last part is shown.]" }
        let output = GitOutput(data: data, error: errorText, code: code, truncated: truncated)
        let prefixFinished = out.completedPrefix && [Int32(0), 128 + SIGTERM, 128 + SIGPIPE, 128 + SIGKILL].contains(code)
        if !allowedCodes.contains(code), output.error.contains("git-lfs"), output.error.contains("not found") || output.error.contains("No such file") {
            throw GitError("Git LFS is required by this repository but git-lfs was not found. Install Git LFS or add its executable directory to PATH, then reopen AuvGit.")
        }
        if !allowedCodes.contains(code) && !prefixFinished {
            // Porcelain commands (including push) also report rejection details on stdout.
            let diagnostics = [output.error, output.text]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw GitError(diagnostics.isEmpty ? "Git command failed (\(code))." : diagnostics, exitCode: code)
        }
        return output
    }
}
