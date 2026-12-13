import XCTest
@testable import AuvGit
@testable import GitCore

/// Shared opening checks.
extension RepositoryPresentationOpeningTests {
    func checkFilesPublishBeforeMetadata(cached: Bool, cancelAfterPublication: Bool = false) async throws {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = try await repository(directory, "target")
        let backgroundKey = "preferences.backgroundRefresh"
        let previousBackground = UserDefaults.standard.object(forKey: backgroundKey)
        UserDefaults.standard.set(false, forKey: backgroundKey)
        defer {
            if let previousBackground { UserDefaults.standard.set(previousBackground, forKey: backgroundKey) }
            else { UserDefaults.standard.removeObject(forKey: backgroundKey) }
        }
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true)
        defer { store.closeTransientSession() }
        if cached {
            await store.open(target)
            let other = try await repository(directory, "other")
            await store.open(other)
        }
        await store.cancelBackgroundRepositorySync()
        try "new content\n".write(to: target.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        let wrapper = directory.appendingPathComponent("git-wrapper")
        try """
        #!/bin/sh
        for arg in "$@"; do
            if [ "$arg" = "show-ref" ]; then
                touch .git/metadata-blocked
                attempts=0
                while [ ! -f .git/release-metadata ] && [ "$attempts" -lt 500 ]; do
                    sleep 0.01
                    attempts=$((attempts + 1))
                done
            fi
        done
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let key = "auvgit.git.executablePath", previous = UserDefaults.standard.object(forKey: "auvgit.git.executablePath")
        UserDefaults.standard.set(wrapper.path, forKey: key)
        let release = target.appendingPathComponent(".git/release-metadata")
        defer {
            try? Data().write(to: release)
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let started = Date(), opening = try XCTUnwrap(store.requestOpen(target))
        let blocked = target.appendingPathComponent(".git/metadata-blocked")
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: blocked.path), store.files.contains(where: { $0.path == "new.txt" }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: blocked.path), "Exercise a genuinely blocked metadata read")
        XCTAssertEqual(store.repositoryURL?.path, target.path)
        XCTAssertEqual(store.files.map(\.path), ["new.txt"], "Fresh file status must not wait for metadata or history")
        XCTAssertTrue(store.initialWorkspaceSelectionReady)
        XCTAssertTrue(store.isBusy, "Repository writes must remain blocked until opening finishes")
        print("\(cached ? "Cached" : "Cold") opening file publication before metadata: \(Date().timeIntervalSince(started))s")
        if cancelAfterPublication {
            opening.cancel()
            await opening.value
            XCTAssertNil(store.repository)
            XCTAssertNil(store.repositoryURL)
            XCTAssertTrue(store.files.isEmpty)
            XCTAssertFalse(store.isBusy)
            XCTAssertNil(store.error)
            return
        }
        try Data().write(to: release)
        await opening.value
        XCTAssertFalse(store.isBusy)
        XCTAssertNil(store.error)
        XCTAssertEqual(store.commits.first?.subject, "Fixture")
        XCTAssertEqual(store.selectedPaths, ["new.txt"])
    }

    func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    func repository(_ root: URL, _ name: String) async throws -> URL {
        let directory = name.isEmpty ? root : root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = try await GitProcess.run(at: directory, arguments: ["init", "-b", "main"])
        try "base\n".write(to: directory.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        _ = try await GitProcess.run(at: directory, arguments: ["add", "."])
        _ = try await GitProcess.run(at: directory, arguments: ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false", "commit", "-m", "Fixture"])
        return directory
    }

    func checkFirstDiskCachedOpen(diffPath: String) async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await repository(root, "first"), second = try await repository(root, "second")
        try "cached content\n".write(to: second.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        if diffPath != "file.txt" {
            let other = second.appendingPathComponent(diffPath)
            try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("a different file\n".utf8).write(to: other)
        }
        let repo = GitRepository(url: second), cache = RepositoryPresentationCache(directory: root.appendingPathComponent("cache"))
        let files = try await repo.status(), branches = try await repo.branches(), commits = try await repo.log()
        let state = try await repo.changeState(files: files)
        let snapshot = RepositoryPresentationSnapshot(files: files, branches: branches, branch: "main", stashes: [.init(ref: "stash@{0}", subject: "Cached stash")],
            commits: commits, loadedCount: commits.count, observedState: state, historyState: state.history, mainHistoryHead: commits.first?.hash,
            diffText: "cached comparison", diffIdentity: "\(second.path)|workspace|\(diffPath)|false|false",
            diffFilename: "file.txt", diffLeft: "HEAD", diffRight: "Working Tree",
            graphHeadCommitID: commits.first?.hash)
        try await cache.save(snapshot, for: second).value
        try "fresh content\n".write(to: second.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        try "new file\n".write(to: second.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true, presentationCache: cache)
        defer { store.closeTransientSession() }
        await store.open(first)
        let wrapper = root.appendingPathComponent("git-wrapper")
        try """
        #!/bin/sh
        if [ -f .git/block-status ]; then
            for arg in "$@"; do
                if [ "$arg" = "status" ]; then
                    touch .git/status-blocked
                    attempts=0
                    while [ ! -f .git/release-status ] && [ "$attempts" -lt 500 ]; do
                        sleep 0.01
                        attempts=$((attempts + 1))
                    done
                fi
            done
        fi
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        try Data().write(to: second.appendingPathComponent(".git/block-status"))
        let key = "auvgit.git.executablePath", previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(wrapper.path, forKey: key)
        defer {
            try? Data().write(to: second.appendingPathComponent(".git/release-status"))
            if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let start = Date()
        let opening = try XCTUnwrap(store.requestOpen(second))
        while store.repositoryURL?.path != second.path, Date().timeIntervalSince(start) < 0.1 { await Task.yield() }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(store.repositoryURL?.path, second.path)
        XCTAssertLessThan(elapsed, 0.1, "Disk snapshot publication must not wait for Git status")
        XCTAssertEqual(store.files, files); XCTAssertEqual(store.branches, branches); XCTAssertEqual(store.commits, commits)
        XCTAssertEqual(store.graphHeadCommitID, commits.first?.hash)
        let expectedPreview = diffPath == "file.txt" ? "cached comparison" : ""
        XCTAssertEqual(store.stashes, snapshot.stashes); XCTAssertEqual(store.diffText, expectedPreview)
        XCTAssertEqual(store.selectedCommit, commits.first?.hash)
        XCTAssertEqual(store.selectedPaths, ["file.txt"])
        XCTAssertTrue(store.isBusy); XCTAssertFalse(store.canMutateDisplayedDiff)
        let blocked = second.appendingPathComponent(".git/status-blocked"), deadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: blocked.path), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: blocked.path))
        XCTAssertTrue(store.isBusy); XCTAssertEqual(store.diffText, expectedPreview)
        try Data().write(to: second.appendingPathComponent(".git/release-status"))
        await opening.value
        XCTAssertFalse(store.isBusy); XCTAssertNil(store.error)
        XCTAssertTrue(store.files.contains { $0.path == "new.txt" && $0.isUntracked })
        XCTAssertTrue(store.diffText.contains("fresh content"))
        XCTAssertFalse(store.diffText.contains("cached comparison"))
        print("First disk-cached model publication: \(elapsed)s")
    }
}
