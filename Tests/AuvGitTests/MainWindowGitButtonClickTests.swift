import AppKit
import SwiftUI
import XCTest
@testable import GitCore
@testable import AuvGit

/// Keeps native clicks, SwiftUI accessibility limits and action-route coverage distinct.
@MainActor
final class MainWindowGitButtonClickTests: XCTestCase {
    func testShellToolbarCreateReservesWidthForItsFullTitle() {
        _ = NSApplication.shared
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        let main = MainWindow(store: store)
        let create = ShellToolbarCommand(id: "create", title: "创建", symbol: "folder.badge.plus", enabled: true, action: {})
        let title = NSHostingView(rootView: Text(create.title).font(AuvGitStyle.captionMediumFont))
        let labeled = NSHostingView(rootView: main.shellCommandLabel(create, showsText: true))
        let iconOnly = NSHostingView(rootView: main.shellCommandLabel(create, showsText: false))

        XCTAssertGreaterThanOrEqual(labeled.fittingSize.width, 19 + 3 + title.fittingSize.width + 10)
        XCTAssertEqual(iconOnly.fittingSize.width, 32)
    }

    /// These are the production toolbar callbacks. They are action-route coverage,
    /// separate from physical/AX button coverage.
    func testUnshownShellToolbarActionRoutesChangeIndexRefreshFilesAndSelectCommitMode() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Toolbar-Routes-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await GitRepository.initialize(at: root)
        for (key, value) in [("user.name", "Toolbar Route Fixture"), ("user.email", "toolbar-route@example.test"), ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null")] {
            _ = try await repository.workflowRead(["config", key, value])
        }
        try "base\n".write(to: root.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try await repository.stage(paths: ["tracked.txt"])
        try await repository.commit(message: "base")
        let headBefore = try await repository.workflowRevision("HEAD")
        try "changed\n".write(to: root.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        let store = RepositoryStore(persistsSession: false)
        store.setApplicationActive(false)
        await store.open(root)
        defer { store.closeTransientSession() }
        let preference = "window.borderlessToolbar.v1"
        let previous = UserDefaults.standard.object(forKey: preference)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: preference) }
            else { UserDefaults.standard.removeObject(forKey: preference) }
        }
        let model = BorderlessToolbarModel(original: nil)
        let host = NSHostingView(rootView: MainWindow(store: store, usesBorderlessToolbar: true, shellToolbarModel: model).nativeFocusRoot())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        let wasActive = NSApp.isActive
        let keyWindow = NSApp.keyWindow
        defer { window.contentView = nil; window.close() }
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(15))
        }
        func command(_ id: String) throws -> ShellToolbarCommand {
            try XCTUnwrap(model.commands.first { $0.id == id })
        }
        XCTAssertTrue(try command("stage").enabled)
        try command("stage").action()
        try await waitUntil("stage", store: store) { !store.isBusy && store.files.contains { $0.path == "tracked.txt" && $0.isStaged } }
        let staged = try await repository.workflowRead(["diff", "--cached", "--name-only"])
        XCTAssertEqual(staged.trimmingCharacters(in: .whitespacesAndNewlines), "tracked.txt")
        try command("unstage").action()
        try await waitUntil("unstage", store: store) { !store.isBusy && store.files.contains { $0.path == "tracked.txt" && !$0.isStaged && $0.isUnstaged } }
        let index = try await repository.workflowRead(["diff", "--cached", "--name-only"])
        XCTAssertTrue(index.isEmpty)
        try "new file\n".write(to: root.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        try command("refresh").action()
        try await waitUntil("refresh", store: store) { store.files.contains { $0.path == "new.txt" && $0.isUntracked } }
        store.mode = "history"
        try command("commit").action()
        XCTAssertEqual(store.mode, "workspace", "The toolbar Commit command selects the workspace editor; it does not create a commit")
        let headAfter = try await repository.workflowRevision("HEAD")
        XCTAssertEqual(headAfter, headBefore)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(NSApp.isActive, wasActive)
        XCTAssertTrue(NSApp.keyWindow === keyWindow)
    }

    func testNativeBranchDisclosureButtonClicksInBackgroundWindow() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-ButtonClick-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await GitRepository.initialize(at: root)
        for (key, value) in [("user.name", "Button Click Fixture"), ("user.email", "button-click@example.test"), ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null")] {
            _ = try await repository.workflowRead(["config", key, value])
        }
        try "before\n".write(to: root.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try await repository.stage(paths: ["tracked.txt"])
        try await repository.commit(message: "fixture")
        try "after\n".write(to: root.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)

        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true)
        store.setApplicationActive(false)
        await store.open(root)
        await store.refresh()
        defer { store.closeTransientSession() }

        let toolbarPreference = UserDefaults.standard.object(forKey: "window.borderlessToolbar.v1")
        defer {
            if let toolbarPreference { UserDefaults.standard.set(toolbarPreference, forKey: "window.borderlessToolbar.v1") }
            else { UserDefaults.standard.removeObject(forKey: "window.borderlessToolbar.v1") }
        }
        let host = NSHostingView(rootView: MainWindow(store: store, usesBorderlessToolbar: true, shellToolbarModel: BorderlessToolbarModel(original: nil)).nativeFocusRoot())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        let wasActive = NSApplication.shared.isActive
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(15))
        }

        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(NSApplication.shared.keyWindow === window)
        XCTAssertEqual(NSApplication.shared.isActive, wasActive)
        XCTAssertFalse(store.files.isEmpty)
        let table = try XCTUnwrap(descendants(host).compactMap { $0 as? NativeBranchTable.Table }.first)
        let disclosure = try XCTUnwrap(descendants(table).compactMap { $0 as? NSButton }.first {
            $0.identifier?.rawValue == "group:local"
        })
        XCTAssertEqual(table.numberOfRows, 2)
        disclosure.performClick(nil)
        try await Task.sleep(for: .milliseconds(40))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(table.numberOfRows, 1, "The native disclosure button should collapse the branch group")
        disclosure.performClick(nil)
        try await Task.sleep(for: .milliseconds(40))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(table.numberOfRows, 2, "The native disclosure button should reopen the branch group")
        XCTAssertFalse(NSApplication.shared.keyWindow === window)
        XCTAssertEqual(NSApplication.shared.isActive, wasActive)
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func waitUntil(_ step: String, store: RepositoryStore, _ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        let files = store.files.map { "\($0.path) staged=\($0.isStaged) unstaged=\($0.isUnstaged) untracked=\($0.isUntracked)" }
        XCTFail("Timed out waiting for the production toolbar \(step) action to finish; isBusy=\(store.isBusy) files=\(files) error=\(store.error ?? "nil")")
    }

}
