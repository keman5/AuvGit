import Foundation
import CoreServices
import GitCore

/// Recursive filesystem events include content changes even when Git status stays M.
final class RepositoryFileObserver {
    struct Changes {
        var paths: Set<String> = []
        var directories: Set<String> = []
        var requiresRescan = false
        mutating func merge(_ other: Self) {
            paths.formUnion(other.paths)
            directories.formUnion(other.directories)
            requiresRescan = requiresRescan || other.requiresRescan
        }
    }
    private var stream: FSEventStreamRef?
    private let changed: (Changes) -> Void
    init(paths: [String], changed: @escaping (Changes) -> Void) {
        self.changed = changed
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let observer = Unmanaged<RepositoryFileObserver>.fromOpaque(info).takeUnretainedValue()
            let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            var changes = Changes()
            for index in 0..<count {
                let path = String(cString: names[index])
                changes.paths.insert(path)
                if flags[index] & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0 { changes.directories.insert(path) }
                let dropped = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
                if flags[index] & FSEventStreamEventFlags(dropped) != 0 { changes.requiresRescan = true }
            }
            observer.changed(changes)
        }
        stream = FSEventStreamCreate(nil, callback, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.05, FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot))
        if let stream { FSEventStreamSetDispatchQueue(stream, .main); if !FSEventStreamStart(stream) { FSEventStreamInvalidate(stream); FSEventStreamRelease(stream); self.stream = nil } }
    }
    deinit { if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) } }
}

/// Unknown paths and dropped events always fall back to a complete check.
enum RepositoryEventScope {
    typealias Scope = (full: Bool, worktree: [String])

    static func classify(_ changes: RepositoryFileObserver.Changes, root: URL, metadata: [String],
                         watchesReflog: Bool = false) -> Scope {
        if changes.requiresRescan { return (true, []) }
        let rootPath = root.standardizedFileURL.path
        var worktree = Set<String>()
        for path in changes.paths {
            if let directory = metadata.first(where: { path == $0 || path.hasPrefix($0 + "/") }) {
                let relative = String(path.dropFirst(directory.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                // Dropping an older stash rewrites its reflog without changing refs/stash.
                if relative == "logs/refs/stash" { return (true, []) }
                if watchesReflog, !relative.hasSuffix(".lock"), relative == "logs" || relative.hasPrefix("logs/") {
                    return (true, [])
                }
                if relative.hasPrefix("objects/") || relative.hasPrefix("logs/") || relative.hasSuffix(".lock") || ["objects", "logs", "FETCH_HEAD", "COMMIT_EDITMSG"].contains(relative) { continue }
                return (true, [])
            }
            guard path.hasPrefix(rootPath + "/") else { return (true, []) }
            let relative = String(path.dropFirst(rootPath.count + 1))
            if relative == ".git" || relative.hasPrefix(".git/") { return (true, []) }
            // A directory rename/deletion can contain tracked descendants even
            // when Git ignores the directory itself.
            if changes.directories.contains(path) { return (true, []) }
            worktree.insert(relative)
        }
        return (false, worktree.sorted())
    }
}

/// The observer and all queued events belong to the same repository lifetime.
@MainActor
final class RepositoryFileRefresh {
    private var observationID = UUID()
    private var setupTask: Task<Void, Never>?
    private var observer: RepositoryFileObserver?
    private var refreshTask: Task<Void, Never>?
    private var pendingChanges: RepositoryFileObserver.Changes?
    private let interval: Duration
    private let clock = ContinuousClock()
    private var lastRefresh: ContinuousClock.Instant?

    init(interval: Duration = .milliseconds(300)) {
        self.interval = interval
    }

    func observe(_ root: URL, isEnabled: @escaping () -> Bool, canRefresh: @escaping () -> Bool,
                 watchesReflog: @escaping () -> Bool,
                 refresh: @escaping (RepositoryEventScope.Scope) async -> Void) {
        stop()
        let id = observationID
        setupTask = Task { [weak self] in
            let repository = GitRepository(url: root)
            async let gitDirectory = repository.workflowRead(["rev-parse", "--absolute-git-dir"])
            async let commonDirectory = repository.commonGitDirectory()
            guard let paths = try? await (gitDirectory, commonDirectory), let self,
                  !Task.isCancelled, self.observationID == id else { return }
            let gitPath = paths.0.trimmingCharacters(in: .newlines)
            let metadata = Set([gitPath, paths.1.path]).sorted { $0.count > $1.count }
            self.observer = RepositoryFileObserver(paths: Array(Set([root.path] + metadata))) { [weak self] changes in
                Task { @MainActor [weak self] in
                    guard let self, self.observationID == id, isEnabled() else { return }
                    self.enqueue(changes, canRefresh: { isEnabled() && canRefresh() }) { changes in
                        await refresh(RepositoryEventScope.classify(changes, root: root, metadata: metadata,
                                                                   watchesReflog: watchesReflog()))
                    }
                }
            }
        }
    }

    func enqueue(_ changes: RepositoryFileObserver.Changes, canRefresh: @escaping () -> Bool,
                 refresh: @escaping (RepositoryFileObserver.Changes) async -> Void) {
        if pendingChanges == nil { pendingChanges = changes }
        else { pendingChanges?.merge(changes) }
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.pendingChanges != nil {
                if let lastRefresh = self.lastRefresh {
                    do { try await self.clock.sleep(until: lastRefresh.advanced(by: self.interval)) }
                    catch { return }
                }
                guard !Task.isCancelled, let changes = self.pendingChanges else { return }
                // Busy paths do not all refresh afterwards (preflight
                // cancellation, tag preview, authentication prompts), so
                // defer the merged changes instead of dropping them.
                guard canRefresh() else {
                    do { try await self.clock.sleep(for: max(self.interval, .milliseconds(10))) }
                    catch { return }
                    continue
                }
                self.pendingChanges = nil
                self.markRefreshed()
                await refresh(changes)
            }
            if !Task.isCancelled { self.refreshTask = nil }
        }
    }

    func markRefreshed() { lastRefresh = clock.now }

    func pause() {
        refreshTask?.cancel()
        refreshTask = nil
        pendingChanges = nil
    }

    func stop() {
        observationID = UUID()
        setupTask?.cancel()
        setupTask = nil
        observer = nil
        pause()
    }
}
