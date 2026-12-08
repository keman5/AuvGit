import Foundation
import Darwin

public struct GitError: LocalizedError, Sendable {
    public let message: String
    public let exitCode: Int32?
    public var errorDescription: String? { message }
    public var isOutsideRepository: Bool { exitCode == 128 && message.hasPrefix("fatal: not a git repository (or any of the parent directories):") }
    public init(_ message: String, exitCode: Int32? = nil) {
        self.exitCode = exitCode
        self.message = message.replacingOccurrences(of: #"(https?://)[^/\s@]+@"#, with: "$1[redacted]@", options: .regularExpression)
    }
}
struct GitOutput: Sendable {
    let data: Data; let error: String; let code: Int32
    var text: String { String(decoding: data, as: UTF8.self) }
}
private final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    private var overflow = false
    private var prefixComplete = false
    var completedPrefix: Bool { lock.lock(); defer { lock.unlock() }; return prefixComplete }
    func read(_ handle: FileHandle, onChunk: (@Sendable (String) -> Void)? = nil, prefixBytes: Int? = nil) {
        defer { try? handle.close() }
        while true {
            let chunk = prefixBytes.map { handle.readData(ofLength: max(1, $0 - bytes.count)) } ?? handle.availableData
            if chunk.isEmpty { break }
            lock.lock()
            let remaining = max(0, 32 * 1024 * 1024 - bytes.count)
            bytes.append(chunk.prefix(remaining))
            if chunk.count > remaining { overflow = true }
            lock.unlock()
            onChunk?(String(decoding: chunk, as: UTF8.self))
            if let prefixBytes, bytes.count >= prefixBytes {
                lock.lock(); prefixComplete = true; lock.unlock()
                return
            }
        }
    }
    func result() -> (Data, Bool) { lock.lock(); defer { lock.unlock() }; return (bytes, overflow) }
}
enum GitProcess {
    private static let workers = DispatchQueue(label: "AuvGit.GitProcess", attributes: .concurrent)
    static let defaultSSHCommand = "ssh -oBatchMode=yes"
    static func run(at directory: URL, arguments: [String], allowedCodes: Set<Int32> = [0], timeout: TimeInterval? = nil, executable: String? = nil, progress: (@Sendable (String) -> Void)? = nil, outputFile: URL? = nil, outputPrefixBytes: Int? = nil, inputFile: URL? = nil, literalPathspecs: Bool = true, environmentOverrides: [String: String] = [:], noninteractive: Bool = false, sshCommand: String? = nil) async throws -> GitOutput {
        let cancellation = SubprocessCancellation()
        let started = Date()
        let commandExecutable = executable ?? GitRuntimePreferences.shared.executablePath
        let preferences = GitRuntimePreferences.shared
        let proxyArguments = preferences.proxyMode == "inherit" ? [] : ["-c", "http.proxy=" + (preferences.proxyMode == "manual" ? preferences.proxyURL : "")]
        let actualArguments = ["--no-pager"] + proxyArguments + arguments
        let logCommand = !GitCommandLog.suppressRoutineReads
        let operationProgress = logCommand ? GitCommandLog.progress : nil
        let privateCredentials = GitCommandLog.privateCredentials
        let lines = operationProgress.map(ProgressLines.init)
        defer { lines?.finish() }
        let command = arguments.enumerated().first { index, argument in
            !argument.hasPrefix("-") && (index == 0 || arguments[index - 1] != "-c")
        }?.element ?? "git"
        operationProgress?(NetworkProgress(message: "git " + GitCommandLog.redact(command), fraction: nil))
        let streamedProgress: @Sendable (String) -> Void = { chunk in
            let safeChunk = GitCommandLog.redact(chunk, credentials: privateCredentials)
            progress?(safeChunk)
            if !["config", "credential", "diff", "show", "log"].contains(command) { lines?.accept(safeChunk) }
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
                                noninteractive: noninteractive, sshCommand: sshCommand, cancellation: cancellation)
                        })
                    }
                }
                if logCommand { GitCommandLog.record(directory: directory, executable: commandExecutable, arguments: actualArguments, output: result.text + "\n" + result.error, error: nil, exitCode: result.code, started: started) }
                return result
            } catch {
                if logCommand { GitCommandLog.record(directory: directory, executable: commandExecutable, arguments: actualArguments, output: "", error: error.localizedDescription, exitCode: (error as? GitError)?.exitCode, started: started) }
                if !GitCommandLog.privateCredentials.isEmpty, let gitError = error as? GitError {
                    throw GitError(GitCommandLog.redact(gitError.message), exitCode: gitError.exitCode)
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
        _ = try await run(at: directory, arguments: arguments, outputFile: partial)
        try Task.checkCancellation()
        guard renamex_np(partial.path, outputFile.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw GitError("Streaming export destination already exists.") }
            throw GitError("Cannot create streaming export file.")
        }
    }
    private static func runBlocking(at directory: URL, arguments: [String], allowedCodes: Set<Int32>, timeout: TimeInterval?, executable: String, progress: (@Sendable (String) -> Void)?, outputFile: URL?, outputPrefixBytes: Int?, inputFile: URL?, literalPathspecs: Bool, environmentOverrides: [String: String], noninteractive: Bool, sshCommand: String?, cancellation: SubprocessCancellation) throws -> GitOutput {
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

        let out = Capture(), err = Capture(), readers = DispatchGroup()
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
        let (data, oversized) = out.result(), (errorData, errorOversized) = err.result()
        if oversized || errorOversized { throw GitError("Git output exceeds the 32 MB display limit.") }
        let code = exit.signal == 0 ? exit.code : 128 + exit.signal
        let output = GitOutput(data: data, error: String(decoding: errorData, as: UTF8.self), code: code)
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
