import AppKit
import SwiftUI
import AuvGitLocalization
import XCTest
@testable import GitCore
@testable import AuvGit

/// Sheet presentation, focus and silhouette.
extension DialogAppearanceTests {
    func testDefaultActionCueSupportsSpaceWithoutTakingFirstResponder() throws {
        try runApplicationFixture {
            let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
            app.setActivationPolicy(.regular)
            defer { app.setActivationPolicy(policy) }
            let model = PullSheetModel()
            let host = NSHostingView(rootView: PullSheetFixture(model: model))
            let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false; parent.contentView = host
            defer { DialogAppearance.endActiveSheet(in: parent); parent.close() }
            try await self.activateFixture(parent)
            model.presented = true
            for _ in 0..<40 { try await Task.sleep(for: .milliseconds(10)) }
            try await self.ensureApplicationActive()
            let visible = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: parent)))
            let primary = try XCTUnwrap(visible.defaultButtonCell?.controlView as? KeyViewProxy.Button)
            XCTAssertTrue(primary.showsDefaultActionFocus)
            XCTAssertTrue(visible.firstResponder === visible)
            var activations = 0
            primary.activate = { activations += 1 }
            @MainActor func space(flags: NSEvent.ModifierFlags = [], repeating: Bool = false) -> NSEvent {
                NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: visible.windowNumber, context: nil,
                    characters: " ", charactersIgnoringModifiers: " ", isARepeat: repeating, keyCode: 49)!
            }
            let appearance = NativeFocusAppearance.forWindow(visible)
            app.sendEvent(space())
            XCTAssertEqual(activations, 1)
            XCTAssertTrue(visible.firstResponder === visible)
            let content = try XCTUnwrap(visible.contentView)
            XCTAssertTrue(visible.makeFirstResponder(content))
            XCTAssertTrue(visible.firstResponder === content)
            app.sendEvent(space())
            XCTAssertEqual(activations, 2, "SwiftUI's hosting view may own input instead of the panel on older macOS")
            XCTAssertTrue(visible.firstResponder === content, "Activating the default must not force control focus")
            XCTAssertTrue(appearance.handle(space(repeating: true)))
            XCTAssertEqual(activations, 2, "Holding Space must not repeat an operation")
            for flags: NSEvent.ModifierFlags in [.command, .option, .control, .shift] {
                XCTAssertFalse(appearance.handle(space(flags: flags)))
            }
            primary.isEnabled = false
            XCTAssertFalse(appearance.handle(space()))
            primary.isEnabled = true
            let inputHost = NSHostingView(rootView: TextField("Input", text: .constant("")))
            inputHost.frame = NSRect(x: 0, y: 0, width: 250, height: 80)
            content.addSubview(inputHost)
            defer { inputHost.removeFromSuperview() }
            @MainActor func input(in view: NSView) -> NSTextField? {
                (view as? NSTextField) ?? view.subviews.lazy.compactMap { input(in: $0) }.first
            }
            inputHost.layoutSubtreeIfNeeded()
            let field = try XCTUnwrap(input(in: inputHost))
            XCTAssertTrue(visible.makeFirstResponder(field))
            XCTAssertFalse(appearance.handle(space()), "Space in a field editor must remain text input even with a default action")
            let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 250, height: 80))
            content.addSubview(editor)
            defer { editor.removeFromSuperview() }
            XCTAssertTrue(visible.makeFirstResponder(editor))
            app.sendEvent(space())
            XCTAssertEqual(editor.string, " ", "A default action must not consume Space typed into a text view")
            XCTAssertEqual(activations, 2)
        }
    }

    func testRealPullSheetWaitsForTabAndCyclesButtonsOnEveryPresentation() throws {
        try runApplicationFixture {
            let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
            app.setActivationPolicy(.regular)
            defer { app.setActivationPolicy(policy) }
            let model = PullSheetModel()
            let host = NSHostingView(rootView: PullSheetFixture(model: model))
            let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false; parent.contentView = host
            defer { DialogAppearance.endActiveSheet(in: parent); parent.close() }
            @MainActor func key(_ window: NSWindow, code: UInt16, characters: String, flags: NSEvent.ModifierFlags = []) -> NSEvent {
                NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
            }
            for presentation in 0..<3 {
                try await self.activateFixture(parent)
                model.presented = true
                for _ in 0..<40 { try await Task.sleep(for: .milliseconds(10)) }
                try await self.ensureApplicationActive()
                let visible = DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: parent)))
                let primary = try XCTUnwrap(visible.defaultButtonCell?.controlView as? KeyViewProxy.Button)
                XCTAssertEqual(primary.title, networkText("pull"))
                XCTAssertTrue(visible.isKeyWindow)
                XCTAssertFalse(visible.firstResponder is NSControl, "Opening a sheet must not focus a control")
                XCTAssertFalse(NativeFocusAppearance.isVisible(in: visible))
                XCTAssertEqual(primary.focusRingType, .none)
                XCTAssertEqual(primary.layer?.borderWidth ?? 0, 0, "A full-frame border changes the apparent button height instead of drawing the native focus shape")
                XCTAssertTrue(primary.showsDefaultActionFocus, "Every default action must display the native focus style before Tab")
                if presentation == 0, let path = ProcessInfo.processInfo.environment["AUVGIT_DEFAULT_ACTION_PREVIEW"],
                   let content = visible.contentView,
                   let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                    content.cacheDisplay(in: content.bounds, to: bitmap)
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                var reached = Set<String>()
                if presentation == 1 {
                    XCTAssertTrue(visible.makeFirstResponder(visible.contentView))
                }
                for step in 0..<3 {
                    app.sendEvent(key(visible, code: 48, characters: "\t"))
                    if step == 0 { XCTAssertEqual((visible.firstResponder as? NSButton)?.title, networkText("fetch")) }
                    reached.insert(try XCTUnwrap(visible.firstResponder as? NSButton).title)
                    XCTAssertEqual((visible.firstResponder as? KeyViewProxy.Button)?.focusRingType, NSFocusRingType.none)
                    NativeFocusAppearance.forWindow(visible).apply()
                    XCTAssertEqual(primary.layer?.borderWidth ?? 0, 0, "Tab must leave only the actual keyboard focus ring")
                    XCTAssertFalse(primary.showsDefaultActionFocus)
                }
                XCTAssertEqual(reached, Set([networkText("fetch"), networkText("cancel"), networkText("pull")]))
                if presentation == 0 {
                    for _ in 0..<3 where (visible.firstResponder as? NSButton)?.title != networkText("cancel") {
                        app.sendEvent(key(visible, code: 48, characters: "\u{19}", flags: .shift))
                    }
                    XCTAssertEqual((visible.firstResponder as? NSButton)?.title, networkText("cancel"))
                    app.sendEvent(key(visible, code: 49, characters: " "))
                } else if presentation == 1 {
                    app.sendEvent(key(visible, code: 36, characters: "\r"))
                } else {
                    app.sendEvent(key(visible, code: 53, characters: "\u{1b}"))
                }
                for _ in 0..<40 { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertFalse(model.presented)
                XCTAssertNil(DialogAppearance.activeSheet(in: parent))
            }
            XCTAssertEqual(model.operations, [.pull])
            XCTAssertEqual(model.cancellations, 2)
        }
    }

    func testDimmingSurvivesSheetAnimationAndParentRedraw() throws {
        try runApplicationFixture {
            let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
            app.setActivationPolicy(.regular)
            defer { app.setActivationPolicy(policy) }
            for borderless in [false, true] {
                let model = SheetModel()
                let host = NSHostingView(rootView: RealSheetFixture(model: model).background(Color.white))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 434),
                    styleMask: borderless ? [.borderless] : [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = borderless ? EightPointFrameView(content: host) : host
                window.center()
                defer { DialogAppearance.endActiveSheet(in: window); window.close() }
                try await self.activateFixture(window)
                @MainActor func luminance() throws -> CGFloat {
                    let output = URL(fileURLWithPath: "/tmp/auvgit-sheet-dimming-\(borderless ? "shell" : "native").png")
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    let top = try XCTUnwrap(NSScreen.screens.first).frame.maxY
                    process.arguments = ["-x", "-R", "\(Int(window.frame.minX + 20)),\(Int(top - window.frame.maxY + 60)),8,8", output.path]
                    process.standardOutput = Pipe(); process.standardError = Pipe()
                    try process.run(); process.waitUntilExit()
                    XCTAssertEqual(process.terminationStatus, 0)
                    let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: output)))
                    let color = try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
                    return (color.redComponent + color.greenComponent + color.blueComponent) / 3
                }
                let captures = ProcessInfo.processInfo.environment["AUVGIT_DIALOG_CAPTURE"] == "1"
                let baseline = captures ? try luminance() : 0
                model.presented = true
                for delay in [100, 300, 700] {
                    try await Task.sleep(for: .milliseconds(delay))
                    window.contentView?.needsDisplay = true
                    window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                    if captures {
                        let value = try luminance()
                        print("SHEET_DIMMING shell=\(borderless) elapsedStepMs=\(delay) baseline=\(baseline) value=\(value)")
                        XCTAssertLessThan(value, baseline - (delay == 100 ? 0.02 : 0.12), "The native mask must remain visible after sheet animation and redraw")
                    }
                }
                model.presented = false
                try await Task.sleep(for: .milliseconds(400))
                XCTAssertNil(DialogAppearance.activeSheet(in: window))
                if captures { XCTAssertEqual(try luminance(), baseline, accuracy: 0.03) }
                model.presented = true
                try await Task.sleep(for: .milliseconds(75))
                model.presented = false
                try await Task.sleep(for: .milliseconds(75))
                model.presented = true
                try await Task.sleep(for: .milliseconds(500))
                let reopened = try XCTUnwrap(DialogAppearance.activeSheet(in: window))
                XCTAssertTrue(DialogAppearance.visibleWindow(for: reopened).isVisible)
                if captures { XCTAssertLessThan(try luminance(), baseline - 0.12) }
                model.presented = false
                try await Task.sleep(for: .milliseconds(400))
                XCTAssertNil(DialogAppearance.activeSheet(in: window))
                if captures { XCTAssertEqual(try luminance(), baseline, accuracy: 0.03) }
            }
        }
    }

    func testPresentationFocusSelectsInitialInputOnce() throws {
        try runApplicationFixture { try await self.verifyInitialInputFocus() }
    }

    func testPresentationFocusUsesEnabledDefaultWhenThereIsNoInput() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let disabled = KeyViewProxy.Button(title: "Save", target: nil, action: nil)
        disabled.keyEquivalent = "\r"; disabled.isEnabled = false
        let cancel = KeyViewProxy.Button(title: "Cancel", target: nil, action: nil)
        cancel.keyEquivalent = "\u{1b}"
        window.contentView?.addSubview(disabled); window.contentView?.addSubview(cancel)
        DialogAppearance.configureDefaultButton(in: window)
        let scope = NativeFocusCoordinator(); scope.focusesOnPresentation = true
        defer { scope.cancel(); window.close() }
        scope.register(disabled); scope.register(cancel); scope.attach(to: window)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(window.defaultButtonCell === cancel.cell)
        XCTAssertTrue(window.firstResponder === cancel)
        XCTAssertTrue(NativeFocusAppearance.isVisible(in: window))
    }

    func testSheetUsesSharedRadiusWithoutSystemModalFrame() {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 180),
                             styleMask: [.titled, .docModalWindow, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        DialogAppearance.style(window)
        XCTAssertTrue(window.styleMask.contains(.titled))
        XCTAssertTrue(window.styleMask.contains(.docModalWindow))
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertTrue(window.canBecomeKey)
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            XCTAssertNotEqual(window.standardWindowButton(button)?.isHidden, false)
        }
        XCTAssertEqual(window.contentView?.superview?.layer?.cornerRadius, AuvGitStyle.windowCornerRadius)
        XCTAssertEqual(window.contentView?.superview?.layer?.masksToBounds, true)
        XCTAssertFalse(window.isOpaque)
    }

    func testMainWindowClipsTheFrameContainingTheSheetDimmer() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 820),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = EightPointFrameView(content: NSView())
        XCTAssertEqual(window.contentView?.superview?.layer?.cornerRadius, AuvGitStyle.windowCornerRadius)
        XCTAssertEqual(window.contentView?.superview?.layer?.masksToBounds, true)
    }

    func testAlertDefaultSkipsDisabledActionsAndPrefersCancelToDestructive() {
        let disabledSave = AuvGitAlertButton("Save").disabled(true)
        let discard = AuvGitAlertButton("Discard", role: .destructive)
        let cancel = AuvGitAlertButton("Cancel", role: .cancel)
        XCTAssertEqual(DialogAppearance.defaultButtonIndex([disabledSave, discard, cancel]), 2)
        XCTAssertEqual(DialogAppearance.defaultButtonIndex([discard, AuvGitAlertButton("Save"), cancel]), 1)
        XCTAssertNil(DialogAppearance.defaultButtonIndex([disabledSave, cancel.disabled(true)]))
    }

    func testDefaultButtonHighlightDoesNotReplaceDraftEditorFocus() {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 180),
                             styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 180))
        let editor = NSTextView(frame: NSRect(x: 10, y: 60, width: 300, height: 100))
        editor.string = "Unfinished draft"
        let cancel = NSButton(title: "Cancel", target: nil, action: nil)
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "Save", target: nil, action: nil)
        save.keyEquivalent = "\r"
        content.addSubview(editor); content.addSubview(cancel); content.addSubview(save)
        window.contentView = content
        window.makeFirstResponder(editor)
        DialogAppearance.style(window)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(window.defaultButtonCell === save.cell)
        XCTAssertEqual(editor.string, "Unfinished draft")
        save.isEnabled = false
        DialogAppearance.configureDefaultButton(in: window)
        XCTAssertTrue(window.defaultButtonCell === cancel.cell)
        XCTAssertTrue(window.firstResponder === editor)
    }

    func testSheetClipsContentAndOuterFrameAtMainWindowRadius() {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 180),
                             styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        DialogAppearance.style(window)
        for view in [window.contentView, window.contentView?.superview].compactMap({ $0 }) {
            XCTAssertEqual(view.layer?.cornerRadius, AuvGitStyle.windowCornerRadius)
            XCTAssertEqual(view.layer?.masksToBounds, true)
        }
    }

    final class SheetModel: ObservableObject {
        @Published var presented = false
        @Published var draft = "Unfinished draft"
        @Published var showError = false
        var confirmations = 0
        var dismissals = 0
    }

    struct RealSheetFixture: View {
        @ObservedObject var model: SheetModel
        var body: some View {
            Text("Parent").frame(width: 500, height: 400)
                .auvGitSheet(isPresented: $model.presented, onDismiss: { model.dismissals += 1 }) {
                    RealSheetContent(model: model)
                }
        }
    }

    struct RealSheetContent: View {
        @ObservedObject var model: SheetModel
        @Environment(\.dismiss) private var dismiss
        var body: some View {
            VStack {
                StableTextField("Draft", text: $model.draft, initialFocus: true)
                KeyViewProxy(label: "Cancel", keyEquivalent: "\u{1b}") { dismiss() }
                if model.showError { Text("Authentication requires another credential.").frame(height: 70) }
                KeyViewProxy(label: "Continue", prominent: true) { model.confirmations += 1 }
            }.padding(24).frame(width: 360, height: model.showError ? 250 : 180).background(Color.white)
        }
    }
}
