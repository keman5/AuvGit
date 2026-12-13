import AppKit
import SwiftUI
import AuvGitLocalization
import XCTest
@testable import GitCore
@testable import AuvGit

/// Shared verification helpers.
extension DialogAppearanceTests {
    func verifyInitialInputFocus() async throws {
        let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(policy) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let first = NSTextField(frame: NSRect(x: 20, y: 100, width: 300, height: 24))
        let next = NSTextField(frame: NSRect(x: 20, y: 60, width: 300, height: 24))
        first.stringValue = "Prefilled branch"
        window.contentView?.addSubview(first); window.contentView?.addSubview(next)
        let scope = NativeFocusCoordinator(); scope.focusesOnPresentation = true
        defer { scope.cancel(); window.close() }
        scope.register(first, initial: true); scope.register(next); scope.attach(to: window)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(first.currentEditor(), "An unshown dialog must wait until presentation")
        try await activateFixture(window)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(first.currentEditor() === window.firstResponder)
        XCTAssertEqual((first.currentEditor() as? NSTextView)?.selectedRange(), NSRange(location: 0, length: first.stringValue.utf16.count))
        XCTAssertTrue(NativeFocusAppearance.isVisible(in: window))
        next.selectText(nil)
        scope.schedule()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(next.currentEditor() === window.firstResponder, "Updating a dialog must retain the user's focus")
    }

    func runApplicationFixture(_ body: @escaping @MainActor () async throws -> Void) throws {
        let app = NSApplication.shared
        var failure: Error?
        Task { @MainActor in
            do { try await body() } catch { failure = error }
            app.stop(nil)
            if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                app.postEvent(wake, atStart: false)
            }
        }
        // Key-window activation and Return dispatch require AppKit's real event
        // loop; XCTest's async scheduler alone leaves NSApp inactive/non-running.
        app.run()
        if let failure { throw failure }
    }

    func activateFixture(_ window: NSWindow) async throws {
        window.makeKeyAndOrderFront(nil)
        try await ensureApplicationActive()
    }

    func ensureApplicationActive() async throws {
        let app = NSApplication.shared
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            app.activate(ignoringOtherApps: true)
            try await Task.sleep(for: .milliseconds(50))
        } while !app.isActive && ContinuousClock.now < deadline
        XCTAssertTrue(app.isActive, "Real-window keyboard/pixel gates require an active fixture host")
        _ = try XCTUnwrap(app.isActive ? app : nil)
    }

    func verifyRealSheet() async throws {
        let app = NSApplication.shared
        let previousPolicy = app.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(previousPolicy) }
        let model = SheetModel()
        let host = NSHostingView(rootView: RealSheetFixture(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { DialogAppearance.endActiveSheet(in: window); window.close() }
        try await activateFixture(window)
        model.presented = true
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        try await ensureApplicationActive()
        let sheet = try XCTUnwrap(DialogAppearance.activeSheet(in: window))
        XCTAssertTrue(sheet.parent === window)
        XCTAssertTrue(sheet.canBecomeKey)
        let visible = DialogAppearance.visibleWindow(for: sheet)
        XCTAssertTrue(visible === sheet)
        XCTAssertTrue(visible.canBecomeKey)
        print("REAL_SHEET_KEY active=\(app.isActive) policy=\(app.activationPolicy().rawValue) running=\(app.isRunning) visibleKey=\(visible.isKeyWindow) anchorKey=\(sheet.isKeyWindow) parentKey=\(window.isKeyWindow) appKey=\(String(describing: app.keyWindow)) panel=\(visible)")
        XCTAssertTrue(visible.isKeyWindow)
        XCTAssertFalse(visible.styleMask.contains(.titled))
        XCTAssertEqual(visible.animationBehavior, .none)
        XCTAssertEqual(sheet.animationBehavior, .none)
        XCTAssertEqual(sheet.alphaValue, 1)
        XCTAssertNotNil(visible.defaultButtonCell)
        XCTAssertEqual(model.draft, "Unfinished draft")

        // Capture the real WindowServer silhouette; layer.cornerRadius alone did
        // not catch the system sheet mask that rounded 28 pt off our corners.
        if ProcessInfo.processInfo.environment["AUVGIT_DIALOG_CAPTURE"] == "1" {
            let output = URL(fileURLWithPath: "/tmp/auvgit-real-sheet-corner-test.png")
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            let screenTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
            let frame = visible.frame
            let region = "\(Int(frame.minX)),\(Int(screenTop - frame.maxY)),\(Int(frame.width)),\(Int(frame.height))"
            capture.arguments = ["-x", "-o", "-R", region, output.path]
            capture.standardOutput = Pipe(); capture.standardError = Pipe()
            try capture.run(); capture.waitUntilExit()
            XCTAssertEqual(capture.terminationStatus, 0, "Real-sheet capture requires the current test host's Screen Recording permission")
            let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: output)))
            let scale = visible.backingScaleFactor
            XCTAssertEqual(CGFloat(image.pixelsWide), visible.frame.width * scale, accuracy: 1)
            XCTAssertEqual(CGFloat(image.pixelsHigh), visible.frame.height * scale, accuracy: 1)
            print("REAL_SHEET_CAPTURE frame=\(visible.frame) scale=\(scale) pixels=\(image.pixelsWide)x\(image.pixelsHigh)")
            let x = Int((AuvGitStyle.windowCornerRadius + 2) * scale)
            let y = max(1, Int(scale))
            let topEdge = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
            XCTAssertGreaterThan(topEdge.redComponent, 0.95)
            XCTAssertGreaterThan(topEdge.greenComponent, 0.95)
            XCTAssertGreaterThan(topEdge.blueComponent, 0.95,
                                 "At 10 pt from the side the white 8 pt sheet must reach the top edge")
            let outside = try XCTUnwrap(image.colorAt(x: 1, y: 1)?.usingColorSpace(.deviceRGB))
            XCTAssertLessThan(outside.redComponent, 0.95, "The screenshot must include the sheet's transparent corner over its dimmed parent")
        }
        let tab = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: visible.windowNumber, context: nil,
            characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        NSApplication.shared.sendEvent(tab)
        XCTAssertTrue(visible.firstResponder is NSView)
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: visible.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        // Return inside a text editor belongs to that editor. Verify the dialog
        // default from the window responder after ending the active edit.
        XCTAssertTrue(visible.makeFirstResponder(visible))
        NSApplication.shared.sendEvent(enter)
        XCTAssertEqual(model.confirmations, 1)
        let originalHeight = visible.frame.height
        model.showError = true
        for _ in 0..<30 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(visible.frame.height, originalHeight + 50)
        XCTAssertEqual(visible.frame, sheet.frame)

        // Escape travels through the moved content and its original SwiftUI
        // Environment dismiss action, rather than mutating the binding directly.
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: visible.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        NSApplication.shared.sendEvent(escape)
        for _ in 0..<40 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(DialogAppearance.activeSheet(in: window))
        XCTAssertFalse(visible.isVisible)
        XCTAssertFalse(model.presented)
        XCTAssertEqual(model.dismissals, 1)
        XCTAssertEqual(model.draft, "Unfinished draft")
        try await activateFixture(window)
        model.presented = true
        for _ in 0..<40 { try await Task.sleep(for: .milliseconds(10)) }
        try await ensureApplicationActive()
        let reopenedAnchor = try XCTUnwrap(DialogAppearance.activeSheet(in: window))
        let reopened = DialogAppearance.visibleWindow(for: reopenedAnchor)
        XCTAssertFalse(reopened === visible)
        XCTAssertTrue(reopened.isVisible)
        XCTAssertTrue(reopened.isKeyWindow)
        model.presented = false
        for _ in 0..<40 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(DialogAppearance.activeSheet(in: window))
        XCTAssertFalse(reopened.isVisible)
        XCTAssertEqual(model.dismissals, 2)
    }

    func verifyLongAlerts() async throws {
        let app = NSApplication.shared
        let previousPolicy = app.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(previousPolicy) }
        let model = LongAlertModel()
        let host = NSHostingView(rootView: LongAlertFixture(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.center(); window.makeKeyAndOrderFront(nil)
        defer { DialogAppearance.endActiveSheet(in: window); window.close() }
        for lines in [1, 81, 1000] {
            try await activateFixture(window)
            model.lineCount = lines
            model.presented = true
            for _ in 0..<40 { try await Task.sleep(for: .milliseconds(10)) }
            try await ensureApplicationActive()
            let anchor = try XCTUnwrap(DialogAppearance.activeSheet(in: window))
            let visible = DialogAppearance.visibleWindow(for: anchor)
            let content = try XCTUnwrap(visible.contentView)
            XCTAssertLessThan(visible.frame.height, lines == 1 ? 200 : 520)
            let screen = try XCTUnwrap(window.screen).visibleFrame
            XCTAssertTrue(screen.insetBy(dx: 16, dy: 16).contains(visible.frame))
            XCTAssertTrue(visible.isKeyWindow)
            func keyViews(_ view: NSView) -> [NSView] {
                (view.canBecomeKeyView ? [view] : []) + view.subviews.flatMap(keyViews)
            }
            // Selectable text participates in the key loop, but its scroll
            // document can exceed the panel. Only action buttons must fit.
            let actions = keyViews(content).compactMap { $0 as? NSButton }
            XCTAssertEqual(actions.count, 2)
            for action in actions {
                XCTAssertTrue(content.bounds.contains(action.convert(action.bounds, to: content)),
                              "Keyboard actions must remain inside the visible panel for \(lines) lines")
            }
            XCTAssertTrue(visible.makeFirstResponder(visible))
            let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: visible.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            app.sendEvent(enter)
            for _ in 0..<30 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(DialogAppearance.activeSheet(in: window))
            XCTAssertFalse(visible.isVisible)
        }
        XCTAssertEqual(model.confirmations, 3)
    }
}
