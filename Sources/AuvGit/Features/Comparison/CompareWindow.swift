import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization

func interactionText(_ key: String, _ arguments: CVarArg...) -> String {
    L10n.text(key, table: "Interactions", arguments: arguments)
}
func compareText(_ key: String, _ arguments: CVarArg...) -> String {
    let text = L10n.text(key, table: "Compare", arguments: arguments)
    return text == key ? L10n.text(key, table: "CompareExtras", arguments: arguments) : text
}
extension Notification.Name { static let auvGitWorktreeChanged = Notification.Name("AuvGitWorktreeChanged") }

@MainActor
enum ComparePresenter {
    private static var controllers: [UUID: CompareController] = [:]
    static func show(title: String, repository: GitRepository, target: DiffTarget? = nil, stash: String? = nil, searchOptions: ComparisonSearchOptions? = nil, replacement: String = "", initialLine: Int? = nil, initialPaneID: String = "worktree") {
        let id = UUID()
        let controller = CompareController(title: title, repository: repository, target: target, stash: stash, searchOptions: searchOptions, replacement: replacement, initialLine: initialLine, initialPaneID: initialPaneID) { controllers.removeValue(forKey: id) }
        controllers[id] = controller
        controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
    }
    static var hasUnsavedChanges: Bool { controllers.values.contains { $0.session?.isDirty == true || $0.session?.isBusy == true } }
    static func prepareToTerminate() async -> Bool {
        for controller in Array(controllers.values) {
            guard let session = controller.session else { continue }
            if session.isBusy { return false }
            guard session.isDirty else { continue }
            controller.window?.makeKeyAndOrderFront(nil)
            switch controller.askToClose() {
            case .alertFirstButtonReturn: if !(await session.save()) { return false }
            case .alertSecondButtonReturn: break
            default: return false
            }
        }
        return true
    }
}

@MainActor
private final class FileCompareWindow: NSWindow {
    weak var compareSession: FileCompareSession?
    private func handleEditorUndoKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard event.type == .keyDown, event.charactersIgnoringModifiers?.lowercased() == "z",
              modifiers.contains(.command), !modifiers.contains(.option), !modifiers.contains(.control),
              !hasActiveSheet, let session = compareSession, !session.isBusy, !session.usesPatchLayout else { return false }
        // Search and other form fields own their native undo stack. Only the
        // comparison document's history is routed through these window commands.
        if let text = firstResponder as? NSTextView, text.isFieldEditor { return false }
        if firstResponder is NSTextField { return false }
        let commands = session.activeEditingCommands
        if modifiers.contains(.shift) {
            guard commands.canRedo else { return false }
            commands.redo()
        } else {
            guard commands.canUndo else { return false }
            commands.undo()
        }
        return true
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleEditorUndoKey(event) || super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        if handleEditorUndoKey(event) { return }
        super.sendEvent(event)
    }
}

@MainActor
private final class CompareController: NSWindowController, NSWindowDelegate {
    private let closed: () -> Void
    let session: FileCompareSession?
    private var observer: AnyCancellable?
    private var discardClose = false
    init(title: String, repository: GitRepository, target: DiffTarget?, stash: String?, searchOptions: ComparisonSearchOptions? = nil, replacement: String = "", initialLine: Int? = nil, initialPaneID: String = "worktree", closed: @escaping () -> Void) {
        self.closed = closed
        let path: String?
        switch target {
        case .worktree(let value, _), .staged(let value), .commit(_, let value): path = value
        case .between(_, _, let value, _): path = value
        default: path = nil
        }
        session = path.map { FileCompareSession(repository: repository, path: $0, target: target) }
        let window = FileCompareWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 840), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.compareSession = session
        if let path {
            let fileURL = repository.url.appendingPathComponent(path).standardizedFileURL
            window.title = fileURL.path
            window.representedURL = fileURL
        } else { window.title = title + " — " + interactionText("File Compare") }
        window.minSize = NSSize(width: 1050, height: 600)
        window.isReleasedWhenClosed = false
        if let session { window.contentView = NSHostingView(rootView: FileCompareContent(session: session, onResolved: { [weak window] in window?.performClose(nil) }, searchOptions: searchOptions, replacement: replacement, initialLine: initialLine, initialPaneID: initialPaneID).nativeFocusRoot().background(WindowFrameStyle())) }
        else { window.contentView = NSHostingView(rootView: CompareWindowContent(title: title, repository: repository, target: target, stash: stash).nativeFocusRoot().background(WindowFrameStyle())) }
        WindowFrameAppearance.clip(window)
        super.init(window: window); window.delegate = self; window.center()
        observer = session?.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.window?.isDocumentEdited = self?.session?.isDirty == true }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func askToClose() -> NSApplication.ModalResponse {
        let message = session.map { $0.closeMessage } ?? ""
        return DialogAppearance.confirmClose(message: message)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let session else { return true }
        guard !session.isBusy else { return false }
        guard session.isDirty && !discardClose else { return true }
        switch askToClose() {
        case .alertFirstButtonReturn:
            Task { if await session.save() { discardClose = true; sender.performClose(nil) } }; return false
        case .alertSecondButtonReturn: discardClose = true; return true
        default: return false
        }
    }
    func windowWillClose(_ notification: Notification) { closed() }
}
