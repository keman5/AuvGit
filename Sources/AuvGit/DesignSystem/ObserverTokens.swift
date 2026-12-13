import AppKit

/// Owns NotificationCenter observer tokens for a main-actor object.
///
/// Tokens are opaque handles and `NotificationCenter.removeObserver` is
/// thread-safe, but the token type is not Sendable, so a main-actor class
/// cannot touch its token storage from a nonisolated `deinit`. Keeping the
/// tokens in this lock-guarded box lets the box's own deinit unregister them
/// from whichever thread releases the owner last. All mutation is under the
/// lock; hence the unchecked Sendable conformance.
final class ObserverTokens: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String: NSObjectProtocol] = [:]
    private var anonymous: [NSObjectProtocol] = []

    func add(_ token: NSObjectProtocol) {
        lock.lock(); anonymous.append(token); lock.unlock()
    }

    /// Registers `token` under `key`, unregistering any token it replaces.
    func set(_ token: NSObjectProtocol, for key: String) {
        lock.lock(); let replaced = tokens.updateValue(token, forKey: key); lock.unlock()
        if let replaced { NotificationCenter.default.removeObserver(replaced) }
    }

    func remove(for key: String) {
        lock.lock(); let token = tokens.removeValue(forKey: key); lock.unlock()
        if let token { NotificationCenter.default.removeObserver(token) }
    }

    func contains(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return tokens[key] != nil
    }

    func removeAll() {
        lock.lock()
        let all = anonymous + Array(tokens.values)
        anonymous = []; tokens = [:]
        lock.unlock()
        all.forEach(NotificationCenter.default.removeObserver)
    }

    deinit { removeAll() }
}

/// Owns an `NSEvent` local-monitor handle for a main-actor object, for the
/// same deinit reason as `ObserverTokens`. Monitor removal is dispatched to
/// the main queue when the owner is released off the main thread.
final class EventMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var monitor: Any?

    func set(_ monitor: Any?) {
        lock.lock(); let replaced = self.monitor; self.monitor = monitor; lock.unlock()
        if let replaced { Self.remove(replaced) }
    }

    func remove() { set(nil) }

    private static func remove(_ monitor: Any) {
        if Thread.isMainThread { NSEvent.removeMonitor(monitor) }
        else {
            // The handle is an opaque AppKit token; it is only ever handed
            // back to removeMonitor on the main queue.
            struct Handle: @unchecked Sendable { let value: Any }
            let handle = Handle(value: monitor)
            DispatchQueue.main.async { NSEvent.removeMonitor(handle.value) }
        }
    }

    deinit { remove() }
}
