import AppKit
import SwiftUI
import XCTest
@testable import GitCore
@testable import AuvGit

/// Exercises production sheet controls without ordering a test window on screen.
@MainActor
final class HiddenSheetButtonClickTests: XCTestCase {
    @MainActor private final class Host {
        let content: NSHostingView<AnyView>
        let window: NSWindow
        let wasActive: Bool

        init<V: View>(_ view: V) {
            _ = NSApplication.shared
            wasActive = NSApp.isActive
            content = NSHostingView(rootView: AnyView(view.nativeFocusRoot()))
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = content
        }

        func close() {
            XCTAssertFalse(window.isVisible, "The test host must never appear on screen")
            XCTAssertEqual(NSApp.isActive, wasActive, "Clicking sheet controls must not activate the app")
            window.contentView = nil
            window.close()
        }

        func settle() async throws {
            for _ in 0..<6 {
                content.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
        }

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        var buttons: [KeyViewProxy.Button] { descendants(content).compactMap { $0 as? KeyViewProxy.Button } }

        func button(_ title: String) throws -> KeyViewProxy.Button {
            try XCTUnwrap(buttons.first { $0.title == title }, "Expected production control: \(title)")
        }

        func enter(_ value: String, label: String) throws {
            let field = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }
                .first { $0.isEditable && ($0.accessibilityLabel() == label || $0.placeholderString == label) })
            field.stringValue = value
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
    }

    private func repository(at root: URL) async throws -> GitRepository {
        let repository = try await GitRepository.initialize(at: root)
        for (key, value) in [("user.name", "Hidden Sheet Audit"), ("user.email", "hidden-sheet@example.test"),
                             ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null")] {
            _ = try await repository.workflowRead(["config", key, value])
        }
        _ = try await repository.workflowRead(["branch", "-M", "main"])
        return repository
    }

    private func commit(_ repository: GitRepository, text: String) async throws -> String {
        try text.write(to: repository.url.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try await repository.stage(paths: ["tracked.txt"])
        try await repository.commit(message: text)
        return try await repository.workflowRevision("HEAD")
    }

    private func store(for repository: GitRepository) async throws -> RepositoryStore {
        let store = RepositoryStore(persistsSession: false)
        store.setApplicationActive(false)
        store.repository = repository
        store.repositoryURL = repository.url
        store.files = try await repository.status()
        return store
    }

    private func waitUntil(_ description: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<400 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("Timed out waiting for \(description)")
    }

    private func remoteRevision(_ bare: URL, root: URL, ref: String) async throws -> String {
        try await GitProcess.run(at: root, arguments: ["--git-dir=" + bare.path, "rev-parse", "--verify", ref]).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testFirstPushButtonValidatesDestinationAndPushesChosenBranch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Hidden-FirstPush-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await repository(at: root.appendingPathComponent("local"))
        let bare = root.appendingPathComponent("remote.git")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", bare.path])
        _ = try await repository.workflowRead(["remote", "add", "origin", bare.path])
        let expectedCommit = try await commit(repository, text: "first push from hidden UI\n")
        let preparedRequest = try await repository.firstPushRequest()
        let request = try XCTUnwrap(preparedRequest)
        let store = try await store(for: repository)
        defer { store.closeTransientSession() }
        var closed = false
        let host = Host(FirstBranchPushSheet(store: store, prompt: .init(repository: repository, request: request), close: { closed = true }))
        defer { host.close() }
        try await host.settle()
        let push = try host.button(networkText("executePush"))
        XCTAssertTrue(push.isEnabled)
        try host.enter("   ", label: sidebarRefinementText("Remote Branch"))
        try await host.settle()
        XCTAssertFalse(push.isEnabled, "Whitespace-only destinations must disable the actual push button")
        try host.enter("  release/ui-click  ", label: sidebarRefinementText("Remote Branch"))
        try await host.settle()
        XCTAssertTrue(push.isEnabled)
        XCTAssertFalse(host.window.isVisible)
        push.performClick(nil)
        try await waitUntil("the first push callback and operation completion") { closed && !store.isBusy }
        XCTAssertNil(store.error)
        let remoteCommit = try await remoteRevision(bare, root: root, ref: "refs/heads/release/ui-click")
        let upstream = try await repository.workflowRead(["rev-parse", "--abbrev-ref", "@{upstream}"])
        XCTAssertEqual(remoteCommit, expectedCommit)
        XCTAssertEqual(upstream.trimmingCharacters(in: .whitespacesAndNewlines), "origin/release/ui-click")
        let status = try await repository.status()
        XCTAssertTrue(status.isEmpty)
    }

    func testFirstPushCancelAndRetargetedRepositoryCannotDispatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Hidden-Push-Cancel-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await repository(at: root.appendingPathComponent("first"))
        _ = try await commit(repository, text: "base\n")
        _ = try await repository.workflowRead(["remote", "add", "origin", root.appendingPathComponent("unused.git").path])
        let preparedRequest = try await repository.firstPushRequest()
        let request = try XCTUnwrap(preparedRequest)
        let store = try await store(for: repository)
        defer { store.closeTransientSession() }
        var cancelled = 0
        var submissions = 0
        let host = Host(FirstBranchPushSheet(store: store, prompt: .init(repository: repository, request: request),
                                            close: { cancelled += 1 }, submit: { _, _ in submissions += 1 }))
        defer { host.close() }
        try await host.settle()
        let push = try host.button(networkText("executePush"))
        store.isBusy = true
        try await host.settle()
        XCTAssertFalse(push.isEnabled)
        XCTAssertTrue(try host.button(networkText("cancel")).isEnabled,
                      "The shared DialogButton policy keeps cancellation available while other actions are busy")
        store.isBusy = false
        try await host.settle()
        try host.button(networkText("cancel")).performClick(nil)
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(submissions, 0)
        let replacement = try await self.repository(at: root.appendingPathComponent("replacement"))
        store.repository = replacement
        // Keep the captured sheet mounted so the production identity guard is exercised.
        push.performClick(nil)
        XCTAssertEqual(submissions, 0, "A captured first-push prompt cannot act on a replaced repository")
        let status = try await repository.status()
        XCTAssertTrue(status.isEmpty)
    }

    func testForcePushCancelAndExecuteButtonsPreserveThenPublishPinnedCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Hidden-ForcePush-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await repository(at: root.appendingPathComponent("local"))
        let bare = root.appendingPathComponent("remote.git")
        _ = try await GitProcess.run(at: root, arguments: ["init", "--bare", bare.path])
        _ = try await repository.workflowRead(["remote", "add", "origin", bare.path])
        let base = try await commit(repository, text: "base\n")
        _ = try await repository.workflowRead(["push", "--set-upstream", "origin", "main"])
        let remoteBefore = try await commit(repository, text: "remote commit\n")
        _ = try await repository.workflowRead(["push", "origin", "main"])
        _ = try await repository.workflowRead(["reset", "--hard", base])
        let local = try await commit(repository, text: "rewritten local commit\n")
        let preview = try await repository.prepareForcePush()
        XCTAssertEqual(preview.remoteCommit, remoteBefore)
        var cancelled = 0
        var finished = false
        var failure: Error?
        let host = Host(ForcePushConfirmation(preview: preview, cancel: { cancelled += 1 }, execute: {
            Task {
                do { _ = try await repository.forcePush(preview, progress: { _ in }) }
                catch { failure = error }
                finished = true
            }
        }))
        defer { host.close() }
        try await host.settle()
        let cancel = try host.button(forcePushText("cancel"))
        let execute = try host.button(forcePushText("action"))
        XCTAssertTrue(cancel.isPrimaryAction, "Cancel is the production default for a destructive push")
        cancel.performClick(nil)
        XCTAssertEqual(cancelled, 1)
        XCTAssertFalse(finished)
        let afterCancel = try await remoteRevision(bare, root: root, ref: "refs/heads/main")
        XCTAssertEqual(afterCancel, remoteBefore)
        execute.performClick(nil)
        try await waitUntil("the guarded force push") { finished }
        XCTAssertNil(failure)
        let afterExecute = try await remoteRevision(bare, root: root, ref: "refs/heads/main")
        XCTAssertEqual(afterExecute, local)
        let status = try await repository.status()
        XCTAssertTrue(status.isEmpty)
    }

    func testAIScopeRadioRememberAndGenerateButtonsUseSelectedBindingWithoutGitMutation() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: AICommitScopeChoice.key)
        defer {
            if let previous { defaults.set(previous, forKey: AICommitScopeChoice.key) }
            else { defaults.removeObject(forKey: AICommitScopeChoice.key) }
        }
        defaults.removeObject(forKey: AICommitScopeChoice.key)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Hidden-AI-Scope-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await repository(at: root)
        _ = try await commit(repository, text: "base\n")
        try "untracked\n".write(to: root.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        let before = try await repository.status()
        var generated: [AICommitScope] = []
        let host = Host(AICommitScopeSheet { generated.append($0) })
        defer { host.close() }
        try await host.settle()
        let staged = try host.button(aiCommitText("Staged files only"))
        let workspace = try host.button(aiCommitText("All workspace changes"))
        let remember = try host.button(aiCommitText("Remember my choice"))
        XCTAssertEqual(staged.state, .on)
        workspace.performClick(nil)
        try await host.settle()
        XCTAssertEqual(workspace.state, .on)
        XCTAssertEqual(staged.state, .off)
        remember.performClick(nil)
        try await host.settle()
        XCTAssertEqual(remember.state, .off)
        try host.button(aiCommitText("Generate")).performClick(nil)
        XCTAssertEqual(generated, [.workspace])
        XCTAssertNil(AICommitScopeChoice.remembered())
        staged.performClick(nil)
        remember.performClick(nil)
        try await host.settle()
        try host.button(aiCommitText("Generate")).performClick(nil)
        XCTAssertEqual(generated, [.workspace, .staged])
        XCTAssertEqual(AICommitScopeChoice.remembered(), .staged)
        try host.button(aiCommitText("Cancel")).performClick(nil)
        XCTAssertEqual(generated.count, 2, "Cancel must not dispatch generation")
        let after = try await repository.status()
        XCTAssertEqual(after, before, "Choosing an AI generation scope must not stage or commit files")
    }

    func testUntrackedOnlyCommitSheetDisablesExcludedFilesThenCommitsThroughActualButton() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-Hidden-Untracked-Commit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await repository(at: root)
        _ = try await commit(repository, text: "base\n")
        try "new content\n".write(to: root.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        let store = try await store(for: repository)
        defer { store.closeTransientSession() }
        store.commitMessage = "include new file from hidden button"
        store.commit()
        try await waitUntil("the untracked commit request") { store.workspaceCommitRequest != nil && !store.isBusy }
        let request = try XCTUnwrap(store.workspaceCommitRequest)
        XCTAssertFalse(request.hasTrackedChanges)
        let host = Host(WorkspaceCommitSheet(store: store, request: request))
        defer { host.close() }
        try await host.settle()
        let include = try host.button(workflowText("Include untracked files"))
        let submit = try XCTUnwrap(host.buttons.first { $0.isPrimaryAction })
        include.performClick(nil)
        try await host.settle()
        XCTAssertFalse(submit.isEnabled, "Excluding the only untracked file must disable Commit")
        include.performClick(nil)
        try await host.settle()
        XCTAssertTrue(submit.isEnabled)
        submit.performClick(nil)
        try await waitUntil("the untracked commit to finish") { !store.isBusy && store.workspaceCommitRequest == nil && store.commitMessage.isEmpty }
        XCTAssertNil(store.error)
        let committed = try await repository.workflowRead(["show", "HEAD:new.txt"])
        XCTAssertEqual(committed, "new content\n")
        let status = try await repository.status()
        XCTAssertTrue(status.isEmpty)
    }
}
