import XCTest
@testable import GitCore
@testable import AuvGit

/// Writes that survive workspace refresh failure.
extension FileCompareSessionTests {
    func testWorktreeSaveSurvivesRefreshFailureAndStillChecksIndexBeforeStaging() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(path)
        let session = FileCompareSession(repository: repository, path: path)
        await session.reload()
        let original = try XCTUnwrap(session.snapshot)
        let restoreGit = try useRefreshFailingGit(at: root, afterWrite: "/usr/bin/grep -qx 'saved resolution' conflict.txt")
        defer { restoreGit() }

        let draft = "saved resolution\n"
        session.edit("worktree", text: draft)
        let saved = await session.save()
        XCTAssertTrue(saved)
        XCTAssertFalse(session.isDirty("worktree"))
        XCTAssertEqual(try Data(contentsOf: file), Data(draft.utf8))
        XCTAssertNotNil(session.error)
        XCTAssertTrue(session.partial == nil)
        XCTAssertTrue(session.patch.isEmpty)

        try Data().write(to: root.appendingPathComponent(".git/refresh-enabled"))
        let state = try await repository.fileComparison(path: path)
        XCTAssertTrue(state.hasSameConflictStages(as: original))
        try Data("external stage\n".utf8).write(to: file)
        try await repository.markResolved(path: path, expected: try await repository.fileComparison(path: path).worktree)
        try Data(draft.utf8).write(to: file)

        let staged = await session.stage(resolve: true)
        XCTAssertFalse(staged)
        let after = try await repository.fileComparison(path: path)
        XCTAssertEqual(after.index.text, "external stage\n")
        XCTAssertEqual(after.worktree.text, draft)
    }

    func testInlineMergeSaveKeepsWrittenResultWhenWorkspaceRefreshFails() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        await store.open(root)
        store.mode = "workspace"
        store.selectedPaths = [path]
        await store.loadDiff()
        let activeRepository = try XCTUnwrap(store.repository)
        let original = try XCTUnwrap(store.conflictPreview)
        let file = activeRepository.url.appendingPathComponent(path)
        let restoreGit = try useRefreshFailingGit(at: root, afterWrite: "/usr/bin/grep -qx 'saved resolution' conflict.txt")
        defer { restoreGit() }

        store.conflictEdits.edit("saved resolution\n", snapshot: original, repository: activeRepository)
        let saved = await store.saveWorkspaceConflictDraft(file)
        XCTAssertTrue(saved)
        XCTAssertFalse(store.conflictEdits.isDirty(file))
        XCTAssertEqual(store.conflictPreview?.worktree.text, "saved resolution\n")
        XCTAssertNotNil(store.error)

        try Data().write(to: root.appendingPathComponent(".git/refresh-enabled"))
        let displayed = try XCTUnwrap(store.conflictPreview)
        store.conflictEdits.edit("edited again\n", snapshot: displayed, repository: activeRepository)
        let savedAgain = await store.saveWorkspaceConflictDraft(file)
        XCTAssertTrue(savedAgain)
        let actual = try await repository.fileComparison(path: path)
        XCTAssertEqual(actual.worktree.text, "edited again\n")
        XCTAssertTrue(actual.hasSameConflictStages(as: original))
    }

    func testIndexSaveSurvivesRefreshFailureAndRejectsLaterExternalStaging() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(path)
        try await repository.resolveConflict(path: path, side: .ours)
        let original = try Data(contentsOf: file)
        let session = FileCompareSession(repository: repository, path: path)
        await session.reload()
        let restoreGit = try useRefreshFailingGit(at: root,
            afterWrite: "test -f .git/index-write-complete", afterCommand: "*\" update-index \"*\" --cacheinfo \"*")
        defer { restoreGit() }

        session.edit("index", text: "saved index\n")
        let saved = await session.save()
        XCTAssertTrue(saved)
        XCTAssertFalse(session.isDirty("index"))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertNotNil(session.error)
        XCTAssertTrue(session.partial == nil)
        XCTAssertTrue(session.patch.isEmpty)

        try Data().write(to: root.appendingPathComponent(".git/refresh-enabled"))
        let savedIndex = try await repository.fileComparison(path: path)
        XCTAssertEqual(savedIndex.index.text, "saved index\n")
        let recorded = try XCTUnwrap(session.latestSnapshot)
        XCTAssertTrue(recorded.index.matchesStoredRevision(savedIndex.index))
        session.edit("index", text: "saved again\n")
        let savedAgain = await session.save()
        XCTAssertTrue(savedAgain, session.error ?? "")
        XCTAssertFalse(session.isDirty("index"))

        try Data("external stage\n".utf8).write(to: file)
        try await repository.stage(paths: [path])
        try original.write(to: file)
        session.edit("index", text: "must not overwrite\n")
        let attemptedOverwrite = await session.save()
        XCTAssertFalse(attemptedOverwrite)
        XCTAssertTrue(session.isDirty("index"))
        let after = try await repository.fileComparison(path: path)
        XCTAssertEqual(after.index.text, "external stage\n")
    }

    func testResolutionSucceedsWhenComparisonRefreshFailsAfterGitAdd() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(path)
        try Data("resolution\n".utf8).write(to: file)
        let session = FileCompareSession(repository: repository, path: path)
        await session.reload()
        let restoreGit = try useRefreshFailingGit(at: root,
            afterWrite: "test -f .git/index-write-complete", afterCommand: "*\" add \"*")
        defer { restoreGit() }

        let resolved = await session.stage(resolve: true)
        XCTAssertTrue(resolved)
        XCTAssertNotNil(session.error)
        XCTAssertTrue(session.latestSnapshot == nil)
        XCTAssertTrue(session.partial == nil)
        XCTAssertTrue(session.patch.isEmpty)
        try Data().write(to: root.appendingPathComponent(".git/refresh-enabled"))
        let actual = try await repository.fileComparison(path: path)
        XCTAssertFalse(actual.isConflict)
        XCTAssertEqual(actual.index.text, "resolution\n")

        session.edit("worktree", text: "new draft\n")
        let savedWithoutReload = await session.save()
        XCTAssertFalse(savedWithoutReload)
        XCTAssertTrue(session.isDirty("worktree"))
        XCTAssertEqual(try Data(contentsOf: file), Data("resolution\n".utf8))
        let unchanged = try await repository.fileComparison(path: path)
        XCTAssertTrue(unchanged.index.matchesStoredRevision(actual.index))
    }

    func testPartialStageDropsOldHunksWhenItsWriteSucceedsAndRefreshFails() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await repository.resolveConflict(path: path, side: .ours)
        let file = root.appendingPathComponent(path)
        let original = try String(contentsOf: file, encoding: .utf8)
        let edited = original + "append to index\n"
        try Data(edited.utf8).write(to: file)
        let session = FileCompareSession(repository: repository, path: path)
        await session.reload()
        let partial = try XCTUnwrap(session.partial)
        let addition = try XCTUnwrap(partial.hunks.flatMap(\.lines).first { $0.text == "+append to index" })
        let restoreGit = try useRefreshFailingGit(at: root,
            afterWrite: "test -f .git/index-write-complete", afterCommand: "*\" apply --cached \"*")
        defer { restoreGit() }

        await session.applySelection([addition.id])
        XCTAssertNotNil(session.error)
        XCTAssertTrue(session.latestSnapshot == nil)
        XCTAssertTrue(session.partial == nil)
        XCTAssertTrue(session.patch.isEmpty)

        try Data().write(to: root.appendingPathComponent(".git/refresh-enabled"))
        let actual = try await repository.fileComparison(path: path)
        XCTAssertEqual(actual.index.text, edited)
        XCTAssertEqual(actual.worktree.text, edited)
        await session.reload()
        XCTAssertNil(session.error)
        XCTAssertTrue(try XCTUnwrap(session.latestSnapshot).index.matchesStoredRevision(actual.index))
        XCTAssertTrue(session.partial?.hunks.isEmpty == true)
    }

    func testEncodingConversionSurvivesRefreshFailure() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = FileCompareSession(repository: repository, path: path)
        await session.reload()
        let original = try XCTUnwrap(session.latestSnapshot)
        let restoreGit = try useRefreshFailingGit(at: root,
            afterWrite: "/usr/bin/od -An -tx1 -N3 conflict.txt | /usr/bin/grep -Eq 'ef +bb +bf'")
        defer { restoreGit() }

        let format = ComparisonTextFormat(encoding: .utf8BOM, lineEnding: .crlf)
        let text = try XCTUnwrap(original.worktree.text)
        let changed = await session.changeWorktree(.convert(text: text, format: format))
        XCTAssertTrue(changed)
        XCTAssertNotNil(session.error)
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(session.preferredEncoding, .utf8BOM)
        XCTAssertEqual(session.savedWorktree?.data, try ComparisonTextDecoder.encode(text, format: format))
        XCTAssertTrue(try XCTUnwrap(session.latestSnapshot).hasSameConflictStages(as: original))
        XCTAssertTrue(session.partial == nil)
    }

    func testConflictMenuRecordsRestoreAndDeletionWhenRefreshFails() async throws {
        for deletes in [false, true] {
            let (root, repository) = try await fixture()
            defer { try? FileManager.default.removeItem(at: root) }
            let session = FileCompareSession(repository: repository, path: path)
            await session.reload()
            let ours = try XCTUnwrap(session.snapshot?.ours)
            let restoreGit = try useRefreshFailingGit(at: root,
                afterWrite: "test -f .git/index-write-complete", afterCommand: "*\" add \"*")
            defer { restoreGit() }

            let changed = await session.changeWorktree(deletes ? .delete : .restore(ours))
            XCTAssertTrue(changed)
            XCTAssertNotNil(session.error)
            XCTAssertFalse(session.isDirty)
            XCTAssertTrue(session.latestSnapshot == nil)
            XCTAssertEqual(session.savedWorktree?.exists, !deletes)
            XCTAssertEqual(session.savedWorktree?.data, deletes ? nil : ours.data)

            try Data().write(to: root.appendingPathComponent(".git/refresh-enabled"))
            let actual = try await repository.fileComparison(path: path)
            XCTAssertFalse(actual.isConflict)
            XCTAssertEqual(actual.index.data, deletes ? nil : ours.data)
        }
    }

    func testRestoreRecordsWrittenFileWhenGitCannotStageIt() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = FileCompareSession(repository: repository, path: path)
        await session.reload()
        let original = try XCTUnwrap(session.latestSnapshot)
        let ours = try XCTUnwrap(original.ours)
        let lock = root.appendingPathComponent(".git/index.lock")
        try Data().write(to: lock, options: .withoutOverwriting)

        let resolved = await session.changeWorktree(.restore(ours))
        XCTAssertFalse(resolved)
        XCTAssertNotNil(session.error)
        XCTAssertTrue(session.latestSnapshot == nil)
        XCTAssertEqual(session.savedWorktree?.data, ours.data)
        XCTAssertEqual(session.draft, ours.text)
        XCTAssertFalse(session.isDirty)

        try FileManager.default.removeItem(at: lock)
        let actual = try await repository.fileComparison(path: path)
        XCTAssertTrue(actual.hasSameConflictStages(as: original))
        XCTAssertEqual(actual.worktree.data, ours.data)
    }
}
