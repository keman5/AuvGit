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

    func testFirstDiskCachedOpenPublishesBeforeBlockedStatusWithin100Milliseconds() async throws {
        try await checkFirstDiskCachedOpen(diffPath: "file.txt")
    }

    func testFirstDiskCachedOpenHidesDiffForAnotherFileWithSameName() async throws {
        try await checkFirstDiskCachedOpen(diffPath: "z/file.txt")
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
