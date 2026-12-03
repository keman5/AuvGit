import XCTest
@testable import AuvGit
@testable import GitCore

@MainActor
final class RepositoryPresentationOpeningTests: XCTestCase {
    func testColdOpeningPublishesFilesBeforeBlockedMetadata() async throws {
        try await checkFilesPublishBeforeMetadata(cached: false)
    }

    func testCachedOpeningPublishesFreshFilesBeforeBlockedMetadata() async throws {
        try await checkFilesPublishBeforeMetadata(cached: true)
    }

    func testCancellingColdOpeningAfterFilePublicationRestoresEmptyPanel() async throws {
        try await checkFilesPublishBeforeMetadata(cached: false, cancelAfterPublication: true)
    }

    func testBackgroundPreparationDoesNotReplaceCurrentTreeWithSavedTree() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await repository(root, "first"), second = try await repository(root, "second")
        let cache = RepositoryPresentationCache(directory: root.appendingPathComponent("cache"))
        let target = GitRepository(url: second)
        let oldTree = try await target.workspaceTree()
        try await cache.save(RepositoryPresentationSnapshot(tree: oldTree), for: second).value
        try Data().write(to: second.appendingPathComponent("fresh.txt"))
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true, presentationCache: cache)
        defer { store.closeTransientSession() }
        await store.open(first)
        store.sidebarState.recentPaths = [first.path, second.path]
        WorkspaceTreeCache.shared.store(try await target.workspaceTree(), for: second.path)

        let preparation = try XCTUnwrap(store.prepareRecentProjects())
        await preparation.value
        XCTAssertEqual(WorkspaceTreeCache.shared.nodes(for: second.path)?.map(\.path), ["file.txt", "fresh.txt"])
    }

    func testBackgroundPreparationDoesNotPublishTreeAfterProjectRemoval() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await repository(root, "first"), second = try await repository(root, "second")
        let cache = RepositoryPresentationCache(directory: root.appendingPathComponent("cache"))
        try await cache.save(RepositoryPresentationSnapshot(diffText: "cached diff", diffIdentity: "cached"), for: second).value
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true, presentationCache: cache)
        defer { store.closeTransientSession() }
        await store.open(first)
        store.sidebarState.recentPaths = [first.path, second.path]
        await store.cancelBackgroundRepositorySync()
        let wrapper = root.appendingPathComponent("git-wrapper")
        try """
        #!/bin/sh
        case " $* " in
            *" ls-files --cached --others --exclude-standard -z "*)
                touch .git/tree-started
                while [ ! -f .git/release-tree ]; do sleep 0.01; done ;;
        esac
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let key = "auvgit.git.executablePath", previous = UserDefaults.standard.object(forKey: "auvgit.git.executablePath")
        UserDefaults.standard.set(wrapper.path, forKey: key)
        let release = second.appendingPathComponent(".git/release-tree")
        defer {
            try? Data().write(to: release)
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }

        let preparation = try XCTUnwrap(store.prepareRecentProjects())
        let started = second.appendingPathComponent(".git/tree-started").path
        let deadline = ContinuousClock.now + .seconds(3)
        while !FileManager.default.fileExists(atPath: started), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started))
        store.removeRecentRepository(second.path)
        try Data().write(to: release)
        await preparation.value
        XCTAssertFalse(store.sidebarState.recentPaths.contains(second.path))
        XCTAssertNil(WorkspaceTreeCache.shared.nodes(for: second.path))
    }

    private func checkFilesPublishBeforeMetadata(cached: Bool, cancelAfterPublication: Bool = false) async throws {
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

    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    private func repository(_ root: URL, _ name: String) async throws -> URL {
        let directory = name.isEmpty ? root : root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = try await GitProcess.run(at: directory, arguments: ["init", "-b", "main"])
        try "base\n".write(to: directory.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        _ = try await GitProcess.run(at: directory, arguments: ["add", "."])
        _ = try await GitProcess.run(at: directory, arguments: ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false", "commit", "-m", "Fixture"])
        return directory
    }

    func testFirstDiskCachedOpenPublishesBeforeBlockedStatusWithin100Milliseconds() async throws {
        try await checkFirstDiskCachedOpen(diffPath: "file.txt")
    }

    func testFirstDiskCachedOpenHidesDiffForAnotherFileWithSameName() async throws {
        try await checkFirstDiskCachedOpen(diffPath: "z/file.txt")
    }

    private func checkFirstDiskCachedOpen(diffPath: String) async throws {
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

    func testCorruptPresentationFallsBackToFreshOpen() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await repository(root, "repo"), directory = root.appendingPathComponent("cache")
        let cache = RepositoryPresentationCache(directory: directory)
        try await cache.save(.init(diffText: "invalid"), for: repo).value
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        try Data("corrupt".utf8).write(to: file)
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true, presentationCache: cache)
        defer { store.closeTransientSession() }
        await store.open(repo)
        XCTAssertEqual(store.repositoryURL?.path, repo.path)
        XCTAssertEqual(store.commits.first?.subject, "Fixture")
        XCTAssertNil(store.error); XCTAssertFalse(store.isBusy)
    }

    func testDiskCachedRegisteredRootWithRemovedGitCannotOpenItsParent() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await repository(root, "")
        let missing = try await repository(root, "missing"), valid = try await repository(root, "valid")
        let cache = RepositoryPresentationCache(directory: root.appendingPathComponent("cache"))
        try await cache.save(.init(branch: "stale"), for: missing).value
        try FileManager.default.removeItem(at: missing.appendingPathComponent(".git"))
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true, presentationCache: cache)
        defer { store.closeTransientSession() }
        await store.open(valid)
        store.sidebarState.recentPaths.append(missing.path)
        await store.open(missing)
        XCTAssertEqual(store.repositoryURL?.path, valid.path)
        XCTAssertEqual(store.unavailableRepository?.path, missing.path)
        XCTAssertFalse(store.isBusy)
    }

    func testRemoveRecentAlsoRemovesOnlyItsDiskPresentation() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await repository(root, "first"), valid = try await repository(root, "valid")
        let cache = RepositoryPresentationCache(directory: root.appendingPathComponent("cache"))
        try await cache.save(.init(branch: "first"), for: first).value
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true, presentationCache: cache)
        defer { store.closeTransientSession() }
        await store.open(valid)
        store.sidebarState.recentPaths.append(first.path)
        store.removeRecentRepository(first.path)
        let deadline = Date().addingTimeInterval(2)
        var removed = false
        while Date() < deadline {
            if await cache.load(repository: first) == nil { removed = true; break }
            await Task.yield()
        }
        XCTAssertTrue(removed)
        XCTAssertFalse(store.sidebarState.recentPaths.contains(first.path))
        XCTAssertTrue(store.sidebarState.recentPaths.contains(valid.path))
        XCTAssertEqual(store.repositoryURL?.path, valid.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: valid.appendingPathComponent(".git").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.appendingPathComponent(".git").path))
    }
    func testCorruptIndexKeepsTargetHistoryBlocksMutationsAndPreservesIndex() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let valid = try await repository(root, "valid"), damaged = try await repository(root, "damaged")
        let index = damaged.appendingPathComponent(".git/index")
        let goodIndex = try Data(contentsOf: index)
        var corrupted = goodIndex
        corrupted.replaceSubrange(36..<40, with: [0xbd, 0xef, 0x00, 0x00])
        try corrupted.write(to: index)
        let cache = RepositoryPresentationCache(directory: root.appendingPathComponent("cache"))
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true, presentationCache: cache)
        defer { store.closeTransientSession() }
        store.showsWorkspaceTree = true
        await store.open(valid)
        await store.open(damaged)
        XCTAssertEqual(store.repositoryURL?.path, damaged.path, "An unreadable index must not bounce to the previous project")
        XCTAssertNotNil(store.repository)
        XCTAssertEqual(store.branch, "main")
        XCTAssertEqual(store.commits.first?.subject, "Fixture")
        XCTAssertEqual(store.branches.first?.name, "main")
        XCTAssertNotNil(store.workspaceStatusFailure)
        XCTAssertTrue(store.files.isEmpty)
        store.commitMessage = "Must not commit"; store.amend = true
        XCTAssertFalse(store.canCommit); XCTAssertFalse(store.canMutateDisplayedDiff)
        var mutated = false
        store.operation("blocked") { _ in mutated = true }
        await Task.yield()
        XCTAssertFalse(mutated)
        XCTAssertFalse(store.isBusy)
        XCTAssertEqual(try Data(contentsOf: index), corrupted)
        await store.open(valid)
        XCTAssertNil(store.workspaceStatusFailure)
        let started = ContinuousClock.now
        let opening = try XCTUnwrap(store.requestOpen(damaged))
        XCTAssertEqual(store.repositoryURL?.path, damaged.path)
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(100))
        XCTAssertNotNil(store.workspaceStatusFailure)
        await opening.value
        XCTAssertEqual(store.repositoryURL?.path, damaged.path)
        XCTAssertEqual(try Data(contentsOf: index), corrupted)
        try goodIndex.write(to: index)
        await store.refreshFileStatus()
        XCTAssertNil(store.workspaceStatusFailure)
        XCTAssertNil(store.error)
    }

    func testSupersededIndexDiagnosisCannotClearRecoveredWorkspace() async throws {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = try await repository(directory, "repository")
        let store = RepositoryStore(persistsSession: false)
        store.setApplicationActive(false)
        defer { store.closeTransientSession() }
        await store.open(target)
        await store.cancelBackgroundRepositorySync()
        let location = try XCTUnwrap(store.repositoryURL)
        let index = target.appendingPathComponent(".git/index")
        let goodIndex = try Data(contentsOf: index)
        var corrupted = goodIndex
        corrupted.replaceSubrange(36..<40, with: [0xbd, 0xef, 0x00, 0x00])
        try corrupted.write(to: index)

        let wrapper = directory.appendingPathComponent("git-wrapper")
        try """
        #!/bin/sh
        for arg in "$@"; do
            if [ "$arg" = for-each-ref ] && mkdir .git/diagnosis-started 2>/dev/null; then
                attempts=0
                while [ ! -f .git/diagnosis-release ] && [ "$attempts" -lt 500 ]; do
                    sleep 0.01
                    attempts=$((attempts + 1))
                done
            fi
        done
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let key = "auvgit.git.executablePath", previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(wrapper.path, forKey: key)
        let started = target.appendingPathComponent(".git/diagnosis-started")
        let release = target.appendingPathComponent(".git/diagnosis-release")
        let diagnosis = Task { await store.refreshFileStatus() }
        defer {
            try? Data().write(to: release)
            diagnosis.cancel()
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let timeout = ContinuousClock.now.advanced(by: .seconds(2))
        while !FileManager.default.fileExists(atPath: started.path), ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path))
        try goodIndex.write(to: index)
        try Data("new\n".utf8).write(to: target.appendingPathComponent("new.txt"))
        await store.refreshAfterRepositoryChange(at: location)
        XCTAssertEqual(store.files.map(\.path), ["new.txt"])

        try Data().write(to: release)
        await diagnosis.value

        XCTAssertEqual(store.files.map(\.path), ["new.txt"])
        XCTAssertNil(store.workspaceStatusFailure)
        XCTAssertNil(store.error)
    }

}
