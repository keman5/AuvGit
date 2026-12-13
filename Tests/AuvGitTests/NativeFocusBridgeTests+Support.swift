import AppKit
import SwiftUI
import XCTest
import GitCore
@testable import AuvGit

/// Shared hosting and event helpers.
extension NativeFocusBridgeTests {
    func tabEvent(in window: NSWindow, backwards: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: backwards ? .shift : [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: backwards ? "\u{19}" : "\t", charactersIgnoringModifiers: backwards ? "\u{19}" : "\t", isARepeat: false, keyCode: 48)!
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
        app.run()
        if let failure { throw failure }
    }

    func drain(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded() }
    }

    func fields(_ view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
    }

    func ownsFocus(_ field: NSTextField, _ window: NSWindow) -> Bool {
        window.firstResponder === field || (field.currentEditor() != nil && window.firstResponder === field.currentEditor())
    }

    func hosted(_ model: Model) -> (NSWindow, NSHostingView<Fixture>) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: Fixture(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        drain(host)
        return (window, host)
    }

    func activateWindow(_ window: NSWindow) async throws {
        let app = NSApplication.shared
        for _ in 0..<40 where !app.isActive || !window.isKeyWindow {
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            app.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(app.isActive && window.isKeyWindow)
    }
}
