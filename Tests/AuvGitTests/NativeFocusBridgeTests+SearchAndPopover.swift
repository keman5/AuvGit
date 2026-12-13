import AppKit
import SwiftUI
import XCTest
import GitCore
@testable import AuvGit

/// Search fields and popovers.
extension NativeFocusBridgeTests {
    struct SearchPopoverFixture: View {
        @ObservedObject var presentation: PresentationModel
        var body: some View {
            Text("Parent").frame(width: 450, height: 300).nativeFocusRoot()
                .popover(isPresented: $presentation.presented) {
                    ComparisonSearchPopover(options: .constant(ComparisonSearchOptions()),
                        replacement: .constant(""), matchCount: 0, onNavigate: { _ in })
                }
        }
    }

    func testRealSwiftUISearchPopoverWaitsForTabBeforeFocusingQuery() throws {
        let app = NSApplication.shared
        var failure: Error?
        Task { @MainActor in
            do { try await verifyRealSearchPopover() } catch { failure = error }
            app.stop(nil)
            if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                app.postEvent(wake, atStart: false)
            }
        }
        app.run()
        if let failure { throw failure }
    }

    func verifyRealSearchPopover() async throws {
        let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(policy) }
        let model = PresentationModel()
        let host = NSHostingView(rootView: SearchPopoverFixture(presentation: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 450, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { model.presented = false; window.close() }
        let activationDeadline = ContinuousClock.now + .seconds(2)
        repeat {
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            app.activate(ignoringOtherApps: true)
            try await Task.sleep(for: .milliseconds(50))
        } while !app.isActive && ContinuousClock.now < activationDeadline
        XCTAssertTrue(app.isActive, "The real popover requires an active GUI host")
        model.presented = true
        var query: NSTextField?
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(50))
            query = app.windows.filter { $0 !== window && $0.isVisible }.compactMap(\.contentView)
                .flatMap(fields).first { $0.accessibilityLabel() == comparisonSearchText("Find") }
            if let query, let popup = query.window, popup.isKeyWindow { break }
        }
        let field = try XCTUnwrap(query), popup = try XCTUnwrap(field.window)
        XCTAssertTrue(popup.isKeyWindow)
        XCTAssertFalse(ownsFocus(field, popup), "Opening search must not focus a control until Tab")
        XCTAssertFalse(NativeFocusAppearance.isVisible(in: popup))
        app.sendEvent(tabEvent(in: popup))
        XCTAssertTrue(ownsFocus(field, popup))
        XCTAssertTrue(NativeFocusAppearance.isVisible(in: popup))
    }

    func testComparisonSearchWaitsForTabAfterAttachingToWindow() throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: ComparisonSearchPopover(options: .constant(ComparisonSearchOptions()),
            replacement: .constant(""), matchCount: 0, onNavigate: { _ in }))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 260)
        drain(host)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        drain(host)
        let query = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == comparisonSearchText("Find") })
        XCTAssertFalse(ownsFocus(query, window))
        NSApplication.shared.sendEvent(tabEvent(in: window))
        XCTAssertTrue(ownsFocus(query, window))
    }

    func testComparisonPopoverDoesNotRebindParentScope() throws {
        _ = NSApplication.shared
        let scope = NativeFocusCoordinator()
        let parentHost = NSHostingView(rootView: StableTextField("Parent", text: .constant(""), initialFocus: true)
            .environment(\.nativeFocusScope, scope).background(NativeFocusBridge(scope: scope)))
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 450, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false; parent.contentView = parentHost; parent.makeKeyAndOrderFront(nil)
        defer { parent.close() }
        drain(parentHost)
        let controller = NSViewController()
        let host = NSHostingView(rootView: ComparisonSearchPopover(options: .constant(ComparisonSearchOptions()),
            replacement: .constant(""), matchCount: 0, onNavigate: { _ in }).environment(\.nativeFocusScope, scope))
        controller.view = host
        let popover = NSPopover(); popover.contentViewController = controller; popover.contentSize = NSSize(width: 400, height: 260)
        popover.show(relativeTo: NSRect(x: 5, y: 5, width: 30, height: 30), of: parentHost, preferredEdge: .maxY)
        defer { popover.close() }
        drain(host)
        let query = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == comparisonSearchText("Find") })
        let popupWindow = try XCTUnwrap(host.window)
        func roots(_ view: NSView) -> [NativeFocusBridge.RootView] {
            (view as? NativeFocusBridge.RootView).map { [$0] } ?? view.subviews.flatMap(roots)
        }
        XCTAssertTrue(roots(host).contains { $0.scope !== scope }, "Interactive popover must own a scope instead of inheriting the parent")
        XCTAssertFalse(ownsFocus(query, popupWindow))
        NSApplication.shared.sendEvent(tabEvent(in: popupWindow))
        XCTAssertTrue(ownsFocus(query, popupWindow))
        popover.close(); drain(parentHost)
        let parentField = try XCTUnwrap(fields(parentHost).first)
        parent.makeFirstResponder(parent)
        NSApplication.shared.sendEvent(tabEvent(in: parent))
        XCTAssertTrue(ownsFocus(parentField, parent), "Closing search must leave the parent's coordinator attached to its own window")
    }

    final class SearchInputModel: ObservableObject {
        @Published var options = ComparisonSearchOptions(query: "🙂existing")
        @Published var replacement = "replacement"
        @Published var presented = false
    }

    struct SearchInputFixture: View {
        @ObservedObject var model: SearchInputModel
        var body: some View {
            KeyViewProxy(label: "Search") { model.presented = true }
                .popover(isPresented: $model.presented) {
                    ComparisonSearchPopover(options: $model.options, replacement: $model.replacement,
                        matchCount: 0, onNavigate: { _ in })
                }
                .background(ComparisonKeyboardRegion(standalone: true) { _ in false })
                .nativeFocusRoot()
        }
    }

    func testSearchRefocusSelectsAllFromEitherFieldAndDebouncesTyping() throws {
        try runApplicationFixture { try await self.verifySearchTyping() }
    }

    func verifySearchTyping() async throws {
        let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(policy) }
        let model = SearchInputModel()
        let host = NSHostingView(rootView: SearchInputFixture(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 260), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { model.presented = false; window.close() }
        drain(host)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        app.activate(ignoringOtherApps: true)
        let activationDeadline = ContinuousClock.now + .seconds(2)
        while !app.isActive && ContinuousClock.now < activationDeadline {
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            app.activate(ignoringOtherApps: true)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(app.isActive)
        func buttons(_ view: NSView) -> [NSButton] { (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons) }
        let previouslyVisible = Set(app.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        // Popover presentation is asynchronous and is dropped if the anchor
        // window is not key yet; under full-suite load activation can lag
        // behind isActive. Ensure key status, poll for the Find field, and
        // retry the click once if the first presentation was dropped.
        var foundPopupHost: NSView?
        for attempt in 0..<2 where foundPopupHost == nil {
            if attempt > 0 {
                model.presented = false
                try await Task.sleep(for: .milliseconds(100))
            }
            window.makeKeyAndOrderFront(nil)
            app.activate(ignoringOtherApps: true)
            try XCTUnwrap(buttons(host).first { $0.title == "Search" }).performClick(nil)
            for _ in 0..<60 where foundPopupHost == nil {
                try await Task.sleep(for: .milliseconds(50))
                foundPopupHost = app.windows.filter { $0 !== window && $0.isVisible && !previouslyVisible.contains(ObjectIdentifier($0)) }.compactMap(\.contentView)
                    .first { fields($0).contains { $0.accessibilityLabel() == comparisonSearchText("Find") } }
            }
        }
        let popupHost = try XCTUnwrap(foundPopupHost)
        let popup = try XCTUnwrap(popupHost.window)
        let query = try XCTUnwrap(fields(popupHost).first { $0.accessibilityLabel() == comparisonSearchText("Find") })
        let replacement = try XCTUnwrap(fields(popupHost).first { $0.accessibilityLabel() == comparisonSearchText("Replace with") })
        // Key-window status can be stolen by other GUI activity while the
        // suite runs; reassert it and poll for focus instead of assuming a
        // fixed sleep is enough for AppKit to settle the responder.
        func waitFocus(_ field: NSTextField) async -> Bool {
            for _ in 0..<40 {
                if ownsFocus(field, popup) { return true }
                popup.makeKey()
                try? await Task.sleep(for: .milliseconds(25))
            }
            return ownsFocus(field, popup)
        }
        XCTAssertFalse(ownsFocus(query, popup))
        popup.makeKey()
        app.sendEvent(tabEvent(in: popup))
        let tabFocused = await waitFocus(query)
        XCTAssertTrue(tabFocused, "key=\(popup.isKeyWindow) visible=\(popup.isVisible) responder=\(String(describing: popup.firstResponder)) fieldWindowMatches=\(query.window === popup)")
        XCTAssertEqual(query.currentEditor()?.selectedRange, NSRange(location: 0, length: model.options.query.utf16.count))
        popup.makeFirstResponder(popup)
        NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: popup)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(ownsFocus(query, popup), "An update must not refocus a control automatically")
        popup.makeKey()
        app.sendEvent(tabEvent(in: popup))
        let refocused = await waitFocus(query)
        XCTAssertTrue(refocused)
        popup.makeKey()
        popup.makeFirstResponder(replacement)
        NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: popup)
        let preserved = await waitFocus(replacement)
        XCTAssertTrue(preserved, "Ordinary updates must preserve the user's chosen input field")
        for field in [query, replacement] {
            popup.makeKey()
            popup.makeFirstResponder(field)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: popup.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
            NSApplication.shared.sendEvent(event)
            drain(host)
            let ctrlFFocused = await waitFocus(query)
            XCTAssertTrue(ctrlFFocused)
            XCTAssertEqual(query.currentEditor()?.selectedRange, NSRange(location: 0, length: query.stringValue.utf16.count))
        }
        let editor = try XCTUnwrap(query.currentEditor() as? NSTextView)
        editor.insertText("new", replacementRange: editor.selectedRange())
        XCTAssertEqual(query.stringValue, "new")
        XCTAssertEqual(model.options.query, "🙂existing", "Native input must not synchronously rebuild comparison highlights")
        for _ in 0..<40 where model.options.query != "new" {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(model.options.query, "new")
        let queryKeptFocus = await waitFocus(query)
        XCTAssertTrue(queryKeptFocus)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 0))
        popup.makeKey()
        popup.makeFirstResponder(replacement)
        let replacementFocused = await waitFocus(replacement)
        XCTAssertTrue(replacementFocused)
        let replacementEditor = try XCTUnwrap(replacement.currentEditor() as? NSTextView)
        replacementEditor.selectAll(nil)
        replacementEditor.insertText("updated", replacementRange: replacementEditor.selectedRange())
        try await Task.sleep(for: .milliseconds(250))
        let replacementKeptFocus = await waitFocus(replacement)
        XCTAssertTrue(replacementKeptFocus)
        XCTAssertEqual(replacementEditor.selectedRange(), NSRange(location: 7, length: 0))
    }

    struct SearchFixture: View {
        @ObservedObject var model: Model
        var body: some View {
            VStack {
                ComparisonSearchField(text: $model.text, placeholder: "Query", initialFocus: true,
                    onNavigate: { _ in }, onEscape: {}).disabled(model.disabled)
                StableTextField("After", text: .constant(""))
            }.padding().nativeFocusRoot()
        }
    }

    func testFloatingNoticePopoverOwnsIndependentFocusScope() throws {
        _ = NSApplication.shared
        let parentScope = NativeFocusCoordinator()
        let existingWindows = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        let host = NSHostingView(rootView: FloatingNotice(message: "Test notice", guidance: "Guidance")
            .environment(\.nativeFocusScope, parentScope)
            .background(NativeFocusBridge(scope: parentScope)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 450, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }; drain(host)
        let popup = try XCTUnwrap(NSApplication.shared.windows.first { $0 !== window && !existingWindows.contains(ObjectIdentifier($0)) && $0.isVisible })
        defer { popup.close() }
        func roots(_ view: NSView) -> [NativeFocusBridge.RootView] {
            (view as? NativeFocusBridge.RootView).map { [$0] } ?? view.subviews.flatMap(roots)
        }
        XCTAssertTrue(roots(try XCTUnwrap(popup.contentView)).contains { $0.scope !== parentScope })
    }

    func testComparisonSearchEnabledTargetStillWaitsForTab() throws {
        _ = NSApplication.shared
        let model = Model(); model.disabled = true
        let host = NSHostingView(rootView: SearchFixture(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }; drain(host)
        let query = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == "Query" })
        XCTAssertFalse(query.isEnabled)
        XCTAssertFalse(ownsFocus(query, window))
        model.disabled = false; drain(host)
        XCTAssertFalse(ownsFocus(query, window), "Enabling a field must not focus it automatically")
        NSApplication.shared.sendEvent(tabEvent(in: window))
        XCTAssertTrue(ownsFocus(query, window))
        let after = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == "After" })
        window.makeFirstResponder(after); model.text = "update"; drain(host)
        XCTAssertTrue(ownsFocus(after, window), "An acknowledged initial request must not steal focus")
    }
}
