import AppKit
import SwiftUI
import AuvGitLocalization
import XCTest
@testable import GitCore
@testable import AuvGit

/// Real SwiftUI sheet and clone prompts.
extension DialogAppearanceTests {
    func testRealSwiftUISheetUsesSharedOuterSilhouetteAndNativeDismissal() throws {
        try runApplicationFixture { try await self.verifyRealSheet() }
    }

    struct ClonePromptFixture: View {
        let store: RepositoryStore
        @ObservedObject var creation: RepositoryCreationOperation
        var body: some View {
            Text("Parent").frame(width: 500, height: 400)
                .auvGitSheet(isPresented: $creation.isPresented) { CreateRepositorySheet(store: store) }
                .background(RepositoryCreationAlerts(creation: creation))
                .disabled(!creation.isPresented) // Background project views cannot receive workspace actions.
        }
    }

    func testCloneAuthenticationReopensRealFormWithEditableCredentials() throws {
        try runApplicationFixture {
            let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
            app.setActivationPolicy(.regular)
            defer { app.setActivationPolicy(policy) }
            let defaults = UserDefaults.standard
            let keys = [CloneDestination.parentPreference, RepositoryCreationDraft.preference]
            let saved = keys.map { defaults.object(forKey: $0) }
            defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
            let store = RepositoryStore(persistsSession: false)
            defer { store.closeTransientSession() }
            var supplied: HTTPSCloneCredential?
            var attempts = 0
            let creation = RepositoryCreationOperation(store: store, createRepository: { _, _, _, credential, _ in
                supplied = credential
                attempts += 1
                throw GitError("fatal: could not read Username for 'https://example.invalid': terminal prompts disabled")
            })
            store.creationOperation = creation
            creation.prepare(initialClone: true)
            creation.source = "https://example.invalid/team/repo.git"
            creation.destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
            let projects = WorkspaceProjects(initial: store)
            let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            parent.contentView = NSHostingView(rootView: WorkspaceProjectsView(projects: projects, usesBorderlessToolbar: true))
            defer { DialogAppearance.endActiveSheet(in: parent); parent.close() }
            try await self.activateFixture(parent)
            creation.isPresented = true
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertNotNil(DialogAppearance.activeSheet(in: parent))
            creation.create()
            try await Task.sleep(for: .milliseconds(800))
            XCTAssertTrue(creation.authenticationRequested)
            XCTAssertTrue(creation.isPresented)
            let sheet = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: parent)))
            @MainActor func fields(_ view: NSView) -> [NSTextField] {
                (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
            }
            let inputs = fields(try XCTUnwrap(sheet.contentView)).filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
            let username = try XCTUnwrap(inputs.first { $0.accessibilityLabel() == workflowText("Username") })
            XCTAssertNotNil(inputs.first { $0 is NSSecureTextField })
            XCTAssertFalse(NativeFocusAppearance.isVisible(in: sheet))
            username.stringValue = "fixture-user"
            username.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: username))
            creation.password = "fixture-token"
            creation.saveCredential = false
            try await Task.sleep(for: .milliseconds(100))
            @MainActor func buttons(_ view: NSView) -> [NSButton] {
                (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons)
            }
            let retry = try XCTUnwrap(buttons(try XCTUnwrap(sheet.contentView)).first { $0.title == workflowText("Retry Clone") })
            XCTAssertTrue(retry.isEnabled)
            retry.performClick(nil)
            try await Task.sleep(for: .milliseconds(800))
            XCTAssertEqual(attempts, 2)
            XCTAssertEqual(supplied?.username, "fixture-user")
            XCTAssertEqual(supplied?.password, "fixture-token")
            let reopened = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: parent)))
            XCTAssertTrue(creation.authenticationRequested)
            XCTAssertTrue(creation.password.isEmpty)
            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: reopened.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            app.sendEvent(escape)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertFalse(creation.isPresented)
            XCTAssertFalse(creation.authenticationRequested)
            XCTAssertNil(DialogAppearance.activeSheet(in: parent))
        }
    }

    func testCloneReplacementAndRetryPresentRealAlertsAndAllowEscape() throws {
        try runApplicationFixture {
            let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
            app.setActivationPolicy(.regular)
            defer { app.setActivationPolicy(policy) }
            let defaults = UserDefaults.standard
            let keys = [CloneDestination.parentPreference, RepositoryCreationDraft.preference]
            let saved = keys.map { defaults.object(forKey: $0) }
            defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let target = root.appendingPathComponent("target"), trash = root.appendingPathComponent("trash")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try "keep".write(to: target.appendingPathComponent("keep.txt"), atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RepositoryStore(persistsSession: false)
            defer { store.closeTransientSession() }
            var attempts = 0
            let creation = RepositoryCreationOperation(store: store, trashItem: {
                try FileManager.default.moveItem(at: $0, to: trash)
            }) { _, _, url, _, _ in
                attempts += 1
                if attempts == 1 { throw GitError("fatal: remote repository unavailable") }
                return try await GitRepository.initialize(at: url)
            }
            store.creationOperation = creation
            creation.prepare(initialClone: true)
            creation.source = "https://example.invalid/team/repo.git"
            creation.destination = target.path
            let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            parent.contentView = NSHostingView(rootView: ClonePromptFixture(store: store, creation: creation))
            defer { DialogAppearance.endActiveSheet(in: parent); parent.close() }
            @MainActor func settle() async throws { try await Task.sleep(for: .milliseconds(500)) }
            @MainActor func buttons(_ view: NSView) -> [NSButton] {
                (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons)
            }
            @MainActor func action(_ title: String, in window: NSWindow) throws -> NSButton {
                try XCTUnwrap(buttons(try XCTUnwrap(window.contentView)).first { $0.title == workflowText(title) })
            }
            @MainActor func escape(_ window: NSWindow) throws {
                try app.sendEvent(XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
            }
            try await self.activateFixture(parent)
            creation.isPresented = true
            try await settle()
            let form = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: parent)))
            creation.create()
            try await settle()
            let replacement = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: form)))
            XCTAssertFalse(NativeFocusAppearance.isVisible(in: replacement))
            _ = try action("Move to Trash and Clone Again", in: replacement)
            try escape(replacement)
            try await settle()
            XCTAssertNil(creation.prompt)
            XCTAssertTrue(creation.isPresented)
            XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("keep.txt").path))
            creation.create()
            try await settle()
            let confirmed = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: form)))
            try action("Move to Trash and Clone Again", in: confirmed).performClick(nil)
            try await settle()
            XCTAssertFalse(creation.isPresented)
            XCTAssertEqual(attempts, 1)
            let retry = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: parent)))
            XCTAssertFalse(NativeFocusAppearance.isVisible(in: retry))
            let retryButton = try action("Retry Clone", in: retry)
            XCTAssertTrue(retryButton.isEnabled, "A background project's failure alert must remain interactive")
            retryButton.performClick(nil)
            try await settle()
            XCTAssertEqual(attempts, 2)
            XCTAssertFalse(creation.busy)
            XCTAssertNil(creation.prompt)
            XCTAssertNil(DialogAppearance.activeSheet(in: parent))
            XCTAssertNotNil(store.repository)
            XCTAssertEqual(try String(contentsOf: trash.appendingPathComponent("keep.txt")), "keep")
        }
    }
}
