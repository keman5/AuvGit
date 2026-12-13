import AppKit
import SwiftUI
import XCTest
import GitCore
@testable import AuvGit

/// Sheets, preferences and text editors.
extension NativeFocusBridgeTests {
    struct CloneSheetFixture: View {
        @ObservedObject var presentation: PresentationModel
        let store: RepositoryStore
        var body: some View {
            StableTextField("Parent", text: .constant(""))
                .frame(width: 400, height: 250).nativeFocusRoot()
                .auvGitSheet(isPresented: $presentation.presented) {
                    CreateRepositorySheet(store: store)
                }
        }
    }

    struct AlertSheetFixture: View {
        @ObservedObject var presentation: PresentationModel
        var body: some View {
            Text("Parent").frame(width: 400, height: 250).nativeFocusRoot()
                .auvGitAlert("Confirm", isPresented: $presentation.presented) {
                    AuvGitAlertButton("Cancel", role: .cancel)
                    AuvGitAlertButton("Disabled").disabled(true)
                    AuvGitAlertButton("Continue")
                }
        }
    }

    func testRealAlertButtonsAreKeyboardReachableAndSkipDisabled() throws {
        _ = NSApplication.shared
        let model = PresentationModel()
        let host = NSHostingView(rootView: AlertSheetFixture(presentation: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { DialogAppearance.endActiveSheet(in: window); window.close() }
        drain(host); model.presented = true
        // Sheet presentation is asynchronous; under full-suite load it can
        // take longer than a fixed drain. Poll instead of assuming timing.
        var anchor: NSWindow?
        for _ in 0..<50 where anchor == nil {
            drain(host)
            anchor = DialogAppearance.activeSheet(in: window)
        }
        let sheet = DialogAppearance.visibleWindow(for: try XCTUnwrap(anchor)), content = try XCTUnwrap(sheet.contentView)
        func candidates(_ view: NSView) -> [NSView] {
            (view.canBecomeKeyView ? [view] : []) + view.subviews.flatMap(candidates)
        }
        var reachable = candidates(content)
        for _ in 0..<50 where reachable.count != 2 {
            drain(content)
            reachable = candidates(content)
        }
        XCTAssertEqual(reachable.count, 2, "Only the two enabled actions should participate in the loop")
        XCTAssertFalse(sheet.firstResponder is NSControl, "Opening an alert must wait for Tab")
        XCTAssertFalse(NativeFocusAppearance.isVisible(in: sheet))
        NSApplication.shared.sendEvent(tabEvent(in: sheet))
        XCTAssertTrue(NativeFocusAppearance.isVisible(in: sheet))
        let first = try XCTUnwrap(sheet.firstResponder as? NSView)
        XCTAssertEqual((first as? NSButton)?.title, "Cancel", "First Tab advances from the default Continue action")
        XCTAssertTrue(reachable.contains { $0 === first })
        NSApplication.shared.sendEvent(tabEvent(in: sheet))
        let second = try XCTUnwrap(sheet.firstResponder as? NSView)
        XCTAssertFalse(second === first)
        XCTAssertTrue(reachable.contains { $0 === second })
        NSApplication.shared.sendEvent(tabEvent(in: sheet, backwards: true))
        XCTAssertTrue(sheet.firstResponder === first)
    }

    func testRealCloneSheetWaitsForTabThenVisitsInputs() throws {
        try runApplicationFixture { try await self.verifyRealCloneSheet() }
    }

    func verifyRealCloneSheet() async throws {
        let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(policy) }
        let pasteboard = NSPasteboard.general
        let clipboard = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        pasteboard.clearContents()
        defer {
            pasteboard.clearContents()
            pasteboard.writeObjects(clipboard.map { values in
                let item = NSPasteboardItem()
                for (type, data) in values { item.setData(data, forType: type) }
                return item
            })
        }
        let defaults = UserDefaults.standard
        let draft = defaults.object(forKey: RepositoryCreationDraft.preference)
        defaults.removeObject(forKey: RepositoryCreationDraft.preference)
        defer {
            if let draft { defaults.set(draft, forKey: RepositoryCreationDraft.preference) }
            else { defaults.removeObject(forKey: RepositoryCreationDraft.preference) }
        }
        let model = PresentationModel(), store = RepositoryStore(persistsSession: false)
        store.creationOperation.prepare(initialClone: true)
        let host = NSHostingView(rootView: CloneSheetFixture(presentation: model, store: store))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer {
            model.presented = false; drain(host)
            DialogAppearance.endActiveSheet(in: window)
            window.close(); drain(host)
        }
        drain(host)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        app.activate(ignoringOtherApps: true)
        try await Task.sleep(for: .milliseconds(200))
        model.presented = true; drain(host)
        try await Task.sleep(for: .milliseconds(400))
        let activationDeadline = ContinuousClock.now + .seconds(2)
        repeat {
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            app.activate(ignoringOtherApps: true)
            try await Task.sleep(for: .milliseconds(50))
        } while !app.isActive && ContinuousClock.now < activationDeadline
        XCTAssertTrue(app.isActive)
        let anchor = try XCTUnwrap(DialogAppearance.activeSheet(in: window))
        let sheet = DialogAppearance.visibleWindow(for: anchor)
        let content = try XCTUnwrap(sheet.contentView)
        drain(content)
        let source = try XCTUnwrap(fields(content).first { $0.accessibilityLabel() == workflowText("Clone URL or local path") })
        XCTAssertTrue(sheet.canBecomeKey, "Styling must preserve the sheet's keyboard eligibility")
        XCTAssertTrue(sheet.isKeyWindow)
        XCTAssertFalse(sheet.firstResponder is NSControl, "Opening clone must wait for Tab")
        XCTAssertFalse(NativeFocusAppearance.isVisible(in: sheet))
        for _ in 0..<8 where !ownsFocus(source, sheet) {
            NSApplication.shared.sendEvent(tabEvent(in: sheet)); drain(content)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(ownsFocus(source, sheet))
        drain(content)
        XCTAssertEqual(source.focusRingType, .default)
        NSApplication.shared.sendEvent(tabEvent(in: sheet))
        let destination = try XCTUnwrap(fields(content).first { $0.accessibilityLabel() == workflowText("Destination folder") })
        XCTAssertTrue(ownsFocus(destination, sheet))
        NSApplication.shared.sendEvent(tabEvent(in: sheet, backwards: true))
        XCTAssertTrue(ownsFocus(source, sheet))
    }

    func testRepositoryToolsCloseActionIsKeyboardReachable() throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: RepositoryTools(store: RepositoryStore(persistsSession: false)).nativeFocusRoot())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }; drain(host)
        func candidates(_ view: NSView) -> [NSView] { (view.canBecomeKeyView ? [view] : []) + view.subviews.flatMap(candidates) }
        let reachable = candidates(host)
        XCTAssertTrue(reachable.contains { ($0 as? KeyViewProxy.Button)?.title == workflowText("Close") },
            "The enabled Close action is reachable through its native button")
    }

    func testPreferencesFormRetainsNativeKeyboardStops() throws {
        try runApplicationFixture { try await self.verifyPreferencesTraversal() }
    }

    func verifyPreferencesTraversal() async throws {
        let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(policy) }
        let host = NSHostingView(rootView: PreferencesWindow(store: RepositoryStore(persistsSession: false)).nativeFocusRoot())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 780), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await activateWindow(window)
        drain(host)
        let search = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == prefsText("Search preferences") })
        func candidates(_ view: NSView) -> [NSView] { (view.canBecomeKeyView ? [view] : []) + view.subviews.flatMap(candidates) }
        XCTAssertGreaterThan(candidates(host).count, 4, "Category actions and form controls must contribute keyboard stops")
        window.recalculateKeyViewLoop()
        NativeFocusAppearance.forWindow(window).beginNavigation()
        window.makeFirstResponder(search)
        var visited = Set<ObjectIdentifier>()
        for _ in 0..<40 {
            app.sendEvent(tabEvent(in: window))
            if ownsFocus(search, window) { break }
            if let view = window.firstResponder as? NSView { visited.insert(ObjectIdentifier(view)) }
        }
        XCTAssertTrue(ownsFocus(search, window), "Preferences should have a closed native key-view loop")
        XCTAssertGreaterThan(visited.count, 4, "Category actions and form controls must contribute keyboard stops")
    }

    struct Editor: NSViewRepresentable {
        func makeNSView(context: Context) -> ComparisonTextView { ComparisonTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 80), textContainer: nil) }
        func updateNSView(_ view: ComparisonTextView, context: Context) {}
    }

    struct EditorFixture: View {
        var body: some View {
            VStack { StableTextField("Before", text: .constant("")); Editor().frame(height: 80); StableTextField("After", text: .constant("")) }.padding().nativeFocusRoot()
        }
    }

    struct NativeEditor: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    func testOtherTextEditorsSupportControlTab() throws {
        try verifyControlTab([CommitPlaceholderTextView(frame: .zero), ReadOnlyDiffTextView(frame: .zero)])
    }

    func testTerminalControlTabRequiresActiveGUIWindow() throws {
        try verifyControlTab([TerminalSession(directory: FileManager.default.temporaryDirectory).view])
    }

    func verifyControlTab(_ editors: [NSView]) throws {
        _ = NSApplication.shared
        for editor in editors {
            let host = NSHostingView(rootView: VStack { StableTextField("Before", text: .constant("")); NativeEditor(view: editor).frame(height: 80); StableTextField("After", text: .constant("")) }.padding().nativeFocusRoot().background(TerminalShortcutMonitor(toggle: {})))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 250), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            drain(host)
            window.makeKey()
            if editor is RepositoryTerminalView {
                try XCTSkipUnless(window.isKeyWindow, "This XCTest process cannot activate a key window; verify the terminal's scoped event monitor in the installed app.")
            }
            let before = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == "Before" })
            let after = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == "After" })
            func tab(_ flags: NSEvent.ModifierFlags) -> NSEvent { NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)! }
            XCTAssertTrue(window.makeFirstResponder(editor))
            if editor is RepositoryTerminalView { NSApplication.shared.sendEvent(tab(.control)) }
            else { editor.keyDown(with: tab(.control)) }
            XCTAssertTrue(ownsFocus(after, window), "\(type(of: editor)) forward")
            window.makeFirstResponder(editor)
            if editor is RepositoryTerminalView { NSApplication.shared.sendEvent(tab([.control, .shift])) }
            else { editor.keyDown(with: tab([.control, .shift])) }
            XCTAssertTrue(ownsFocus(before, window), "\(type(of: editor)) backward")
        }
    }

    func testCodeEditorRetainsTabAndControlTabLeavesInBothDirections() throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: EditorFixture())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 250), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        drain(host)
        func find(_ view: NSView) -> ComparisonTextView? { (view as? ComparisonTextView) ?? view.subviews.compactMap(find).first }
        let editor = try XCTUnwrap(find(host))
        let before = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == "Before" })
        let after = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == "After" })
        func tab(_ flags: NSEvent.ModifierFlags) -> NSEvent { NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)! }
        window.makeFirstResponder(editor)
        editor.keyDown(with: tab([]))
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.string, "\t")
        editor.keyDown(with: tab(.control))
        XCTAssertTrue(ownsFocus(after, window))
        window.makeFirstResponder(editor)
        editor.keyDown(with: tab([.control, .shift]))
        XCTAssertTrue(ownsFocus(before, window))
    }

    func testSheetPreventsParentRequestFromTakingFocus() throws {
        try runApplicationFixture { try await self.verifySheetPreventsParentRequestFromTakingFocus() }
    }

    func verifySheetPreventsParentRequestFromTakingFocus() async throws {
        let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(policy) }
        let parent = Model(), sheet = Model()
        let (window, host) = hosted(parent), (panel, panelHost) = hosted(sheet)
        defer { window.endSheet(panel); panel.close(); window.close() }
        panel.orderOut(nil)
        window.beginSheet(panel, completionHandler: nil)
        drain(panelHost)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        app.activate(ignoringOtherApps: true)
        try await Task.sleep(for: .milliseconds(200))
        panel.makeKey()
        XCTAssertTrue(panel.isKeyWindow)
        parent.usernameVisible = true; parent.request = UUID(); drain(host)
        let source = try XCTUnwrap(fields(panelHost).first { $0.accessibilityLabel() == "Source" })
        XCTAssertFalse(ownsFocus(source, panel))
        app.sendEvent(tabEvent(in: panel))
        XCTAssertTrue(ownsFocus(source, panel))
        XCTAssertFalse(ownsFocus(try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == "Username" }), window))
    }

    func testDeferredParentRequestWaitsForTabAfterSheetCloses() throws {
        let parent = Model(), sheet = Model()
        let (window, host) = hosted(parent), (panel, panelHost) = hosted(sheet)
        defer { if window.attachedSheet != nil { window.endSheet(panel) }; panel.close(); window.close() }
        panel.orderOut(nil); window.beginSheet(panel); drain(panelHost)
        parent.usernameVisible = true; parent.request = UUID(); drain(host)
        let username = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == "Username" })
        XCTAssertFalse(ownsFocus(username, window))
        window.endSheet(panel); drain(host)
        XCTAssertFalse(ownsFocus(username, window), "Closing a sheet must not focus a parent control")
        NSApplication.shared.sendEvent(tabEvent(in: window))
        XCTAssertTrue(ownsFocus(username, window))
    }

    func testClonePresentationWaitsForTabWithoutStealingFocusOnUpdate() throws {
        try runApplicationFixture { try await self.verifyCloneFocusOnUpdate() }
    }

    func verifyCloneFocusOnUpdate() async throws {
        let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(policy) }
        let defaults = UserDefaults.standard
        let draft = defaults.object(forKey: RepositoryCreationDraft.preference)
        defer { if let draft { defaults.set(draft, forKey: RepositoryCreationDraft.preference) } else { defaults.removeObject(forKey: RepositoryCreationDraft.preference) } }
        defaults.removeObject(forKey: RepositoryCreationDraft.preference)
        let store = RepositoryStore(persistsSession: false)
        store.creationOperation.prepare(initialClone: true)
        let host = NSHostingView(rootView: CreateRepositorySheet(store: store))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.autorecalculatesKeyViewLoop = false
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await activateWindow(window)
        drain(host)
        let source = try XCTUnwrap(fields(host).first { $0.placeholderString == workflowText("Clone URL or local path") || $0.accessibilityLabel() == workflowText("Clone URL or local path") })
        XCTAssertFalse(ownsFocus(source, window), "Opening clone must wait for Tab")
        for _ in 0..<4 where !self.ownsFocus(source, window) { app.sendEvent(self.tabEvent(in: window)) }
        XCTAssertTrue(ownsFocus(source, window))
        XCTAssertTrue(window.autorecalculatesKeyViewLoop, "The presentation should enable native key-view recalculation")
        let destination = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == workflowText("Destination folder") })
        window.makeFirstResponder(destination)
        store.isBusy = false
        drain(host)
        XCTAssertTrue(ownsFocus(destination, window), "An ordinary update must not steal focus")
        destination.currentEditor()?.insertTab(nil)
        XCTAssertEqual((window.firstResponder as? NSButton)?.title, workflowText("Choose parent folder…"))
        window.selectNextKeyView(nil)
        XCTAssertEqual((window.firstResponder as? NSButton)?.title, workflowText("Cancel"))
        window.makeFirstResponder(source)
        source.currentEditor()?.insertBacktab(nil)
        XCTAssertEqual((window.firstResponder as? NSButton)?.title, workflowText("Clone existing repository"))
    }
}
