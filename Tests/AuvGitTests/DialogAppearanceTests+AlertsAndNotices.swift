import AppKit
import SwiftUI
import AuvGitLocalization
import XCTest
@testable import GitCore
@testable import AuvGit

/// Alerts, notices and busy sheets.
@MainActor
extension DialogAppearanceTests {
    func testOversizedSheetFrameIsBoundedOnOffsetDisplay() {
        let visible = NSRect(x: -1440, y: 40, width: 1440, height: 860)
        let frame = DialogAppearance.boundedFrame(NSRect(x: -1500, y: -2000, width: 3000, height: 12000), visibleFrame: visible)
        XCTAssertTrue(visible.insetBy(dx: 16, dy: 16).contains(frame))
        XCTAssertEqual(frame.width, 1408)
        XCTAssertEqual(frame.height, 828)
    }

    final class LongAlertModel: ObservableObject {
        @Published var presented = false
        @Published var lineCount = 1
        var confirmations = 0
    }

    struct LongAlertFixture: View {
        @ObservedObject var model: LongAlertModel
        var body: some View {
            Text("Parent").frame(width: 500, height: 400)
                .auvGitAlert("Discard workspace changes", isPresented: $model.presented) {
                    AuvGitAlertButton("Cancel", role: .cancel)
                    AuvGitAlertButton("Continue") { model.confirmations += 1 }
                } message: {
                    Text((0..<model.lineCount).map { "file-\($0).txt" }.joined(separator: "\n"))
                }
        }
    }

    func testLongAlertMessagesScrollWhileActionsStayVisibleAndKeyboardReachable() throws {
        try runApplicationFixture { try await self.verifyLongAlerts() }
    }

    final class PullNoticeModel: ObservableObject {
        @Published var notice: PullResultNotice?
    }

    struct PullNoticeFixture: View {
        @ObservedObject var model: PullNoticeModel
        var body: some View {
            Text("Parent").frame(width: 500, height: 400)
                .auvGitAlert(item: $model.notice, focusesOnPresentation: false) { notice in
                    AuvGitAlert(title: networkText("pullRecoveryTitle"), message: notice.message,
                        buttons: [AuvGitAlertButton(networkText("close"), role: .cancel) { model.notice = nil }])
                }
                .disabled(true) // A retained background project can finish a pull.
        }
    }

    func testPullResultNoticeDoesNotFocusControlsAndEscapeDismissesIt() throws {
        try runApplicationFixture {
            let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
            app.setActivationPolicy(.regular)
            defer { app.setActivationPolicy(policy) }
            let model = PullNoticeModel()
            let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            parent.contentView = NSHostingView(rootView: PullNoticeFixture(model: model))
            defer { DialogAppearance.endActiveSheet(in: parent); parent.close() }
            try await self.activateFixture(parent)
            let t0 = ContinuousClock.now
            model.notice = PullResultNotice(error: GitError("Local conflicts: shared.txt. Changes retained in stash."))
            var visibleAt: Duration?
            for _ in 0..<200 {
                try await Task.sleep(for: .milliseconds(2))
                if let sheet = DialogAppearance.activeSheet(in: parent) {
                    let vis = DialogAppearance.visibleWindow(for: sheet)
                    if visibleAt == nil, vis.isVisible {
                        visibleAt = t0.duration(to: .now)
                        break
                    }
                }
            }
            let elapsed = try XCTUnwrap(visibleAt)
            XCTAssertLessThan(elapsed, .milliseconds(100), "Alert sheet must become visible within 100ms")
            try await self.ensureApplicationActive()
            let panel = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: parent)))
            XCTAssertFalse(panel.firstResponder is NSControl)
            XCTAssertFalse(NativeFocusAppearance.isVisible(in: panel))
            @MainActor func closeButton(in view: NSView) -> NSButton? {
                if let button = view as? NSButton, button.title == networkText("close") { return button }
                return view.subviews.lazy.compactMap(closeButton).first
            }
            let button = try XCTUnwrap(closeButton(in: try XCTUnwrap(panel.contentView)))
            XCTAssertTrue(button.isEnabled, "Closing a pull notice must not inherit the background project's disabled state")
            button.performClick(nil)
            for _ in 0..<30 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(model.notice)
            XCTAssertNil(DialogAppearance.activeSheet(in: parent))
            model.notice = PullResultNotice(error: GitError("Local changes retained."))
            for _ in 0..<40 { try await Task.sleep(for: .milliseconds(10)) }
            let reopened = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: parent)))
            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: reopened.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            app.sendEvent(escape)
            for _ in 0..<30 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(model.notice); XCTAssertNil(DialogAppearance.activeSheet(in: parent))
        }
    }

    struct BusySheetFixture: View {
        @ObservedObject var model: SheetModel
        var showsCancel = true
        var body: some View {
            Text("Parent").frame(width: 500, height: 400)
                .auvGitSheet(isPresented: $model.presented, onDismiss: { model.dismissals += 1 }) {
                    VStack {
                        StableTextField("Draft", text: $model.draft)
                        if showsCancel { DialogButton("Cancel", role: .cancel) { model.dismissals += 10 }.disabled(true) }
                        DialogButton("Run", prominent: true) { model.confirmations += 1 }.disabled(true)
                    }.padding(24).frame(width: 360).disabled(true).interactiveDismissDisabled()
                }
        }
    }

    func testEscapeForcesBusySheetClosedWithoutConfirmingAndRunsCancellation() throws {
        try runApplicationFixture {
            let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
            app.setActivationPolicy(.regular)
            defer { app.setActivationPolicy(policy) }
            for mode in 0..<3 {
                let model = SheetModel()
                let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
                parent.isReleasedWhenClosed = false
                parent.contentView = NSHostingView(rootView: BusySheetFixture(model: model, showsCancel: mode != 2))
                defer { DialogAppearance.endActiveSheet(in: parent); parent.close() }
                try await self.activateFixture(parent)
                model.presented = true
                for _ in 0..<40 { try await Task.sleep(for: .milliseconds(10)) }
                let panel = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: parent)))
                XCTAssertFalse(panel.firstResponder is NSControl)
                @MainActor func buttons(in view: NSView) -> [NSButton] {
                    if let button = view as? NSButton { return [button] }
                    return view.subviews.flatMap(buttons)
                }
                let actions = buttons(in: try XCTUnwrap(panel.contentView))
                XCTAssertFalse(try XCTUnwrap(actions.first { $0.title == "Run" }).isEnabled)
                if mode == 0 {
                    let cancel = try XCTUnwrap(actions.first { $0.title == "Cancel" })
                    XCTAssertTrue(cancel.isEnabled)
                    cancel.performClick(nil)
                } else {
                    let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                        characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
                    app.sendEvent(escape)
                }
                for _ in 0..<30 { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertFalse(model.presented)
                XCTAssertNil(DialogAppearance.activeSheet(in: parent))
                XCTAssertEqual(model.confirmations, 0)
                XCTAssertEqual(model.dismissals, mode == 2 ? 1 : 11)
            }
        }
    }

    func testFileListSummaryListsAtMostTwentyFiles() {
        let twenty = (0..<20).map { "file-\($0).txt" }
        XCTAssertEqual(DialogAppearance.fileListSummary(twenty), twenty.joined(separator: "\n"))
        XCTAssertEqual(DialogAppearance.fileListSummary([]), "")
        let large = twenty + ["file-20.txt"]
        XCTAssertEqual(DialogAppearance.fileListSummary(large), interactionText("File Count Summary", 21))
        XCTAssertFalse(DialogAppearance.fileListSummary(large).contains("file-0.txt"))
        XCTAssertFalse(DialogAppearance.fileListSummary(large).contains("\n"))
    }

    struct ForcePushSheetFixture: View {
        @ObservedObject var model: SheetModel
        let preview: ForcePushPreview
        var body: some View {
            Text("Parent").frame(width: 500, height: 400)
                .auvGitSheet(isPresented: $model.presented) {
                    ForcePushConfirmation(preview: preview, cancel: { model.presented = false },
                        execute: { model.confirmations += 1; model.presented = false })
                }
        }
    }

    func testForcePushDefaultCancelUsesNativeFocusAndEqualButtonHeights() throws {
        try runApplicationFixture {
            let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
            let originalAppearance = app.appearance
            app.setActivationPolicy(.regular)
            defer { app.appearance = originalAppearance; app.setActivationPolicy(policy) }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            for arguments in [["init", "-b", "main"], ["config", "user.name", "Fixture"],
                ["config", "user.email", "fixture@example.invalid"],
                ["commit", "--allow-empty", "-m", "local"],
                ["commit", "--allow-empty", "-m", "remote"],
                ["update-ref", "refs/remotes/origin/main", "HEAD"],
                ["update-ref", "refs/heads/main", "HEAD~1"],
                ["remote", "add", "origin", "https://example.invalid/fixture.git"],
                ["config", "branch.main.remote", "origin"],
                ["config", "branch.main.merge", "refs/heads/main"]] {
                _ = try await GitProcess.run(at: root, arguments: arguments)
            }
            let preview = try await GitRepository(url: root).cachedForcePushPreview()
            let value = try XCTUnwrap(preview)
            for dark in [false, true] {
                app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let model = SheetModel()
                let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                    styleMask: [.titled], backing: .buffered, defer: false)
                parent.isReleasedWhenClosed = false
                parent.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                parent.contentView = NSHostingView(rootView: ForcePushSheetFixture(model: model, preview: value)
                    .environment(\.colorScheme, dark ? .dark : .light))
                defer { DialogAppearance.endActiveSheet(in: parent); parent.close() }
                try await self.activateFixture(parent)
                model.presented = true
                for _ in 0..<40 { try await Task.sleep(for: .milliseconds(10)) }
                try await self.ensureApplicationActive()
                let panel = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: parent)))
                let content = try XCTUnwrap(panel.contentView)
                @MainActor func buttons(_ view: NSView) -> [KeyViewProxy.Button] {
                    (view as? KeyViewProxy.Button).map { [$0] } ?? view.subviews.flatMap(buttons)
                }
                let actions = buttons(content)
                XCTAssertEqual(actions.count, 2)
                let cancel = try XCTUnwrap(actions.first { $0.title == forcePushText("cancel") })
                let force = try XCTUnwrap(actions.first { $0.title == forcePushText("action") })
                XCTAssertTrue(panel.defaultButtonCell === cancel.cell)
                XCTAssertTrue(cancel.showsDefaultActionFocus)
                XCTAssertFalse(force.showsDefaultActionFocus)
                @MainActor func ringPixels() throws -> Int {
                    let rect = cancel.convert(cancel.bounds.insetBy(dx: -4, dy: -4), to: content)
                    let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: rect))
                    content.cacheDisplay(in: rect, to: bitmap)
                    return (0..<bitmap.pixelsHigh).reduce(0) { count, y in
                        count + (0..<bitmap.pixelsWide).filter { x in
                            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                            return color.blueComponent > color.redComponent + 0.15 && color.blueComponent > color.greenComponent + 0.05
                        }.count
                    }
                }
                let initialRingPixels = try ringPixels()
                XCTAssertGreaterThan(initialRingPixels, 20)
                XCTAssertEqual(cancel.layer?.borderWidth ?? 0, 0)
                XCTAssertFalse(panel.firstResponder is NSControl)
                @MainActor func tab(_ backwards: Bool = false) throws {
                    let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                        modifierFlags: backwards ? .shift : [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: panel.windowNumber, context: nil, characters: "\t",
                        charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
                    app.sendEvent(event)
                }
                XCTAssertEqual(cancel.frame.height, AuvGitDialogButtonStyle.height, accuracy: 0.5)
                XCTAssertEqual(cancel.frame.height, force.frame.height, accuracy: 0.5)
                let cancelRect = cancel.convert(cancel.bounds, to: content)
                let forceRect = force.convert(force.bounds, to: content)
                XCTAssertEqual(cancelRect.minY, forceRect.minY, accuracy: 0.5)
                XCTAssertEqual(cancel.focusRingMaskBounds.height, force.focusRingMaskBounds.height, accuracy: 0.5)
                try tab()
                XCTAssertTrue(panel.firstResponder === force, "Tab must advance from the indicated default Cancel to the confirmation action")
                try tab(true)
                XCTAssertTrue(panel.firstResponder === cancel)
                try tab(true)
                XCTAssertTrue(panel.firstResponder === force, "Shift-Tab must wrap through both actions")
                try tab()
                XCTAssertTrue(panel.firstResponder === cancel)
                XCTAssertGreaterThanOrEqual(try ringPixels(), initialRingPixels * 3 / 4,
                    "Wrapping back to the default action must retain its visible focus outline in both appearances")
                if let path = ProcessInfo.processInfo.environment["AUVGIT_FORCE_PUSH_PREVIEW"],
                   let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                    content.cacheDisplay(in: content.bounds, to: bitmap)
                    try bitmap.representation(using: .png, properties: [:])?.write(
                        to: URL(fileURLWithPath: path + (dark ? "-dark.png" : "-light.png")))
                }
                let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                    characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
                app.sendEvent(escape)
                for _ in 0..<30 { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertFalse(model.presented)
                XCTAssertEqual(model.confirmations, 0, "Checking default focus must never force-push")
            }
        }
    }
}
