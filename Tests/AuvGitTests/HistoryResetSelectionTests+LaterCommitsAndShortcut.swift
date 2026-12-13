import AppKit
import SwiftUI
import XCTest
import AuvGitLocalization
@testable import AuvGit
@testable import GitCore

/// Resetting later commits and the keyboard shortcut.
extension HistoryResetSelectionTests {
    func testSelectedCommitResetMovesAllLaterChangesToUnstagedWorktree() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root)
        for (key, value) in [("user.name", "Reset Tester"), ("user.email", "reset@example.invalid"), ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null")] {
            _ = try await repo.workflowRead(["config", key, value])
        }
        let file = root.appendingPathComponent("file.txt")
        try "base\n".write(to: file, atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["file.txt"])
        try await repo.commit(message: "Selected commit")
        let target = try await repo.workflowRevision("HEAD")
        try "later\n".write(to: file, atomically: true, encoding: .utf8)
        try "added\n".write(to: root.appendingPathComponent("added.txt"), atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["file.txt", "added.txt"])
        try await repo.commit(message: "First later commit")
        try "tip\n".write(to: file, atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["file.txt"])
        try await repo.commit(message: "Second later commit")
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        await store.open(root)
        let tip = try await repo.workflowRevision("HEAD")
        store.selectedCommit = nil
        let initialFallback = try await store.historyResetRequest(advanced: true)
        XCTAssertEqual(initialFallback?.commit.hash, tip)
        store.selectedCommit = target

        // No window or history focus: the global command must still use selection.
        for advanced in [false, true] {
            let resolved = try await store.historyResetRequest(advanced: advanced)
            let request = try XCTUnwrap(resolved)
            XCTAssertEqual(request.commit.hash, target)
            XCTAssertEqual(request.repositoryURL, store.repositoryURL)
            XCTAssertEqual(request.advanced, advanced)
        }
        // A list refresh can temporarily remove the selected commit from the displayed rows.
        store.commits.removeAll { $0.hash == target }
        let resolved = try await store.historyResetRequest(advanced: true)
        let request = try XCTUnwrap(resolved)
        XCTAssertEqual(request.commit.hash, target)
        let activeRepo = try XCTUnwrap(store.repository)
        let context = try await activeRepo.resetContext()

        store.isBusy = true
        XCTAssertThrowsError(try store.startHistoryReset(request, mode: .mixed, context: context))
        let unchangedHead = try await activeRepo.workflowRevision("HEAD")
        XCTAssertEqual(unchangedHead, tip)
        store.isBusy = false

        // A failed Git reset must tell the confirmation sheet why it failed.
        let lock = root.appendingPathComponent(".git/index.lock")
        try Data().write(to: lock)
        var failure: Error?
        var completed = false
        try store.startHistoryReset(request, mode: .mixed, context: context,
                                    onFailure: { failure = $0 }, onSuccess: { completed = true })
        let failureDeadline = ContinuousClock.now + .seconds(10)
        while failure == nil, !completed, ContinuousClock.now < failureDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try FileManager.default.removeItem(at: lock)
        XCTAssertTrue(try XCTUnwrap(failure).localizedDescription.contains("index.lock"))
        XCTAssertFalse(completed)
        let failedHead = try await activeRepo.workflowRevision("HEAD")
        XCTAssertEqual(failedHead, tip)

        try store.startHistoryReset(request, mode: .mixed, context: context,
                                    onFailure: { failure = $0 }, onSuccess: { completed = true })
        XCTAssertTrue(store.isBusy, "The confirmation must start a real repository operation")
        let deadline = ContinuousClock.now + .seconds(10)
        while (store.isBusy || !store.files.contains(where: { $0.path == "added.txt" })) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(store.isBusy)
        XCTAssertTrue(completed, "The confirmation can close after Git succeeds")
        XCTAssertNil(store.error)
        XCTAssertTrue(store.files.contains { $0.path == "added.txt" && $0.isUntracked })
        // The operation log lists the reset summary; its git commands are
        // reachable by expanding it, not repeated as top-level rows. The
        // child record is delivered asynchronously, so poll for it.
        let logDeadline = ContinuousClock.now + .seconds(5)
        func resetCommandLogged() -> Bool {
            store.operationLog.flatMap { store.commands(for: $0) }
                .contains { $0.command.contains("--mixed") && $0.exitCode == 0 }
        }
        while !resetCommandLogged(), ContinuousClock.now < logDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(resetCommandLogged())

        let head = try await activeRepo.workflowRevision("HEAD")
        let index = try await activeRepo.workflowRead(["show", ":file.txt"])
        let staged = try await activeRepo.workflowRead(["diff", "--cached", "--name-only"])
        let files = try await activeRepo.status()
        XCTAssertEqual(head, target)
        XCTAssertEqual(index, "base\n")
        XCTAssertEqual(staged, "")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "tip\n")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("added.txt"), encoding: .utf8), "added\n")
        XCTAssertTrue(files.contains { $0.path == "file.txt" && $0.isUnstaged && !$0.isStaged })
        XCTAssertTrue(files.contains { $0.path == "added.txt" && $0.isUntracked })

        store.selectedCommit = nil
        let resolvedFallback = try await store.historyResetRequest(advanced: true)
        let fallback = try XCTUnwrap(resolvedFallback)
        XCTAssertEqual(fallback.commit.hash, target)
        store.isBusy = true
        let busyRequest = try await store.historyResetRequest(advanced: true)
        XCTAssertNil(busyRequest)
    }

    func testMainWindowCommitThenClickPushedCommitCmdShiftR() async throws {
        _ = NSApplication.shared

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("MainResetSelection-" + UUID().uuidString)
        let remoteURL = temp.appendingPathComponent("origin.git")
        let localURL = temp.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: remoteURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        _ = try await GitProcess.run(at: remoteURL, arguments: ["init", "--bare", "-b", "main"])
        let repo = try await GitRepository.initialize(at: localURL)
        for (k, v) in [("user.name", "Tester"), ("user.email", "t@example.invalid"), ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null")] {
            _ = try await repo.workflowRead(["config", k, v])
        }
        _ = try await repo.workflowRead(["branch", "-M", "main"])
        _ = try await repo.workflowRead(["remote", "add", "origin", remoteURL.path])
        let file = localURL.appendingPathComponent("a.txt")
        try "pushed\n".write(to: file, atomically: true, encoding: .utf8)
        try await repo.stage(paths: ["a.txt"])
        try await repo.commit(message: "pushed commit")
        _ = try await repo.workflowRead(["push", "-u", "origin", "main"])
        let pushedHash = try await repo.workflowRevision("HEAD")

        let otherURL = temp.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: otherURL, withIntermediateDirectories: true)
        let otherRepo = try await GitRepository.initialize(at: otherURL)
        for (k, v) in [("user.name", "Tester"), ("user.email", "t@example.invalid"), ("commit.gpgsign", "false")] {
            _ = try await otherRepo.workflowRead(["config", k, v])
        }
        try "other\n".write(to: otherURL.appendingPathComponent("o.txt"), atomically: true, encoding: .utf8)
        try await otherRepo.stage(paths: ["o.txt"])
        try await otherRepo.commit(message: "other repo commit")
        let otherHash = try await otherRepo.workflowRevision("HEAD")

        let initialStore = RepositoryStore(persistsSession: false, followsCurrentBranch: true)
        let projects = WorkspaceProjects(initial: initialStore)
        defer { for s in projects.sessions { s.closeTransientSession() } }
        await initialStore.open(localURL, promptsIfUnavailable: false)

        let toolbarModel = BorderlessToolbarModel(original: nil)
        let host = NSHostingView(rootView: WorkspaceProjectsView(projects: projects, usesBorderlessToolbar: true, shellToolbarModel: toolbarModel).nativeFocusRoot())
        let frame = NSRect(x: -4000, y: -4000, width: 1200, height: 820)
        host.frame = frame
        let shellFrame = EightPointFrameView(content: host)
        shellFrame.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shellFrame
        defer { DialogAppearance.endActiveSheet(in: window); window.close() }

        for _ in 0..<15 {
            shellFrame.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }

        // Visit Repo 2 (registers resident inactive project views after Repo 1 in LIFO monitor order),
        // then switch back to Repo 1.
        if let t = projects.open(otherURL, from: initialStore, promptsIfUnavailable: false) { await t.value }
        let inactiveSecondStore = projects.active
        XCTAssertEqual(inactiveSecondStore.selectedCommit, otherHash)
        for _ in 0..<15 {
            shellFrame.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }

        if let t = projects.open(localURL, from: inactiveSecondStore, promptsIfUnavailable: false) { await t.value }
        let store = projects.active
        XCTAssertTrue(store === initialStore)
        for _ in 0..<15 {
            shellFrame.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }

        func findViews<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
            var res: [T] = []
            if let t = view as? T { res.append(t) }
            for sub in view.subviews { res.append(contentsOf: findViews(type, in: sub)) }
            return res
        }

        let allTables = findViews(CompactHistoryTableView.self, in: shellFrame)
        XCTAssertGreaterThanOrEqual(allTables.count, 2)
        let historyTable = try XCTUnwrap(allTables.first { WorkspaceFileFocus.isExposed($0, in: window) })

        // Commit a new change in Repo 1 while commit editor is focused.
        try "local commit\n".write(to: file, atomically: true, encoding: .utf8)
        await store.refresh()
        if let commitEditor = findViews(NSTextView.self, in: shellFrame).last(where: { $0.isEditable && WorkspaceFileFocus.isExposed($0, in: window) }) {
            _ = window.makeFirstResponder(commitEditor)
        }
        store.commitMessage = "new local commit"
        store.commit()
        let deadline = ContinuousClock.now + .seconds(5)
        while (store.isBusy || store.commits.count < 2) && ContinuousClock.now < deadline {
            shellFrame.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        for _ in 0..<15 {
            shellFrame.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.commits.count, 2)

        // Focus compact history table and select row 1 (the previous pushed commit).
        let row1Rect = historyTable.rect(ofRow: 1)
        let clickPointInWindow = historyTable.convert(NSPoint(x: row1Rect.minX + 40, y: row1Rect.midY), to: nil)
        _ = window.makeFirstResponder(historyTable)
        historyTable.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        for _ in 0..<10 {
            shellFrame.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.selectedCommit, pushedHash)

        // Case 1: Inactive Repo 2 has selectedCommit == nil; Cmd+Shift+R must NOT be swallowed by Repo 2.
        inactiveSecondStore.selectedCommit = nil
        for _ in 0..<10 {
            shellFrame.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        let cmdShiftR = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: clickPointInWindow, modifierFlags: [.command, .shift], timestamp: ProcessInfo.processInfo.systemUptime + 0.05, windowNumber: window.windowNumber, context: nil, characters: "R", charactersIgnoringModifiers: "R", isARepeat: false, keyCode: 15))
        NSApp.sendEvent(cmdShiftR)
        for _ in 0..<25 {
            shellFrame.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(DialogAppearance.activeSheet(in: window), "Cmd+Shift+R on pushed commit row must open HistoryResetSheet")
        DialogAppearance.endActiveSheet(in: window)
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(20)) }

        // Case 2: If selectedCommit temporarily became nil while NSTableView still highlighted row 1,
        // an explicit click on row 1 re-synchronizes selectedCommit and fullwidth IME Cmd+Shift+R opens the sheet.
        historyTable.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        store.selectedCommit = nil
        historyTable.didClickSelection?(1)
        XCTAssertEqual(store.selectedCommit, pushedHash)

        let fullwidthCmdShiftR = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: clickPointInWindow, modifierFlags: [.command, .shift], timestamp: ProcessInfo.processInfo.systemUptime + 0.1, windowNumber: window.windowNumber, context: nil, characters: "Ｒ", charactersIgnoringModifiers: "Ｒ", isARepeat: false, keyCode: 15))
        XCTAssertTrue(KeyboardShortcuts.shared.binding(.resetAdvanced).matches(fullwidthCmdShiftR))
        NSApp.sendEvent(fullwidthCmdShiftR)
        for _ in 0..<25 {
            shellFrame.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(DialogAppearance.activeSheet(in: window), "Fullwidth IME Cmd+Shift+R after explicit click must open HistoryResetSheet")
    }
}
