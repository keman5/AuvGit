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

    private func textViews(in view: NSView) -> [NSTextView] {
        if let text = view as? NSTextView { return [text] }
        return view.subviews.flatMap { textViews(in: $0) }
    }

    func testOnlyMiddlePaneAcceptsTypingAndSavingKeepsIndexUnmerged() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await fixture(at: root)
        let snapshot = try await repository.fileComparison(path: "conflict.txt")
        let file = root.appendingPathComponent(snapshot.path)
        let edits = WorkspaceConflictEdits()
        _ = NSApplication.shared
        let host = NSHostingView(rootView: WorkspaceConflictPreview(snapshot: snapshot, repository: repository,
            edits: edits, permitsEditing: true, reload: {}))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 350)
        host.layoutSubtreeIfNeeded()
        let panes = textViews(in: host)
        XCTAssertEqual(panes.map(\.isEditable), [false, true, false])
        guard panes.count == 3 else { return }

        panes[1].insertText("merged by typing\n", replacementRange: NSRange(location: 0, length: panes[1].string.utf16.count))
        XCTAssertEqual(edits.text(for: file, snapshot: snapshot), "merged by typing\n")
        XCTAssertEqual(try Data(contentsOf: file), snapshot.worktree.data)

        await edits.save(snapshot, repository: repository, reload: {})
        let saved = try await repository.fileComparison(path: snapshot.path)
        XCTAssertEqual(saved.worktree.text, "merged by typing\n")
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

        await edits.save(snapshot, repository: repository, reload: { XCTFail("File must not have been saved") })
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "external edit\n")
        XCTAssertEqual(edits.text(for: file, snapshot: snapshot), "local draft\n")
        XCTAssertNotNil(edits.error(for: file))
    }
}
