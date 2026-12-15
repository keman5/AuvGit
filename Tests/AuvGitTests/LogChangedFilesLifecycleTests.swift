import AppKit
import SwiftUI
import XCTest
@testable import GitCore
@testable import AuvGit

@MainActor
final class LogChangedFilesLifecycleTests: XCTestCase {
    func testSwitchingCommitsWithSharedPathsKeepsTheSameFileTable() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repository = try await GitRepository.initialize(at: root)
        defer { try? FileManager.default.removeItem(at: root) }
        for (key, value) in [("user.name", "Fixture"), ("user.email", "fixture@example.invalid"), ("commit.gpgsign", "false")] {
            _ = try await repository.workflowRead(["config", key, value])
        }
        for revision in 1...3 {
            let paths = ["a-shared.txt"] + (0..<(revision * 12)).map { "revision-\(revision)-\($0).txt" }
            for path in paths {
                try "Revision \(revision)\n".write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
            }
            try await repository.stage(paths: paths)
            try await repository.commit(message: "Revision \(revision)")
        }

        let store = RepositoryStore(persistsSession: false, usesCheckedHistoryScope: true)
        defer { store.closeTransientSession() }
        store.repository = repository
        store.repositoryURL = root
        store.mode = "history"
        store.commits = try await repository.log(limit: 3)
        let commits = store.commits
        let host = NSHostingView(rootView: LogWindowContent(store: store).nativeFocusRoot())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1392, height: 836),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        try await waitForLayout(in: host) { self.find(LogChangedFilesTable.FileTable.self, in: host) != nil }
        let files = try XCTUnwrap(find(LogChangedFilesTable.FileTable.self, in: host))
        XCTAssertEqual(files.numberOfRows, 0)

        let history = try XCTUnwrap(find(CompactHistoryTableView.self, in: host))
        for index in 0..<24 {
            let row = index % commits.count
            let commit = commits[row]
            let previousSource = store.historyFileSource
            if index > 0 {
                // An event from the outgoing table must never replace the next
                // commit's default path, even if the files have a path in common.
                files.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            }
            history.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            XCTAssertNotEqual(store.historyFileSource, previousSource)
            let expectedCount = 1 + (commits.count - row) * 12
            window.setContentSize(NSSize(width: 1200 + CGFloat(index % 3) * 60, height: 750 + CGFloat(index % 2) * 60))
            try await waitForLayout(in: host) {
                store.historyFileDetails?.source == .commit(commit.hash)
                    && files.numberOfRows == expectedCount && files.selectedRow == 0
                    && store.diffText.contains("+Revision \(commits.count - row)")
            }
            XCTAssertTrue(find(LogChangedFilesTable.FileTable.self, in: host) === files)
            XCTAssertEqual(store.selectedCommitPath, "a-shared.txt")
        }

        let coordinator = try XCTUnwrap(files.coordinator)
        files.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        try await waitForLayout(in: host) { coordinator.model.sortOrder.first?.order == .forward }
        files.sortDescriptors = [NSSortDescriptor(key: "name", ascending: false)]
        try await waitForLayout(in: host) { files.selectedRow == files.numberOfRows - 1 }
        files.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        try await waitForLayout(in: host) { coordinator.model.sortOrder.isEmpty && files.selectedRow == 0 }
        files.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        try await waitForLayout(in: host) { coordinator.model.selection.count == 2 }
        let menu = try XCTUnwrap(coordinator.menu(for: files, row: 0))
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.count, 4)
        XCTAssertFalse(window.isVisible)
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    private func waitForLayout(in host: NSView, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw LayoutError.layoutDidNotSettle
    }

    private enum LayoutError: Error { case layoutDidNotSettle }
}
