import Foundation
import Darwin

enum SubprocessError: Error {
    case start(Int32)
    case wait(Int32)
    case reap(Int32)
    case retainedOutput
    case timedOut
}

struct SubprocessExit {
    let status: Int32
    var signal: Int32 { status & 0x7f }
    var code: Int32 { (status >> 8) & 0xff }
}

final class SubprocessCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var cancelled = false
    func cancel() {
        lock.lock(); cancelled = true
        if pid > 0 { kill(-pid, SIGTERM) }
        lock.unlock()
    }
    func install(_ value: pid_t) { lock.lock(); pid = value; if cancelled { kill(-pid, SIGTERM) }; lock.unlock() }
    func finish() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pid = 0
        return cancelled
    }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}


enum Subprocess {
    static func start(executable: String, arguments: [String], directory: URL,
                      environment: [String: String], input: URL?,
                      stdout: Int32? = nil, stderr: Int32? = nil,
                      cancellation: SubprocessCancellation) throws -> pid_t {
        if cancellation.isCancelled { throw CancellationError() }
        func check(_ code: Int32) throws {
            if code != 0 { throw SubprocessError.start(code) }
        }

        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }

        try check(posix_spawn_file_actions_addchdir_np(&actions, directory.path))
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, input?.path ?? "/dev/null", O_RDONLY, 0))
        if let stdout { try check(posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO)) }
        else { try check(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)) }
        if let stderr { try check(posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO)) }
        else { try check(posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)) }

        // Create the process group before exec and unblock signals inherited from GUI worker threads.
        var signalMask = sigset_t()
        sigemptyset(&signalMask)
        try check(posix_spawnattr_setsigmask(&attributes, &signalMask))
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK)))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let env = environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer {
            argv.compactMap { $0 }.forEach { free($0) }
            env.compactMap { $0 }.forEach { free($0) }
        }
        guard !argv.dropLast().contains(nil), !env.dropLast().contains(nil) else { throw SubprocessError.start(ENOMEM) }

        var pid: pid_t = 0
        let result = argv.withUnsafeBufferPointer { argv in
            env.withUnsafeBufferPointer { env in
                posix_spawn(&pid, executable, &actions, &attributes,
                            UnsafeMutablePointer(mutating: argv.baseAddress!),
                            UnsafeMutablePointer(mutating: env.baseAddress!))
            }
        }
        try check(result)
        cancellation.install(pid)
        return pid
    }

    static func wait(for pid: pid_t, timeout: TimeInterval?, cancellation: SubprocessCancellation,
                     readers: DispatchGroup? = nil, stopWhen: () -> Bool = { false }) throws -> SubprocessExit {
        let exited = DispatchSemaphore(value: 0)
        let exitSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        exitSource.setEventHandler { exited.signal() }
        exitSource.resume()
        defer { exitSource.cancel() }

        let deadline = timeout.map { DispatchTime.now() + $0 }
        var stopStarted: DispatchTime?
        var timedOut = false
        var waitFailure: Int32?
        while true {
            var info = siginfo_t()
            let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            if result == -1 {
                if errno == EINTR { continue }
                waitFailure = errno
                break
            }
            if info.si_pid == pid { break }
            let now = DispatchTime.now()
            if !stopWhen(), let deadline, now >= deadline { timedOut = true }
            if cancellation.isCancelled || timedOut || stopWhen() {
                if let stopStarted {
                    if now >= stopStarted + 0.5 { kill(-pid, SIGKILL) }
                } else {
                    stopStarted = now
                    kill(-pid, SIGTERM)
                }
            }
            _ = exited.wait(timeout: .now() + 0.02)
        }

        // Retain the exited leader until all process-group signalling has finished.
        if cancellation.isCancelled || timedOut || stopWhen() || (waitFailure != nil && waitFailure != ECHILD) {
            kill(-pid, SIGKILL)
        }
        let retainedOutput = readers?.wait(timeout: .now() + 2) == .timedOut
        if retainedOutput {
            kill(-pid, SIGKILL)
            _ = readers?.wait(timeout: .now() + 1)
        }
        let cancelled = cancellation.finish()
        if cancelled { kill(-pid, SIGKILL) }
        var status: Int32 = 0
        var reap: pid_t
        repeat { reap = waitpid(pid, &status, 0) } while reap == -1 && errno == EINTR
        if let waitFailure { throw SubprocessError.wait(waitFailure) }
        if reap == -1 { throw SubprocessError.reap(errno) }
        if retainedOutput { throw SubprocessError.retainedOutput }
        let exit = SubprocessExit(status: status)
        // The leader already succeeded (for example a push was accepted)
        // before cancellation/timeout could stop it; report that success
        // instead of inviting a duplicate retry.
        if exit.signal == 0, exit.code == 0, !stopWhen() { return exit }
        if cancelled { throw CancellationError() }
        if timedOut { throw SubprocessError.timedOut }
        return exit
    }
}
