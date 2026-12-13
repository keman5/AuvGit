import AppKit
import SwiftUI
import XCTest
import AuvGitLocalization
@testable import AuvGit
@testable import GitCore

/// Shared fixtures and event helpers.
extension DialogOperationAuditTests {
    final class Model: ObservableObject {
        @Published var presented = false
        var confirmations = 0
    }

    struct Fixture: View {
        @ObservedObject var model: Model
        let content: () -> AnyView
        var body: some View {
            Text("Dialog audit").frame(width: 1000, height: 760)
                .auvGitSheet(isPresented: $model.presented) { content() }
        }
    }

    struct AlertFixture: View {
        @ObservedObject var model: Model
        let disabled: Bool
        var body: some View {
            Text("Alert audit").frame(width: 500, height: 400)
                .auvGitAlert("Error", isPresented: $model.presented) {
                    AuvGitAlertButton("OK") { model.confirmations += 1 }.disabled(disabled)
                } message: { Text("Diagnostic output") }
        }
    }

    func capture(_ panel: NSWindow, _ name: String) throws {
        guard ProcessInfo.processInfo.environment["AUVGIT_DIALOG_AUDIT_CAPTURE"] == "1" else { return }
        let content = try XCTUnwrap(panel.contentView)
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/auvgit-audit-" + name + ".png"))
    }

    func type(_ value: String, in field: NSTextField) {
        field.stringValue = value
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    // These coordinates exercise the actual SwiftUI hit regions in the fixed
    // 1020 pt tag and 760 pt operation-log layouts, including their labels.
    func click(_ window: NSWindow, x: CGFloat, top: CGFloat) throws {
        let content = try XCTUnwrap(window.contentView)
        let point = content.convert(NSPoint(x: x, y: content.isFlipped ? top : content.bounds.height - top), to: nil)
        window.makeKey()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            NSApp.sendEvent(event)
        }
    }

    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    func window(_ content: AnyView) -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 50, y: 50, width: 1000, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: content)
        return window
    }

    func close(_ window: NSWindow) {
        func endSheets(_ parent: NSWindow) {
            guard let sheet = DialogAppearance.activeSheet(in: parent) else { return }
            let visible = DialogAppearance.visibleWindow(for: sheet)
            if visible !== sheet { endSheets(visible) }
            endSheets(sheet)
            DialogAppearance.endActiveSheet(in: parent)
            visible.orderOut(nil)
        }
        endSheets(window)
        window.close()
    }

    func nestedPanel(_ parent: NSWindow) throws -> NSWindow {
        let anchor = try XCTUnwrap(DialogAppearance.activeSheet(in: parent))
        let outer = DialogAppearance.visibleWindow(for: anchor)
        return DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: anchor) ?? DialogAppearance.activeSheet(in: outer)))
    }

    func panel(_ parent: NSWindow) throws -> NSWindow {
        DialogAppearance.visibleWindow(for: try XCTUnwrap(DialogAppearance.activeSheet(in: parent)))
    }

    func key(_ panel: NSWindow, _ text: String, _ code: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    func settle(_ milliseconds: Int = 400) async throws { try await Task.sleep(for: .milliseconds(milliseconds)) }

    func activate(_ window: NSWindow) async throws {
        window.makeKeyAndOrderFront(nil)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
        try await settle(100)
    }

    func runApp(_ body: @escaping @MainActor () async throws -> Void) throws {
        let app = NSApplication.shared, policy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(policy) }
        var failure: Error?
        Task { @MainActor in
            do { try await body() } catch { failure = error }
            app.stop(nil)
            if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) { app.postEvent(wake, atStart: false) }
        }
        app.run()
        if let failure { throw failure }
    }
}
