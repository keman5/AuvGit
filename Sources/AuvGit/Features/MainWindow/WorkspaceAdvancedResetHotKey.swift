import AppKit
import Carbon
import Combine

/// macOS can discard ⌘⇧R before it reaches AppKit's key-down monitors.
/// Use a system hotkey only while the main window's commit history owns focus.
@MainActor
final class WorkspaceAdvancedResetHotKey {
    static let shared = WorkspaceAdvancedResetHotKey()
    nonisolated private static let signature: OSType = 0x41554752
    private let observers = ObserverTokens()
    private var inputSourceObserver: NSObjectProtocol?
    private var shortcutObserver: AnyCancellable?
    private var handler: EventHandlerRef?
    private var registration: EventHotKeyRef?
    private weak var registeredWindow: NSWindow?
    private var registrationID: UInt32 = 0
    private var updateScheduled = false

    func start() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                  key.signature == WorkspaceAdvancedResetHotKey.signature else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<WorkspaceAdvancedResetHotKey>.fromOpaque(context).takeUnretainedValue()
            return MainActor.assumeIsolated { owner.handlePress(id: key.id) }
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return }

        for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification,
                     NSWindow.didResignKeyNotification] {
            observers.add(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleUpdate() }
            })
        }
        observers.add(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                                              object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.unregister() }
        })
        inputSourceObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.scheduleUpdate() } }
        shortcutObserver = KeyboardShortcuts.shared.$bindings.sink { [weak self] _ in self?.scheduleUpdate() }
        scheduleUpdate()
    }

    func stop() {
        unregister()
        observers.removeAll()
        if let inputSourceObserver { DistributedNotificationCenter.default().removeObserver(inputSourceObserver) }
        inputSourceObserver = nil
        shortcutObserver = nil
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    func scheduleUpdate() {
        guard handler != nil, !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            updateScheduled = false
            updateRegistration()
        }
    }

    static func targetWindow(_ window: NSWindow?, appIsActive: Bool, binding: ShortcutBinding) -> NSWindow? {
        guard appIsActive, binding == ShortcutCommand.resetAdvanced.defaultBinding,
              let window, window.isKeyWindow, !window.hasActiveSheet,
              let table = window.firstResponder as? CompactHistoryTableView,
              table.usesWorkspaceAdvancedResetHotKey, table.window === window,
              !table.isHiddenOrHasHiddenAncestor else { return nil }
        return window
    }

    private var target: NSWindow? {
        Self.targetWindow(NSApp.keyWindow, appIsActive: NSApp.isActive, binding: KeyboardShortcuts.shared.binding(.resetAdvanced))
    }

    private func updateRegistration() {
        guard handler != nil, let window = target, Self.ansiRProducesR() else {
            unregister()
            return
        }
        if registration != nil, registeredWindow === window { return }
        unregister()
        registrationID &+= 1
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(cmdKey | shiftKey),
            EventHotKeyID(signature: Self.signature, id: registrationID), GetApplicationEventTarget(),
            OptionBits(kEventHotKeyNoOptions), &registration)
        if status == noErr { registeredWindow = window }
    }

    private func unregister() {
        if let registration { UnregisterEventHotKey(registration) }
        registration = nil
        registeredWindow = nil
    }

    private func handlePress(id: UInt32) -> OSStatus {
        guard registration != nil, id == registrationID, let window = target,
              registeredWindow === window else { return OSStatus(eventNotHandledErr) }
        NotificationCenter.default.post(name: .auvGitWorkspaceShortcut, object: ShortcutCommand.resetAdvanced.rawValue,
                                        userInfo: ["window": window])
        return noErr
    }

    /// Keep character-based preferences on layouts that place R on another key.
    private static func ansiRProducesR() -> Bool {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return false }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return false }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        var deadKeyState: UInt32 = 0
        var length = 0
        var character: UniChar = 0
        let status = UCKeyTranslate(layout, UInt16(kVK_ANSI_R), UInt16(kUCKeyActionDown),
                                    UInt32(cmdKey >> 8), UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask),
                                    &deadKeyState, 1, &length, &character)
        return status == noErr && length == 1 && (character == 114 || character == 82)
    }
}
