import AppKit
import SwiftUI
import XCTest
import GitCore
@testable import AuvGit

@MainActor
final class NativeFocusBridgeTests: XCTestCase {
    func testWorkspaceUntrackedCheckboxSupportsTabAndSpace() throws {
        _ = NSApplication.shared
        let request = WorkspaceCommitRequest(repository: GitRepository(url: URL(fileURLWithPath: "/tmp")), message: "unused", hasTrackedChanges: false)
        let host = NSHostingView(rootView: WorkspaceCommitSheet(store: RepositoryStore(persistsSession: false), request: request).nativeFocusRoot())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        drain(host)
        func buttons(_ view: NSView) -> [NSButton] { (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons) }
        let checkbox = try XCTUnwrap(buttons(host).first { $0.title == workflowText("Include untracked files") })
        XCTAssertEqual(checkbox.state, .on, "New commit dialogs include untracked files by default")
        let initialFont = try XCTUnwrap(checkbox.font)
        let initialSize = checkbox.intrinsicContentSize
        XCTAssertTrue(checkbox.canBecomeKeyView)
        XCTAssertFalse(window.firstResponder === checkbox, "Presentation must not focus the checkbox")
        window.recalculateKeyViewLoop()
        window.makeFirstResponder(window)
        for _ in 0..<6 {
            NSApplication.shared.sendEvent(tabEvent(in: window))
            if window.firstResponder === checkbox { break }
        }
        XCTAssertTrue(window.firstResponder === checkbox)
        let space = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        checkbox.keyDown(with: space); drain(host)
        XCTAssertEqual(checkbox.state, .off)
        XCTAssertEqual(checkbox.font, initialFont, "Checking must not change the label font")
        XCTAssertEqual(checkbox.intrinsicContentSize, initialSize, "Checking must not resize the control")
        checkbox.keyDown(with: space); drain(host)
        XCTAssertEqual(checkbox.state, .on)
        XCTAssertEqual(checkbox.font, initialFont, "Unchecking must restore only state, not change typography")
        XCTAssertEqual(checkbox.intrinsicContentSize, initialSize)
    }

    final class ScopeRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Bool] = []
        func append(_ value: Bool) { lock.lock(); values.append(value); lock.unlock() }
        var last: Bool? { lock.lock(); defer { lock.unlock() }; return values.last }
    }

    final class Model: ObservableObject {
        @Published var usernameVisible = false
        @Published var request: UUID?
        @Published var text = ""
        @Published var disabled = false
    }

    struct Fixture: View {
        @ObservedObject var model: Model
        var body: some View {
            VStack {
                StableTextField("Source", text: $model.text, initialFocus: true)
                if model.usernameVisible { StableTextField("Username", text: $model.text, focusRequest: model.request) }
                StableTextField("Disabled", text: .constant("")).disabled(model.disabled)
                KeyViewProxy(label: "Choose") {}
                KeyViewProxy(label: "Save", checked: false) {}
                StableTextField("Destination", text: .constant(""))
            }.padding().nativeFocusRoot()
        }
    }

    struct ScopeProbe: NSViewRepresentable {
        @Environment(\.nativeFocusScope) private var scope
        let recorder: ScopeRecorder
        func makeNSView(context: Context) -> NSView { NSView() }
        func updateNSView(_ view: NSView, context: Context) { recorder.append(scope != nil) }
    }

    final class SplitModel: ObservableObject { @Published var revision = 0 }

    final class PresentationModel: ObservableObject { @Published var presented = false }

    struct SplitFixture: View {
        @ObservedObject var model: SplitModel
        let recorder: ScopeRecorder
        var body: some View {
            WorkspaceFooterSplit(
                history: ScopeProbe(recorder: recorder).id(model.revision),
                commit: EmptyView()
            )
        }
    }

    func testInheritedFieldsCannotRebindParentWindowScope() throws {
        _ = NSApplication.shared
        let scope = NativeFocusCoordinator()
        let parentHost = NSHostingView(rootView: StableTextField("Parent", text: .constant(""), initialFocus: true)
            .environment(\.nativeFocusScope, scope).background(NativeFocusBridge(scope: scope)))
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 450, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false; parent.contentView = parentHost; parent.makeKeyAndOrderFront(nil)
        defer { parent.close() }; drain(parentHost)
        let responder = parent.nextResponder
        let host = NSHostingView(rootView: VStack {
            StableTextField("Foreign", text: .constant(""))
            ComparisonSearchField(text: .constant(""), placeholder: "Foreign search", onNavigate: { _ in }, onEscape: {})
        }.environment(\.nativeFocusScope, scope))
        let child = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        child.isReleasedWhenClosed = false; child.contentView = host; child.makeKeyAndOrderFront(nil)
        defer { child.close() }; drain(host)
        XCTAssertTrue(parent.nextResponder === responder, "Only the owning root may bind a presentation; inherited fields must not migrate it")
        parent.makeFirstResponder(parent); NSApplication.shared.sendEvent(tabEvent(in: parent))
        XCTAssertTrue(ownsFocus(try XCTUnwrap(fields(parentHost).first), parent))
    }

    func testRemovingNestedScopesPreservesOriginalResponderChain() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let original = NSResponder(); window.nextResponder = original
        let first = NativeFocusCoordinator(), second = NativeFocusCoordinator()
        first.attach(to: window); second.attach(to: window)
        first.cancel(); second.cancel()
        XCTAssertTrue(window.nextResponder === original, "Removing an inner scope must not break the remaining responder chain")
    }

    func testReleasingScopeRestoresOriginalResponderChain() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let original = NSResponder(); window.nextResponder = original
        var scope: NativeFocusCoordinator? = NativeFocusCoordinator()
        scope?.attach(to: window); scope = nil
        drain(NSView())
        XCTAssertTrue(window.nextResponder === original, "A field's fallback scope must restore the window chain when released")
    }

    func testDynamicInsertionAndNewTokenMoveFocusOnce() throws {
        let model = Model(), (window, host) = hosted(model)
        defer { window.close() }
        NSApplication.shared.sendEvent(tabEvent(in: window))
        let destination = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == "Destination" })
        window.makeFirstResponder(destination)
        model.usernameVisible = true; model.request = UUID()
        drain(host)
        let username = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == "Username" })
        XCTAssertTrue(ownsFocus(username, window))
        window.makeFirstResponder(destination)
        model.text = "ordinary update"
        drain(host)
        XCTAssertTrue(ownsFocus(destination, window))
        model.request = UUID(); drain(host)
        XCTAssertTrue(ownsFocus(username, window))
    }

    func testEmbeddedSplitHostKeepsFocusScopeAfterUpdate() {
        _ = NSApplication.shared
        let model = SplitModel(), recorder = ScopeRecorder()
        let host = NSHostingView(rootView: SplitFixture(model: model, recorder: recorder))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        drain(host)
        XCTAssertEqual(recorder.last, true)

        model.revision += 1
        drain(host)
        XCTAssertEqual(recorder.last, true)
    }

    func testNativeTraversalSkipsDisabledControlsAndIncludesButtonAndToggle() throws {
        let model = Model(); model.disabled = true
        let (window, host) = hosted(model)
        defer { window.close() }
        let source = try XCTUnwrap(fields(host).first { $0.accessibilityLabel() == "Source" })
        XCTAssertFalse(ownsFocus(source, window))
        NSApplication.shared.sendEvent(tabEvent(in: window))
        XCTAssertTrue(ownsFocus(source, window))
        // Native fields dispatch Tab through their field editor and editing
        // delegate, which selects the next key view relative to the owner.
        source.currentEditor()?.insertTab(nil)
        XCTAssertEqual((window.firstResponder as? NSButton)?.title, "Choose")
        window.selectNextKeyView(nil)
        XCTAssertEqual((window.firstResponder as? NSButton)?.title, "Save")
        window.selectPreviousKeyView(nil)
        XCTAssertEqual((window.firstResponder as? NSButton)?.title, "Choose")
        window.selectPreviousKeyView(nil)
        XCTAssertTrue(ownsFocus(source, window))
    }

    func testIndependentWindowsKeepRequestsScoped() throws {
        let first = Model(), second = Model()
        let (windowA, hostA) = hosted(first), (windowB, hostB) = hosted(second)
        defer { windowA.close(); windowB.close() }
        NSApplication.shared.sendEvent(tabEvent(in: windowA))
        let destinationB = try XCTUnwrap(fields(hostB).first { $0.accessibilityLabel() == "Destination" })
        NativeFocusAppearance.forWindow(windowB).preserveExplicitFocus()
        windowB.makeFirstResponder(destinationB)
        first.usernameVisible = true; first.request = UUID(); drain(hostA)
        XCTAssertTrue(ownsFocus(destinationB, windowB))
        XCTAssertTrue(ownsFocus(try XCTUnwrap(fields(hostA).first { $0.accessibilityLabel() == "Username" }), windowA))
    }
}
