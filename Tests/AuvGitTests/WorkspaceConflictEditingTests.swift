import AppKit
import SwiftUI
import XCTest
@testable import AuvGit
@testable import GitCore

@MainActor
final class WorkspaceConflictEditingTests: XCTestCase {
    private func fixture(at root: URL) async throws -> GitRepository {
        let repository = GitRepository(url: root)
        let file = root.appendingPathComponent("conflict.txt")
        for arguments in [["init", "-b", "main"], ["config", "user.name", "Test"], ["config", "user.email", "test@example.com"]] {
            _ = try await GitProcess.run(at: root, arguments: arguments)
        }
        func commit(_ text: String) async throws {
            try Data(text.utf8).write(to: file)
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
                edits: store.conflictEdits, permitsEditing: store.canMutateDisplayedDiff, didSave: {
                    await store.refreshAfterRepositoryChange(at: repository.url)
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
        edits.edit("local draft\n", file: file, snapshot: snapshot)
        try Data("external edit\n".utf8).write(to: file)

        await edits.save(snapshot, repository: repository, didSave: { XCTFail("File must not have been saved") })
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
        edits.edit("local draft\n", file: file, snapshot: snapshot)

        let ours = try XCTUnwrap(snapshot.ours?.objectID)
        let input = root.appendingPathComponent(".git/test-index-info")
        try Data("100644 \(ours) 3\tconflict.txt\n".utf8).write(to: input)
        _ = try await GitProcess.run(at: root, arguments: ["update-index", "--index-info"], inputFile: input)
        let changed = try await repository.fileComparison(path: snapshot.path)
        XCTAssertTrue(changed.isConflict)
        XCTAssertEqual(changed.theirs?.objectID, ours)
        XCTAssertEqual(changed.status, snapshot.status)

        await edits.save(snapshot, repository: repository, didSave: { XCTFail("File must not have been saved") })
        XCTAssertEqual(try Data(contentsOf: file), snapshot.worktree.data)
        XCTAssertEqual(edits.text(for: file, snapshot: snapshot), "local draft\n")
        XCTAssertNotNil(edits.error(for: file))
    }
}
