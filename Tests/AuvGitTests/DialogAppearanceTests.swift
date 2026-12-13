import AppKit
import SwiftUI
import AuvGitLocalization
import XCTest
@testable import GitCore
@testable import AuvGit

@MainActor
final class DialogAppearanceTests: XCTestCase {
    final class ResetSheetModel: ObservableObject {
        @Published var request: HistoryResetRequest?
    }

    struct ResetSheetFixture: View {
        @ObservedObject var model: ResetSheetModel
        let store: RepositoryStore
        var body: some View {
            Text("Reset parent").frame(width: 650, height: 600)
                .auvGitSheet(item: $model.request) { HistoryResetSheet(store: store, request: $0) }
        }
    }

    func testAdvancedResetClickTargetsKeyboardCancelAndSoftReset() throws {
        try runApplicationFixture {
            let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
            app.setActivationPolicy(.regular)
            defer { app.setActivationPolicy(policy) }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let repo = try await GitRepository.initialize(at: root)
            for (key, value) in [("user.name", "Reset Fixture"), ("user.email", "fixture@example.invalid"), ("commit.gpgsign", "false")] {
                _ = try await repo.workflowRead(["config", key, value])
            }
            _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", "Base"])
            let commits = try await repo.log()
            let commit = try XCTUnwrap(commits.first)
            _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", "Second"])
            let originalHead = try await repo.workflowRevision("HEAD")
            let draft = root.appendingPathComponent("draft.txt")
            try "Staged content".write(to: draft, atomically: true, encoding: .utf8)
            try await repo.stage(paths: ["draft.txt"])
            try "Unstaged content".write(to: draft, atomically: true, encoding: .utf8)
            let store = RepositoryStore(persistsSession: false)
            defer { store.closeTransientSession() }
            await store.open(root)
            let model = ResetSheetModel()
            let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            parent.contentView = NSHostingView(rootView: ResetSheetFixture(model: model, store: store))
            defer { DialogAppearance.endActiveSheet(in: parent); parent.close() }
            try await self.activateFixture(parent)
            model.request = HistoryResetRequest(commit: commit, repositoryURL: try XCTUnwrap(store.repositoryURL), advanced: true)
            for _ in 0..<60 { try await Task.sleep(for: .milliseconds(10)) }
            let panel = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: parent)))
            let content = try XCTUnwrap(panel.contentView)
            @MainActor func buttons(_ view: NSView) -> [NSButton] { (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons) }
            let actions = buttons(content)
            XCTAssertFalse(panel.firstResponder is NSControl)
            let confirm = try XCTUnwrap(actions.first { $0.title == L10n.text("confirm", table: "HistoryReset") })
            XCTAssertTrue(confirm.isEnabled)
            for mode in GitResetMode.allCases {
                let button = try XCTUnwrap(actions.first { $0.title == L10n.text(mode.rawValue, table: "HistoryReset") })
                for x in [CGFloat(8), button.bounds.maxX - 8] {
                    let point = button.convert(NSPoint(x: x, y: button.bounds.midY), to: content.superview)
                    XCTAssertTrue(content.hitTest(point) === button, "Radio \(mode) icon and label must receive clicks")
                }
                button.performClick(nil)
                for _ in 0..<5 { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(button.state, .on)
                XCTAssertEqual(actions.filter { ($0 as? KeyViewProxy.Button)?.isRadio == true && $0.state == .on }.count, 1)
            }
            let cancel = try XCTUnwrap(actions.first { $0.title == workflowText("Cancel") })
            let point = cancel.convert(NSPoint(x: cancel.bounds.midX, y: cancel.bounds.midY), to: content.superview)
            XCTAssertTrue(content.hitTest(point) === cancel)
            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            XCTAssertTrue(panel.performKeyEquivalent(with: escape))
            for _ in 0..<30 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(model.request)
            let head = try await repo.workflowRevision("HEAD")
            XCTAssertEqual(head, originalHead)

            // Present again and exercise the real confirm path using a safe
            // soft reset, keeping both staged and unstaged fixture contents.
            model.request = HistoryResetRequest(commit: commit, repositoryURL: try XCTUnwrap(store.repositoryURL), advanced: true)
            for _ in 0..<60 { try await Task.sleep(for: .milliseconds(10)) }
            let resetPanel = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: parent)))
            let resetContent = try XCTUnwrap(resetPanel.contentView)
            let resetActions = buttons(resetContent)
            let soft = try XCTUnwrap(resetActions.first { $0.title == L10n.text("soft", table: "HistoryReset") })
            XCTAssertFalse(resetPanel.firstResponder is NSControl)
            resetPanel.recalculateKeyViewLoop()
            let tab = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: resetPanel.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
            for _ in 0..<10 {
                NSApp.sendEvent(tab)
                if resetPanel.firstResponder === soft { break }
            }
            XCTAssertTrue(resetPanel.firstResponder === soft)
            let space = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: resetPanel.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
            soft.keyDown(with: space)
            for _ in 0..<5 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(soft.state, .on)
            let reset = try XCTUnwrap(resetActions.first { $0.title == L10n.text("confirm", table: "HistoryReset") })
            XCTAssertTrue(reset.isEnabled)
            let resetPoint = reset.convert(NSPoint(x: reset.bounds.midX, y: reset.bounds.midY), to: resetContent.superview)
            XCTAssertTrue(resetContent.hitTest(resetPoint) === reset)
            reset.performClick(nil)
            for _ in 0..<300 {
                try await Task.sleep(for: .milliseconds(10))
                if model.request == nil && !store.isBusy { break }
            }
            XCTAssertNil(model.request)
            XCTAssertFalse(store.isBusy)
            XCTAssertNil(store.error)
            let resetHead = try await repo.workflowRevision("HEAD")
            let staged = try await repo.workflowRead(["show", ":draft.txt"])
            XCTAssertEqual(resetHead, commit.hash)
            XCTAssertEqual(staged, "Staged content")
            XCTAssertEqual(try String(contentsOf: draft, encoding: .utf8), "Unstaged content")
        }
    }

    func testLatePrimaryRegistrationOverridesRewrittenCancelShortcut() throws {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 180),
                             styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: window.contentLayoutRect)
        window.contentView = content
        let cancel = KeyViewProxy.Button(title: "Cancel", target: nil, action: nil)
        cancel.declaredKeyEquivalent = "\u{1b}"
        cancel.keyEquivalent = "\u{1b}"
        content.addSubview(cancel)
        DialogAppearance.configureDefaultButton(in: window)
        XCTAssertTrue(window.defaultButtonCell === cancel.cell)
        cancel.keyEquivalent = "\r" // AppKit can rewrite the early default's live shortcut.
        let pull = KeyViewProxy.Button(title: "Pull", target: nil, action: nil)
        pull.declaredKeyEquivalent = "\r"; pull.keyEquivalent = "\r"; pull.isPrimaryAction = true
        content.addSubview(pull)
        DialogAppearance.configureDefaultButton(in: window)
        XCTAssertTrue(window.defaultButtonCell === pull.cell)
        pull.isEnabled = false
        DialogAppearance.configureDefaultButton(in: window)
        XCTAssertTrue(window.defaultButtonCell === cancel.cell)
        pull.isEnabled = true
        DialogAppearance.configureDefaultButton(in: window)
        XCTAssertTrue(window.defaultButtonCell === pull.cell)
        var cancelled = false
        cancel.activate = { cancelled = true }
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(cancel.performKeyEquivalent(with: escape))
        XCTAssertTrue(cancelled)
    }

    func testPullDefaultActionIsPullWithoutTakingKeyboardFocus() throws {
        try runApplicationFixture {
            _ = NSApplication.shared
            let policy = NSApp.activationPolicy()
            NSApp.setActivationPolicy(.regular)
            defer { NSApp.setActivationPolicy(policy) }
            var executed: NetworkOperation?
            var cancelled = false
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: PullOperationConfirmation(hint: nil, cancel: { cancelled = true }, execute: { executed = $0 }).nativeFocusRoot())
            defer { window.close() }
            try await self.activateFixture(window)
            try await Task.sleep(for: .milliseconds(150))
            DialogAppearance.configureDefaultButton(in: window)
            let cell = try XCTUnwrap(window.defaultButtonCell)
            XCTAssertEqual(cell.keyEquivalent, "\r", "Pull must be the default, not Cancel or Fetch")
            XCTAssertTrue(window.firstResponder === window)
            XCTAssertFalse(NativeFocusAppearance.isVisible(in: window))
            let button = try XCTUnwrap(cell.controlView as? NSButton)
            XCTAssertEqual(button.title, networkText("pull"))
            let tab = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
            NSApp.sendEvent(tab)
            XCTAssertTrue(NativeFocusAppearance.isVisible(in: window))
            XCTAssertTrue(window.firstResponder is KeyViewProxy.Button)
            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            XCTAssertTrue(window.performKeyEquivalent(with: escape))
            XCTAssertTrue(cancelled)
            window.makeFirstResponder(window)
            let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            XCTAssertTrue(window.performKeyEquivalent(with: enter))
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(executed, .pull)
        }
    }

    func testRemoteBranchNamePromptUsesClickableNativeSaveButton() throws {
        try runApplicationFixture {
            let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
            app.setActivationPolicy(.regular)
            defer { app.setActivationPolicy(policy) }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let repo = try await GitRepository.initialize(at: root)
            for (key, value) in [("user.name", "Branch Fixture"), ("user.email", "fixture@example.invalid"), ("commit.gpgsign", "false")] {
                _ = try await repo.workflowRead(["config", key, value])
            }
            _ = try await repo.workflowRead(["commit", "--allow-empty", "-m", "Base"])
            let oid = try await repo.workflowRevision("HEAD")
            _ = try await repo.workflowRead(["remote", "add", "origin", "/unused-local-remote"])
            _ = try await repo.workflowRead(["update-ref", "refs/remotes/origin/website/app-store", oid])
            try "Unsaved workspace draft".write(to: root.appendingPathComponent("draft.txt"), atomically: true, encoding: .utf8)
            let store = RepositoryStore(persistsSession: false)
            defer { store.closeTransientSession() }
            await store.open(root)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: MainWindow(store: store, usesBorderlessToolbar: true).nativeFocusRoot())
            window.contentView = host; window.center()
            defer { DialogAppearance.endActiveSheet(in: window); window.close() }
            try await self.activateFixture(window)
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            @MainActor func branchCoordinator(in view: NSView) -> NativeBranchTable.Coordinator? {
                if let table = view as? NSTableView, let coordinator = table.delegate as? NativeBranchTable.Coordinator { return coordinator }
                return view.subviews.lazy.compactMap { branchCoordinator(in: $0) }.first
            }
            let coordinator = try XCTUnwrap(branchCoordinator(in: host))
            let row = try XCTUnwrap(coordinator.rows.firstIndex { $0.id == "remote:origin/website/app-store" })
            let menu = try XCTUnwrap(coordinator.menu(row: row))
            coordinator.performMenuAction(try XCTUnwrap(menu.items.first))
            for _ in 0..<40 { try await Task.sleep(for: .milliseconds(10)) }
            let sheet = try XCTUnwrap(DialogAppearance.activeSheet(in: window))
            let visible = DialogAppearance.visibleWindow(for: sheet)
            let button = try XCTUnwrap(visible.defaultButtonCell?.controlView as? KeyViewProxy.Button)
            XCTAssertTrue(button.isEnabled)
            XCTAssertEqual(button.keyEquivalent, "\r")
            XCTAssertGreaterThanOrEqual(button.frame.width, AuvGitDialogButtonStyle.minimumWidth)
            let content = try XCTUnwrap(visible.contentView)
            let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: content.superview)
            XCTAssertTrue(content.hitTest(point) === button, "The visible Continue button must receive mouse hits")
            let operationCount = store.operationLog.filter { $0.userInitiated }.count
            button.performClick(nil)
            for _ in 0..<300 where store.operationLog.filter({ $0.userInitiated }).count == operationCount || store.isBusy {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThan(store.operationLog.filter { $0.userInitiated }.count, operationCount)
            XCTAssertFalse(store.isBusy)
            XCTAssertNil(store.error)
            let created = try await repo.workflowRevision("refs/heads/website/app-store")
            let current = try await repo.currentBranch()
            XCTAssertEqual(created, oid); XCTAssertEqual(current, "website/app-store")
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("draft.txt"), encoding: .utf8), "Unsaved workspace draft")
        }
    }

    final class PullSheetModel: ObservableObject {
        @Published var presented = false
        var operations: [NetworkOperation] = []
        var cancellations = 0
    }

    struct PullSheetFixture: View {
        @ObservedObject var model: PullSheetModel
        var body: some View {
            Text("Parent").frame(width: 500, height: 400)
                .auvGitSheet(isPresented: $model.presented) {
                    PullOperationConfirmation(hint: nil, cancel: {
                        model.cancellations += 1; model.presented = false
                    }, execute: {
                        model.operations.append($0); model.presented = false
                    })
                }
        }
    }
}
