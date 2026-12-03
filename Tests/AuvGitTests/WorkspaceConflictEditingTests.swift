import AppKit
import SwiftUI
import XCTest
@testable import AuvGit
@testable import GitCore

@MainActor
final class WorkspaceConflictEditingTests: XCTestCase {
    private func fixture(at root: URL, format: ComparisonTextFormat? = nil, executable: Bool = false) async throws -> GitRepository {
        let repository = GitRepository(url: root)
        let file = root.appendingPathComponent("conflict.txt")
        for arguments in [["init", "-b", "main"], ["config", "user.name", "Test"], ["config", "user.email", "test@example.com"]] {
            _ = try await GitProcess.run(at: root, arguments: arguments)
        }
        func commit(_ text: String) async throws {
            let data = try format.map { try ComparisonTextDecoder.encode(text, format: $0) } ?? Data(text.utf8)
            try data.write(to: file)
            if executable {
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            }
            try await repository.stage(paths: ["conflict.txt"])
            try await repository.commit(message: text)
        }
        try await commit("base\n")
        _ = try await GitProcess.run(at: root, arguments: ["switch", "-c", "other"])
        try await commit("theirs\n")
        try await repository.checkout(branch: "main")
        try await commit("ours\n")
        _ = try await GitProcess.run(at: root, arguments: ["merge", "other"], allowedCodes: [1])
        return repository
    }

    private func descendants(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(in: $0) }
    }

    func testOnlyMiddlePaneAcceptsTypingAndSavingKeepsIndexUnmerged() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await fixture(at: root)
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        await store.open(root)
        store.mode = "workspace"
        store.selectedPaths = ["conflict.txt"]
        await store.loadDiff()
        let repository = try XCTUnwrap(store.repository)
        let snapshot = try XCTUnwrap(store.conflictPreview)
        XCTAssertTrue(store.canMutateDisplayedDiff)
        let file = repository.url.appendingPathComponent(snapshot.path)
        let edits = store.conflictEdits
        _ = NSApplication.shared
        func makeHost() -> NSHostingView<WorkspaceConflictPreview> {
            NSHostingView(rootView: WorkspaceConflictPreview(snapshot: snapshot, repository: repository,
                edits: store.conflictEdits, permitsEditing: store.canMutateDisplayedDiff, saveDraft: {
                    await store.saveWorkspaceConflictDraft($0)
                }))
        }
        let frame = NSRect(x: 0, y: 0, width: 900, height: 350)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = makeHost()
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let panes = descendants(in: host).compactMap { $0 as? ComparisonTextView }
        XCTAssertEqual(panes.map(\.isEditable), [false, true, false])
        guard panes.count == 3 else { return }

        panes[1].insertText("merged by typing\n", replacementRange: NSRange(location: 0, length: panes[1].string.utf16.count))
        XCTAssertEqual(edits.text(for: file, snapshot: snapshot), "merged by typing\n")
        XCTAssertEqual(try Data(contentsOf: file), snapshot.worktree.data)

        let rebuilt = makeHost()
        window.contentView = rebuilt
        rebuilt.layoutSubtreeIfNeeded()
        let views = descendants(in: rebuilt)
        let editor = try XCTUnwrap(views.compactMap { $0 as? ComparisonTextView }.first { $0.isEditable })
        XCTAssertEqual(editor.string, "merged by typing\n")
        let region = try XCTUnwrap(views.compactMap { $0 as? ComparisonKeyboardRegion.RegionView }.first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        let suiteName = "WorkspaceConflictEditingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        region.shortcuts = KeyboardShortcuts(defaults: defaults)
        let binding = region.shortcuts.binding(.compareSave)
        let key = String(binding.character)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: binding.eventModifiers,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
            isARepeat: false, keyCode: 0))
        XCTAssertNil(region.handle(event))
        let deadline = ContinuousClock.now + .seconds(4)
        while edits.isDirty(file), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let saved = try await repository.fileComparison(path: snapshot.path)
        XCTAssertEqual(saved.worktree.text, "merged by typing\n")
        XCTAssertEqual(store.conflictPreview?.worktree.text, "merged by typing\n")
        XCTAssertTrue(saved.isConflict)
        XCTAssertFalse(edits.isDirty(file))
    }

    func testExternalFileChangeKeepsDraftAndDiskContent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await fixture(at: root)
        let snapshot = try await repository.fileComparison(path: "conflict.txt")
        let file = root.appendingPathComponent(snapshot.path)
        let edits = WorkspaceConflictEdits()
        edits.edit("local draft\n", snapshot: snapshot, repository: repository)
        try Data("external edit\n".utf8).write(to: file)

        await edits.save(file, didSave: { _, _ in XCTFail("File must not have been saved") })
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "external edit\n")
        XCTAssertEqual(edits.text(for: file, snapshot: snapshot), "local draft\n")
        XCTAssertNotNil(edits.error(for: file))
    }

    func testChangedConflictStageKeepsDraftEvenWhenWorkingFileIsUnchanged() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await fixture(at: root)
        let snapshot = try await repository.fileComparison(path: "conflict.txt")
        let file = root.appendingPathComponent(snapshot.path)
        let edits = WorkspaceConflictEdits()
        edits.edit("local draft\n", snapshot: snapshot, repository: repository)

        let ours = try XCTUnwrap(snapshot.ours?.objectID)
        let input = root.appendingPathComponent(".git/test-index-info")
        try Data("100644 \(ours) 3\tconflict.txt\n".utf8).write(to: input)
        _ = try await GitProcess.run(at: root, arguments: ["update-index", "--index-info"], inputFile: input)
        let changed = try await repository.fileComparison(path: snapshot.path)
        XCTAssertTrue(changed.isConflict)
        XCTAssertEqual(changed.theirs?.objectID, ours)
        XCTAssertEqual(changed.status, snapshot.status)

        await edits.save(file, didSave: { _, _ in XCTFail("File must not have been saved") })
        XCTAssertEqual(try Data(contentsOf: file), snapshot.worktree.data)
        XCTAssertEqual(edits.text(for: file, snapshot: snapshot), "local draft\n")
        XCTAssertNotNil(edits.error(for: file))
    }
    func testQuitChecksDraftsInInactiveProjectsAndSavesOnlyOnRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let firstRoot = root.appendingPathComponent("first")
        let secondRoot = root.appendingPathComponent("second")
        for directory in [firstRoot, secondRoot] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            _ = try await fixture(at: directory)
        }
        let first = RepositoryStore(persistsSession: false)
        let projects = WorkspaceProjects(initial: first)
        defer { projects.sessions.forEach { $0.closeTransientSession() } }
        await first.open(firstRoot)
        let repository = try XCTUnwrap(first.repository)
        let snapshot = try await repository.fileComparison(path: "conflict.txt")
        let file = repository.url.appendingPathComponent(snapshot.path)
        first.conflictEdits.edit("pending resolution\n", snapshot: snapshot, repository: repository)

        await first.open(secondRoot)
        XCTAssertFalse(projects.active === first)
        let delegate = AuvGitApplicationDelegate()
        delegate.store = projects.active
        XCTAssertTrue(delegate.hasPendingWorkspaceEdits)

        let cancelled = await delegate.prepareWorkspaceEditsToTerminate(confirm: { pending in
            XCTAssertEqual(pending, file)
            return .alertThirdButtonReturn
        }, showError: { XCTFail($0) })
        XCTAssertFalse(cancelled)
        XCTAssertEqual(try Data(contentsOf: file), snapshot.worktree.data)
        XCTAssertTrue(first.conflictEdits.isDirty(file))

        let discardApproved = await delegate.prepareWorkspaceEditsToTerminate(confirm: { _ in
            .alertSecondButtonReturn
        }, showError: { XCTFail($0) })
        XCTAssertTrue(discardApproved)
        XCTAssertEqual(try Data(contentsOf: file), snapshot.worktree.data)
        XCTAssertTrue(first.conflictEdits.isDirty(file))

        let staleApproval = await delegate.prepareWorkspaceEditsToTerminate(confirm: { _ in
            first.conflictEdits.edit("newer draft\n", snapshot: snapshot, repository: repository)
            return .alertSecondButtonReturn
        }, showError: { XCTFail($0) })
        XCTAssertFalse(staleApproval)
        XCTAssertEqual(try Data(contentsOf: file), snapshot.worktree.data)

        let saveApproved = await delegate.prepareWorkspaceEditsToTerminate(confirm: { _ in
            .alertFirstButtonReturn
        }, showError: { XCTFail($0) })
        XCTAssertTrue(saveApproved)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "newer draft\n")
        XCTAssertFalse(first.conflictEdits.isDirty(file))
        XCTAssertFalse(delegate.hasPendingWorkspaceEdits)
    }

    func testQuitSaveFailurePreservesDraftAndCancelsTermination() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await fixture(at: root)
        let snapshot = try await repository.fileComparison(path: "conflict.txt")
        let file = root.appendingPathComponent(snapshot.path)
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        let delegate = AuvGitApplicationDelegate()
        delegate.store = store
        store.conflictEdits.edit("pending resolution\n", snapshot: snapshot, repository: repository)
        try Data("external edit\n".utf8).write(to: file)

        var shownError: String?
        let approved = await delegate.prepareWorkspaceEditsToTerminate(
            confirm: { _ in .alertFirstButtonReturn }, showError: { shownError = $0 })
        XCTAssertFalse(approved)
        XCTAssertNotNil(shownError)
        XCTAssertEqual(store.conflictEdits.text(for: file, snapshot: snapshot), "pending resolution\n")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "external edit\n")
    }

    func testSavingUnicodeNormalizationChangePreservesUTF16AndLineEndings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await fixture(at: root)
        let file = root.appendingPathComponent("conflict.txt")
        let format = ComparisonTextFormat(encoding: .utf16LE, lineEnding: .crlf)
        let original = "caf\u{e9}\n"
        let replacement = "cafe\u{301}\n"
        try ComparisonTextDecoder.encode(original, format: format).write(to: file)
        let snapshot = try await repository.fileComparison(path: "conflict.txt")
        let edits = WorkspaceConflictEdits()
        edits.edit(replacement, snapshot: snapshot, repository: repository)
        XCTAssertTrue(edits.isDirty(file))
        let saved = await edits.save(file, didSave: { _, _ in })
        XCTAssertTrue(saved)
        XCTAssertEqual(try Data(contentsOf: file), try ComparisonTextDecoder.encode(replacement, format: format))
    }

    func testBothMergeEditorsRecreateMissingResultWithOriginalFormatAndMode() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let format = ComparisonTextFormat(encoding: .utf16LE, lineEnding: .crlf)
        let repository = try await fixture(at: root, format: format, executable: true)
        let path = "conflict.txt"
        let file = root.appendingPathComponent(path)
        try FileManager.default.removeItem(at: file)
        let original = try await repository.fileComparison(path: path)
        XCTAssertTrue(original.isConflict)
        XCTAssertFalse(original.worktree.exists)

        let text = "manual resolution\nsecond line\n"
        let expectedData = try ComparisonTextDecoder.encode(text, format: format)
        let inline = WorkspaceConflictEdits()
        inline.edit(text, snapshot: original, repository: repository)
        let savedInline = await inline.save(file, didSave: { _, _ in })
        XCTAssertTrue(savedInline)
        let inlineResult = try await repository.fileComparison(path: path)
        XCTAssertEqual(inlineResult.worktree.data, expectedData)
        XCTAssertEqual(inlineResult.worktree.gitMode, "100755")
        XCTAssertTrue(inlineResult.hasSameConflictStages(as: original))

        try FileManager.default.removeItem(at: file)
        let window = FileCompareSession(repository: repository, path: path)
        await window.reload()
        XCTAssertTrue(window.canEdit("worktree"))
        window.edit("worktree", text: text)
        let savedWindow = await window.save()
        XCTAssertTrue(savedWindow, window.error ?? "")
        let windowResult = try await repository.fileComparison(path: path)
        XCTAssertEqual(windowResult.worktree.data, expectedData)
        XCTAssertEqual(windowResult.worktree.gitMode, "100755")
        XCTAssertTrue(windowResult.hasSameConflictStages(as: original))
    }

    func testEmptyEditorRecreatesMissingConflictResult() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await fixture(at: root)
        let file = root.appendingPathComponent("conflict.txt")
        try FileManager.default.removeItem(at: file)
        let snapshot = try await repository.fileComparison(path: "conflict.txt")
        let edits = WorkspaceConflictEdits()
        edits.edit("text", snapshot: snapshot, repository: repository)
        edits.edit("", snapshot: snapshot, repository: repository)
        XCTAssertTrue(edits.isDirty(file))
        let saved = await edits.save(file, didSave: { _, _ in })
        XCTAssertTrue(saved)
        XCTAssertEqual(try Data(contentsOf: file), Data())
        let result = try await repository.fileComparison(path: "conflict.txt")
        XCTAssertTrue(result.hasSameConflictStages(as: snapshot))
    }

}
