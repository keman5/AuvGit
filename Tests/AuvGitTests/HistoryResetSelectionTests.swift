import AppKit
import SwiftUI
import XCTest
import AuvGitLocalization
@testable import AuvGit
@testable import GitCore

@MainActor
final class HistoryResetSelectionTests: XCTestCase {
    func testCurrentCommitMixedResetKeepsSelectedCommitAndUnstagesChanges() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root)
        for (key, value) in [("user.name", "Reset Tester"), ("user.email", "reset@example.invalid"), ("commit.gpgsign", "false")] {
            _ = try await repo.workflowRead(["config", key, value])
        }
        _ = try await repo.workflowRead(["branch", "-M", "main"])
        let file = root.appendingPathComponent("file.txt")
        for content in ["parent", "tip"] {
            try content.write(to: file, atomically: true, encoding: .utf8)
            try await repo.stage(paths: ["file.txt"])
            try await repo.commit(message: content)
        }
        try "staged".write(to: file, atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["file.txt"])
        let commits = try await repo.log(limit: 1, ref: "HEAD")
        let current = try XCTUnwrap(commits.first)
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        await store.open(root)
        let resolved = try await store.historyResetRequest(advanced: true, targetCommit: current)
        let request = try XCTUnwrap(resolved)
        XCTAssertEqual(request.context.reference, "refs/heads/main")
        let host = NSHostingView(rootView: HistoryResetSheet(store: store, request: request).nativeFocusRoot())
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 550)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        func button(_ title: String, in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == title { return button }
            return view.subviews.lazy.compactMap { button(title, in: $0) }.first
        }
        host.layoutSubtreeIfNeeded()
        for title in ["Select parent to undo this commit", "选择父提交，撤销当前提交", "選擇父提交，撤銷目前的提交", "親コミットを選択して現在のコミットを取り消す"] {
            XCTAssertNil(button(title, in: host))
        }
        let confirm = try XCTUnwrap(button(L10n.text("confirm", table: "HistoryReset"), in: host))
        XCTAssertTrue(confirm.isEnabled, "The reset context must be ready on the first layout")
        confirm.performClick(nil)
        let deadline = ContinuousClock.now + .seconds(10)
        while (store.isBusy || !store.files.contains(where: { $0.path == "file.txt" && $0.isUnstaged })) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let head = try await repo.workflowRevision("HEAD")
        let status = try await repo.status()
        XCTAssertEqual(head, current.hash)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "staged")
        XCTAssertTrue(status.contains { $0.path == "file.txt" && $0.isUnstaged && !$0.isStaged })
        XCTAssertNil(store.error)
    }

    func testMixedResetFromHistoryMenuSurvivesSameRepositoryRefresh() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root)
        for (key, value) in [("user.name", "Reset Tester"), ("user.email", "reset@example.invalid"), ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null")] {
            _ = try await repo.workflowRead(["config", key, value])
        }
        let file = root.appendingPathComponent("file.txt")
        for content in ["parent", "local tip"] {
            try content.write(to: file, atomically: true, encoding: .utf8)
            try await repo.stage(paths: ["file.txt"])
            try await repo.commit(message: content)
        }
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true)
        defer { store.closeTransientSession() }
        await store.open(root)
        let parent = try await repo.workflowRevision("HEAD^")
        store.selectedCommit = parent
        store.selectJournalRows([parent])
        var target: (action: HistoryAction, commit: GitCommit)?
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: .init("history")))
        let commits = store.commits
        let graph = CommitGraph(commits: commits)
        let styles = HistoryGraphStylePlan(commits: commits, remoteBranchNames: [])
        let repositoryIdentity = store.graphRepositoryIdentity
        func history(generation: UUID, repositoryIdentity: UUID, rows: [GitCommit]? = nil) -> NativeCompactHistoryTable {
            NativeCompactHistoryTable(commits: rows ?? commits, graph: graph, styles: styles,
                selection: .constant(parent), navigationGeneration: generation,
                graphWidth: 24, nameWidth: 70, dateWidth: 65, showAvatars: false, showNames: true,
                showRemoteLabels: true, showTagLabels: true, isBusy: false, hasMore: false, isLoading: false,
                onLoadMore: {}, onAction: { action, commit in
                    target = (action, commit)
                }, repositoryIdentity: repositoryIdentity)
        }
        let coordinator = history(generation: UUID(), repositoryIdentity: repositoryIdentity).makeCoordinator()
        coordinator.table = table
        table.dataSource = coordinator
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: try XCTUnwrap(commits.firstIndex { $0.hash == parent })), byExtendingSelection: false)
        let menu = NSMenu()
        coordinator.menuNeedsUpdate(menu)
        let item = try XCTUnwrap(menu.items.first { ($0.representedObject as? NativeCompactHistoryTable.Coordinator.MenuCommand)?.action == .resetAdvanced })
        XCTAssertTrue(item.isEnabled)
        coordinator.parent = history(generation: UUID(), repositoryIdentity: UUID())
        coordinator.performAction(item)
        XCTAssertNil(target, "An open reset menu must never target a different repository, even with the same commits")

        // A refresh can temporarily remove the selected commit from visible rows
        // while the menu is open. The captured target remains valid in this repository.
        coordinator.parent = history(generation: UUID(), repositoryIdentity: repositoryIdentity, rows: [])
        coordinator.performAction(item)

        let captured = try XCTUnwrap(target, "Refreshing history in the same repository must preserve the reset menu target")
        let resolved = try await store.historyResetRequest(advanced: captured.action == .resetAdvanced, targetCommit: captured.commit)
        let request = try XCTUnwrap(resolved)
        XCTAssertEqual(request.commit.hash, parent)
        let host = NSHostingView(rootView: HistoryResetSheet(store: store, request: request).nativeFocusRoot())
        host.frame = NSRect(x: 0, y: 0, width: 360, height: 480)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func confirmation(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == L10n.text("confirm", table: "HistoryReset") { return button }
            return view.subviews.lazy.compactMap(confirmation).first
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while confirmation(in: host)?.isEnabled != true, ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        let confirm = try XCTUnwrap(confirmation(in: host))
        XCTAssertTrue(confirm.isEnabled)
        confirm.performClick(nil)
        while store.isBusy || !store.files.contains(where: { $0.path == "file.txt" && $0.isUnstaged }) {
            if ContinuousClock.now >= deadline { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let head = try await repo.workflowRevision("HEAD")
        XCTAssertEqual(head, parent)
        XCTAssertTrue(store.files.contains { $0.path == "file.txt" && $0.isUnstaged && !$0.isStaged })
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "local tip")
    }
}
