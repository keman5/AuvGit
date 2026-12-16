import AppKit
import SwiftUI
import XCTest
@testable import AuvGit
@testable import GitCore

@MainActor
final class MainWindowHistoryShortcutTests: XCTestCase {
    func testSelectedHistoryCommitReceivesResetShortcutsInMainWindow() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Shortcut-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await GitRepository.initialize(at: root)
        for (key, value) in [("user.name", "History Fixture"), ("user.email", "fixture@example.test"),
                             ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null")] {
            _ = try await repository.workflowRead(["config", key, value])
        }
        for subject in ["Parent", "Tip"] {
            try subject.write(to: root.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
            try await repository.stage(paths: ["tracked.txt"])
            try await repository.commit(message: subject)
        }
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true)
        defer { store.closeTransientSession() }
        store.setApplicationActive(false)
        await store.open(root)
        let tip = try await repository.workflowRevision("HEAD")
        let parent = try await repository.workflowRevision("HEAD^")
        let wasActive = NSApp.isActive
        let host = NSHostingView(rootView: MainWindow(store: store, usesBorderlessToolbar: true).nativeFocusRoot())
        let window = ShortcutTestWindow(contentRect: NSRect(x: -4000, y: -4000, width: 1280, height: 860),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        try await settle(host) { self.descendant(CompactHistoryTableView.self, in: host)?.numberOfRows == 2 }
        let table = try XCTUnwrap(descendant(CompactHistoryTableView.self, in: host))
        let history = try XCTUnwrap(descendant(HistoryKeyboardRegion.RegionView.self, in: host))
        let workspace = try XCTUnwrap(descendant(WorkspaceKeyboardRegion.RegionView.self, in: host))
        NativeFocusAppearance.forWindow(window).preserveExplicitFocus()
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        try await settle(host) { store.selectedCommit == parent }
        XCTAssertTrue(window.firstResponder === table)
        let binding = ShortcutCommand.resetAdvanced.defaultBinding
        window.simulatesKeyWindow = true
        XCTAssertTrue(WorkspaceAdvancedResetHotKey.targetWindow(window, appIsActive: true, binding: binding) === window)
        XCTAssertNil(WorkspaceAdvancedResetHotKey.targetWindow(window, appIsActive: false, binding: binding))
        XCTAssertNil(WorkspaceAdvancedResetHotKey.targetWindow(window, appIsActive: true,
                                                               binding: .init(key: "r", modifiers: 3, enabled: false)))
        XCTAssertNil(WorkspaceAdvancedResetHotKey.targetWindow(window, appIsActive: true,
                                                               binding: .init(key: "r", modifiers: 7)))
        XCTAssertTrue(window.makeFirstResponder(window))
        XCTAssertNil(WorkspaceAdvancedResetHotKey.targetWindow(window, appIsActive: true, binding: binding))
        XCTAssertTrue(window.makeFirstResponder(table))
        window.simulatesKeyWindow = false
        for (characters, modifiers) in [("R", NSEvent.ModifierFlags([.command, .shift])), ("r", .command)] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 15))
            store.isBusy = true
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            // The Git operation has completed. The nested history view still
            // holds its previous rendering until the next layout cycle.
            store.isBusy = false
            let remaining = history.handle(event)
            if let remaining { XCTAssertNil(workspace.handle(remaining)) }
            try await settle(host) { DialogAppearance.activeSheet(in: window) != nil }
            let sheet = try XCTUnwrap(DialogAppearance.activeSheet(in: window))
            XCTAssertNotNil(sheet.contentView)
            XCTAssertEqual(store.selectedCommit, parent)
            DialogAppearance.endActiveSheet(in: window)
            try await settle(host) { DialogAppearance.activeSheet(in: window) == nil }
            XCTAssertTrue(window.makeFirstResponder(table))
        }
        NotificationCenter.default.post(name: .auvGitWorkspaceShortcut, object: ShortcutCommand.resetAdvanced.rawValue,
                                        userInfo: ["window": window])
        try await settle(host) { DialogAppearance.activeSheet(in: window) != nil }
        let shortcutSheet = try XCTUnwrap(DialogAppearance.activeSheet(in: window))
        XCTAssertNotNil(shortcutSheet.contentView)
        XCTAssertEqual(store.selectedCommit, parent)
        DialogAppearance.endActiveSheet(in: window)
        try await settle(host) { DialogAppearance.activeSheet(in: window) == nil }
        let current = try await repository.workflowRevision("HEAD")
        XCTAssertEqual(current, tip)
        XCTAssertEqual(NSApp.isActive, wasActive)
    }

    private func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { self.descendant(type, in: $0) }.first
    }

    private func settle(_ host: NSView, until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        } while ContinuousClock.now < deadline
        XCTFail("The workspace UI did not reach the expected state", file: file, line: line)
    }
}
