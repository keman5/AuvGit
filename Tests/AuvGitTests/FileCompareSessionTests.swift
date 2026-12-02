import XCTest
@testable import GitCore
@testable import AuvGit

@MainActor
final class FileCompareSessionTests: XCTestCase {
    private let path = "conflict.txt"

    private func fixture() async throws -> (URL, GitRepository) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("auvgit-session-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repository = GitRepository(url: root)
        for args in [
            ["init", "-b", "main"], ["config", "user.name", "Session Fixture"],
            ["config", "user.email", "session@example.invalid"], ["config", "commit.gpgsign", "false"],
            ["config", "core.hooksPath", root.appendingPathComponent("disabled-hooks").path],
            ["config", "core.autocrlf", "false"], ["config", "rerere.enabled", "false"],
            ["config", "merge.conflictStyle", "diff3"]
        ] { _ = try await GitProcess.run(at: root, arguments: args) }
        func write(_ choice: String) throws {
            let text = (1...3).map { section in
                "section \(section)\n\(choice) \(section)\n" + (0..<10).map { "unchanged \(section).\($0)\n" }.joined()
            }.joined()
            try Data(text.utf8).write(to: root.appendingPathComponent(path))
        }
        try write("base")
        try await repository.stage(paths: [path]); try await repository.commit(message: "Base")
        _ = try await GitProcess.run(at: root, arguments: ["switch", "-c", "incoming"])
        try write("theirs")
        try await repository.stage(paths: [path]); try await repository.commit(message: "Incoming")
        _ = try await GitProcess.run(at: root, arguments: ["switch", "main"])
        try write("ours")
        try await repository.stage(paths: [path]); try await repository.commit(message: "Local")
        _ = try await GitProcess.run(at: root, arguments: ["merge", "incoming"], allowedCodes: [1])
        return (root, repository)
    }

    private func retainedSources(_ session: FileCompareSession, _ original: FileComparisonSnapshot, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(session.snapshot?.isConflict == true, file: file, line: line)
        XCTAssertEqual(session.snapshot?.head.data, original.head.data, file: file, line: line)
        XCTAssertEqual(session.snapshot?.index.data, original.index.data, file: file, line: line)
        XCTAssertEqual(session.snapshot?.worktree.data, original.worktree.data, file: file, line: line)
        XCTAssertEqual(session.snapshot?.base?.data, original.base?.data, file: file, line: line)
        XCTAssertEqual(session.snapshot?.ours?.data, original.ours?.data, file: file, line: line)
        XCTAssertEqual(session.snapshot?.theirs?.data, original.theirs?.data, file: file, line: line)
    }

    func testResolvingSavesMergeResultInsteadOfActiveSourceCopy() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = FileCompareSession(repository: repository, path: path)
        await session.reload()
        let result = "reviewed merge result\n"
        session.edit("worktree", text: result)
        session.edit("theirs", text: "unfinished source experiment\n")
        let resolved = await session.stage(resolve: true)
        XCTAssertTrue(resolved, session.error ?? "resolution failed")
        let saved = try await repository.fileComparison(path: path)
        XCTAssertEqual(saved.worktree.text, result)
        XCTAssertEqual(saved.index.text, result)
        XCTAssertFalse(session.isDirty("worktree"))
        XCTAssertTrue(session.isDirty("theirs"), "Resolving must retain unrelated source drafts")
    }

    func testHistoricalComparisonSurvivesCurrentSymlinkAncestorWithoutEnablingWrites() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("old-folder")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("historical text\n".utf8).write(to: folder.appendingPathComponent("file.txt"))
        // The fixture intentionally has an unresolved merge; stage the existing file first.
        let conflict = try await repository.fileComparison(path: path)
        let clean = try await repository.saveWorktree(path: path, text: "resolved\n", expected: conflict.worktree)
        try await repository.markResolved(path: path, expected: clean)
        try await repository.stage(paths: ["old-folder/file.txt"])
        try await repository.commit(message: "Historical folder")
        let hash = try await repository.workflowRevision("HEAD")
        try FileManager.default.removeItem(at: folder)
        try Data("outside content\n".utf8).write(to: outside.appendingPathComponent("file.txt"))
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)

        let session = FileCompareSession(repository: repository, path: "old-folder/file.txt", target: .commit(hash: hash, path: "old-folder/file.txt"))
        await session.reload()
        XCTAssertNil(session.error)
        XCTAssertEqual(session.snapshot?.worktree.text, "historical text\n")
        XCTAssertFalse(session.canEdit)
        XCTAssertNil(session.savedWorktree)
        session.edit("worktree", text: "overwrite\n")
        let saved = await session.save()
        XCTAssertFalse(saved)
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("file.txt"), encoding: .utf8), "outside content\n")
    }

    func testSaveAndResolveKeepOriginalSourcesAndAllowUndoDraftThenRepeatSave() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = FileCompareSession(repository: repository, path: path)
        await session.reload()
        let original = try XCTUnwrap(session.snapshot)
        let originalDraft = session.draft
        XCTAssertEqual(ConflictDraft.blocks(in: originalDraft).count, 3)
        let resolved = try XCTUnwrap(original.ours?.text)
        session.draft = resolved
        let saved = await session.save()
        XCTAssertTrue(saved, session.error ?? "save failed")
        XCTAssertFalse(session.isDirty)
        retainedSources(session, original)
        let markedResolved = await session.stage(resolve: true)
        XCTAssertTrue(markedResolved)
        XCTAssertNil(session.error)
        XCTAssertFalse(session.isDirty)
        retainedSources(session, original)
        let staged = try await repository.fileComparison(path: path)
        XCTAssertFalse(staged.isConflict)
        XCTAssertEqual(staged.index.text, resolved)
        XCTAssertEqual(session.savedWorktree?.text, resolved)

        // This is the text restored by native editor undo after resolution.
        session.draft = originalDraft
        XCTAssertTrue(session.isDirty)
        let savedUndo = await session.save()
        XCTAssertTrue(savedUndo, session.error ?? "undo draft save failed")
        XCTAssertFalse(session.isDirty)
        retainedSources(session, original)
        let refusedMarkers = await session.stage(resolve: true)
        XCTAssertFalse(refusedMarkers)
        XCTAssertNotNil(session.error, "Restored conflict markers must block staging")
        let rejected = try await repository.fileComparison(path: path)
        XCTAssertEqual(rejected.index.text, resolved)
        XCTAssertEqual(rejected.worktree.text, originalDraft)

        // A second resolution must compare against the current stage-0 index,
        // while the immutable original stages remain visible in this session.
        let secondResolution = try XCTUnwrap(original.theirs?.text) + "manual edit after resolution\n"
        session.draft = secondResolution
        await session.stage(resolve: true)
        XCTAssertNil(session.error)
        XCTAssertFalse(session.isDirty)
        retainedSources(session, original)
        let second = try await repository.fileComparison(path: path)
        XCTAssertEqual(second.index.text, secondResolution)
        XCTAssertEqual(second.worktree.text, secondResolution)
        XCTAssertEqual(session.savedWorktree?.text, secondResolution)
    }

    func testExternalDiskWriteAfterResolutionBlocksSaveAndPreservesDraft() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = FileCompareSession(repository: repository, path: path)
        await session.reload()
        session.draft = try XCTUnwrap(session.snapshot?.ours?.text)
        await session.stage(resolve: true)
        XCTAssertNil(session.error)
        try Data("external disk change\n".utf8).write(to: root.appendingPathComponent(path))
        let draft = "new editor change\n"
        session.draft = draft
        let saved = await session.save()
        XCTAssertFalse(saved)
        XCTAssertNotNil(session.error)
        XCTAssertEqual(session.draft, draft)
        XCTAssertTrue(session.isDirty)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8), "external disk change\n")
    }

    func testExternalIndexWriteAfterResolutionBlocksStageAndPreservesBothSides() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = FileCompareSession(repository: repository, path: path)
        await session.reload()
        session.draft = try XCTUnwrap(session.snapshot?.ours?.text)
        await session.stage(resolve: true)
        XCTAssertNil(session.error)
        let saved = try XCTUnwrap(session.savedWorktree?.data)
        let file = root.appendingPathComponent(path)
        try Data("external staged content\n".utf8).write(to: file)
        try await repository.stage(paths: [path])
        try saved.write(to: file)
        await session.stage(resolve: true)
        XCTAssertNotNil(session.error, "Retained original sources must not disable the live index guard")
        let current = try await repository.fileComparison(path: path)
        XCTAssertEqual(current.index.text, "external staged content\n")
        XCTAssertEqual(current.worktree.data, saved)
        XCTAssertEqual(session.savedWorktree?.data, saved)
        XCTAssertFalse(session.isDirty)
    }

    func testAlreadyChangedIndexRejectsSaveBeforeChangingDiskOrCleanBaseline() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = FileCompareSession(repository: repository, path: path)
        await session.reload()
        session.draft = try XCTUnwrap(session.snapshot?.ours?.text)
        await session.stage(resolve: true)
        XCTAssertNil(session.error)
        let clean = try XCTUnwrap(session.savedWorktree?.data)
        let file = root.appendingPathComponent(path)
        try Data("external staged content\n".utf8).write(to: file)
        try await repository.stage(paths: [path])
        try clean.write(to: file)
        let draft = "new editor content\n"
        session.draft = draft
        let saved = await session.save()
        XCTAssertFalse(saved)
        XCTAssertNotNil(session.error)
        XCTAssertEqual(try Data(contentsOf: file), clean, "A known stale index must be rejected before writing the draft")
        XCTAssertEqual(session.savedWorktree?.data, clean)
        XCTAssertEqual(session.draft, draft)
        XCTAssertTrue(session.isDirty)
        let current = try await repository.fileComparison(path: path)
        XCTAssertEqual(current.index.text, "external staged content\n")
    }

    func testNormalizationEditsToWorkingTextAndSourceCopyAreSaved() async throws {
        let (root, repository) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = "caf\u{e9}\n"
        let replacement = "cafe\u{301}\n"
        let file = root.appendingPathComponent(path)
        try Data(original.utf8).write(to: file)
        let session = FileCompareSession(repository: repository, path: path)
        await session.reload()
        session.edit("worktree", text: replacement)
        XCTAssertTrue(session.isDirty("worktree"))
        let saved = await session.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(try Data(contentsOf: file), Data(replacement.utf8))

        let ours = try XCTUnwrap(session.snapshot?.ours?.text)
        session.edit("ours", text: ours + original)
        let copySaved = await session.save()
        XCTAssertTrue(copySaved)
        session.edit("ours", text: ours + replacement)
        XCTAssertTrue(session.isDirty("ours"))
        let replacementSaved = await session.save()
        XCTAssertTrue(replacementSaved)
        XCTAssertEqual(try Data(contentsOf: file), Data((ours + replacement).utf8))
    }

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

    private func useRefreshFailingGit(at root: URL, afterWrite: String, afterCommand: String? = nil) throws -> () -> Void {
        let wrapper = root.appendingPathComponent(".git/refresh-test-git")
        let markIndexWrite = afterCommand.map { pattern in """
        case " $* " in
          \(pattern))
            /usr/bin/git "$@" || exit $?
            touch .git/index-write-complete
            exit 0 ;;
        esac
        """ } ?? ""
        try """
        #!/bin/sh
        \(markIndexWrite)
        if test ! -f .git/refresh-enabled && \(afterWrite); then
          for arg in "$@"; do
            case "$arg" in status|diff) printf 'comparison refresh unavailable\\n' >&2; exit 1 ;; esac
          done
        fi
        exec /usr/bin/git "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let defaults = UserDefaults.standard
        let key = "auvgit.git.executablePath"
        let previous = defaults.object(forKey: key)
        defaults.set(wrapper.path, forKey: key)
        return {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
    }

}
