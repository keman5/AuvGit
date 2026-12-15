import XCTest
import AppKit
import SwiftUI
import GitCore
@testable import AuvGit

@MainActor
final class DialogButtonWidthTests: XCTestCase {
    func testDialogFocusMaskMatchesNativeBezelForActionsAndCheckboxes() throws {
        _ = NSApplication.shared
        func mask(_ button: NSButton) throws -> Data {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 180, pixelsHigh: 28,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.current?.cgContext.clear(NSRect(x: 0, y: 0, width: 180, height: 28))
            button.drawFocusRingMask()
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        for checkbox in [false, true] {
            for size in [NSControl.ControlSize.small, .regular, .large] {
                let native = NSButton(title: "Cancel", target: nil, action: nil)
                let action = KeyViewProxy.Button(title: "Cancel", target: nil, action: nil)
                for button in [native, action] {
                    button.bezelStyle = .rounded
                    button.setButtonType(checkbox ? .switch : .momentaryPushIn)
                    button.controlSize = size
                    button.frame = NSRect(x: 0, y: 0, width: 180, height: 28)
                }
                action.isCheckbox = checkbox
                XCTAssertEqual(try mask(action), try mask(native), "The focus mask must follow the native bezel at \(size), checkbox=\(checkbox)")
            }
        }
    }
    func testWorkspaceCommitButtonsKeepSizeWhenUntrackedCheckboxChangesDefaultAction() async throws {
        _ = NSApplication.shared
        for hasTrackedChanges in [false, true] {
            let store = RepositoryStore(persistsSession: false)
            defer { store.closeTransientSession() }
            let request = WorkspaceCommitRequest(repository: GitRepository(url: URL(fileURLWithPath: "/tmp")),
                message: "Layout only", hasTrackedChanges: hasTrackedChanges)
            let host = NSHostingView(rootView: WorkspaceCommitSheet(store: store, request: request).nativeFocusRoot())
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 240),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            func buttons(_ view: NSView) -> [KeyViewProxy.Button] {
                (view as? KeyViewProxy.Button).map { [$0] } ?? view.subviews.flatMap(buttons)
            }
            func settle() async throws {
                for _ in 0..<5 {
                    host.layoutSubtreeIfNeeded()
                    window.setContentSize(host.fittingSize)
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            try await settle()
            let checkbox = try XCTUnwrap(buttons(host).first { $0.isCheckbox })
            let actions = buttons(host).filter { !$0.isCheckbox }
            XCTAssertEqual(actions.count, 2)
            let initialSizes = actions.map(\.frame.size)
            for _ in 0..<4 {
                checkbox.performClick(nil)
                try await settle()
                for (button, initialSize) in zip(actions, initialSizes) {
                    XCTAssertEqual(button.frame.size, initialSize, "Checkbox updates must not resize either action")
                    XCTAssertEqual(button.frame.height, AuvGitDialogButtonStyle.height, accuracy: 0.5, "All dialog actions use a fixed height")
                }
            }
        }
    }

    func testNativeDialogButtonsKeepMinimumWidthAndGrowForLongTitles() {
        _ = NSApplication.shared
        for prominent in [false, true] {
            let short = NSHostingView(rootView: DialogButton("OK", prominent: prominent) {})
            let long = NSHostingView(rootView: DialogButton("Confirm this repository operation", prominent: prominent) {})
            let disabled = NSHostingView(rootView: DialogButton("OK", prominent: prominent) {}.disabled(true).controlSize(.mini))
            XCTAssertEqual(short.fittingSize.width, 48)
            XCTAssertGreaterThan(long.fittingSize.width, short.fittingSize.width)
            XCTAssertEqual(short.fittingSize.height, AuvGitDialogButtonStyle.height)
            XCTAssertEqual(long.fittingSize.height, AuvGitDialogButtonStyle.height)
            XCTAssertEqual(disabled.fittingSize, short.fittingSize)
        }
    }

    func testSwiftUIDialogActionsUseTwentyFourPointsAcrossButtonStates() {
        _ = NSApplication.shared
        for prominent in [false, true] {
            let enabled = NSHostingView(rootView: Button("Continue") {}
                .buttonStyle(AuvGitDialogButtonStyle(prominent: prominent)).controlSize(.large))
            let disabled = NSHostingView(rootView: Button("Continue", role: .destructive) {}
                .buttonStyle(AuvGitDialogButtonStyle(prominent: prominent)).controlSize(.mini).disabled(true))
            XCTAssertEqual(enabled.fittingSize.height, 24)
            XCTAssertEqual(disabled.fittingSize.height, 24)
        }
    }

    func testCompactPickersUseOptionWidthAndCapLongOptions() {
        _ = NSApplication.shared
        func width(_ titles: [String]) -> CGFloat {
            let host = NSHostingView(rootView: Picker("Example", selection: .constant(0)) {
                ForEach(titles.indices, id: \.self) { index in Text(titles[index]).tag(index) }
            }.auvGitCompactPicker(maxWidth: 180).labelsHidden())
            return host.fittingSize.width
        }
        let shortWidth = width(["API", "CLI"])
        let mediumWidth = width(["Compatible API", "Local command line"])
        XCTAssertGreaterThan(shortWidth, 0)
        XCTAssertLessThan(shortWidth, mediumWidth)
        XCTAssertLessThan(mediumWidth, 180)
        XCTAssertEqual(width([String(repeating: "Long repository path ", count: 20)]), 180)
        XCTAssertEqual(NSHostingView(rootView: AICommitSettingsSheet()).fittingSize.width, 460)
    }

    func testRenderedDialogTitlesAreCenteredInTheTwentyFourPointBezel() throws {
        _ = NSApplication.shared
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for title in ["Apply", "保存", "Đồng ý"] {
                let host = NSHostingView(rootView: DialogButton(title, prominent: true) {})
                host.appearance = NSAppearance(named: appearance)
                host.frame.size = host.fittingSize
                host.layoutSubtreeIfNeeded()
                let button = try XCTUnwrap(firstAction(in: host))
                XCTAssertEqual(button.bounds.height, 24, accuracy: 0.5)
                // A sheet can allocate a taller AppKit frame than SwiftUI reports.
                button.setFrameSize(NSSize(width: button.bounds.width, height: 36))
                let bitmap = try XCTUnwrap(button.bitmapImageRepForCachingDisplay(in: button.bounds))
                button.cacheDisplay(in: button.bounds, to: bitmap)
                func rgb(x: Int, y: Int) -> NSColor? { bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) }
                let x = bitmap.pixelsWide / 2
                let y = bitmap.pixelsHigh / 2
                let fill = try XCTUnwrap(rgb(x: 8, y: y))
                let painted = (0..<bitmap.pixelsHigh).filter { row in
                    guard let color = rgb(x: 8, y: row), color.alphaComponent > 0.95 else { return false }
                    return abs(color.redComponent - fill.redComponent) < 0.03
                        && abs(color.greenComponent - fill.greenComponent) < 0.03
                        && abs(color.blueComponent - fill.blueComponent) < 0.03
                }
                let glyphRows = (3..<(bitmap.pixelsHigh - 3)).filter { row in
                    (max(0, x - 25)..<min(bitmap.pixelsWide, x + 25)).contains { column in
                        guard let color = rgb(x: column, y: row) else { return false }
                        return min(color.redComponent, color.greenComponent, color.blueComponent) > 0.88
                    }
                }
                let top = try XCTUnwrap(painted.first)
                let bottom = try XCTUnwrap(painted.last)
                let scale = Double(bitmap.pixelsHigh) / button.bounds.height
                XCTAssertEqual(Double(bottom - top + 1) / scale, 23, accuracy: 1)
                let glyphTop = try XCTUnwrap(glyphRows.first)
                let glyphBottom = try XCTUnwrap(glyphRows.last)
                XCTAssertEqual(Double(glyphTop + glyphBottom) / 2, Double(top + bottom) / 2,
                               accuracy: 1.5, "\(title) in \(appearance)")
            }
        }
    }

    private func firstAction(in view: NSView) -> KeyViewProxy.Button? {
        (view as? KeyViewProxy.Button) ?? view.subviews.lazy.compactMap { self.firstAction(in: $0) }.first
    }

    func testNativeFocusButtonMinimumWidthDoesNotExpandUnrelatedControls() {
        _ = NSApplication.shared
        let action = NSHostingView(rootView: KeyViewProxy(label: "OK", minimumWidth: AuvGitDialogButtonStyle.minimumWidth) {})
        let ordinary = NSHostingView(rootView: KeyViewProxy(label: "OK") {})
        XCTAssertEqual(action.fittingSize.width, 48)
        XCTAssertLessThan(ordinary.fittingSize.width, 48)
    }
}
