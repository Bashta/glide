import Carbon.HIToolbox
import Foundation

/// A system-wide keyboard shortcut (Carbon `RegisterEventHotKey`).
///
/// Hot keys work without Accessibility permission. Several instances can be alive at once;
/// a single shared Carbon event handler routes each press to the instance that registered it.
/// Create and release instances on the main thread (Carbon's hot-key API is not thread safe).
/// The handler always runs on the main actor.
final class GlobalHotKey {
    private let identifier: UInt32
    private var hotKeyRef: EventHotKeyRef?

    /// Registers `preset`. Returns nil if the shortcut can't be registered, for example because
    /// another app holds it exclusively or this app already registered the same combination.
    init?(preset: HotKeyPreset, handler: @escaping @MainActor () -> Void) {
        let registry = GlobalHotKeyRegistry.shared
        guard registry.installEventHandlerIfNeeded() else { return nil }

        let identifier = registry.add(handler)
        let hotKeyID = EventHotKeyID(signature: GlobalHotKeyRegistry.signature, id: identifier)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(preset.keyCode, preset.carbonModifiers, hotKeyID,
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        guard status == noErr, let ref else {
            registry.remove(identifier)
            return nil
        }
        self.identifier = identifier
        self.hotKeyRef = ref
    }

    deinit {
        unregister()
    }

    /// Releases the shortcut. Safe to call more than once.
    func unregister() {
        guard let hotKeyRef else { return }
        UnregisterEventHotKey(hotKeyRef)
        self.hotKeyRef = nil
        GlobalHotKeyRegistry.shared.remove(identifier)
    }
}

/// Maps hot-key ids to handlers and owns the one Carbon event handler that serves every
/// `GlobalHotKey`. The handler stays installed for the life of the process (it costs nothing
/// while no hot keys are registered).
private final class GlobalHotKeyRegistry: @unchecked Sendable {
    static let shared = GlobalHotKeyRegistry()

    /// Four-char code 'FrFl', stamped on every hot key so foreign events are ignored.
    static let signature: OSType = 0x4672_466C

    private let lock = NSLock()
    private var handlers: [UInt32: @MainActor () -> Void] = [:]
    private var nextIdentifier: UInt32 = 1
    private var eventHandler: EventHandlerRef?

    func installEventHandlerIfNeeded() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if eventHandler != nil { return true }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var ref: EventHandlerRef?
        let status = InstallEventHandler(GetApplicationEventTarget(), globalHotKeyEventCallback, 1, &eventType, nil, &ref)
        guard status == noErr, let ref else { return false }
        eventHandler = ref
        return true
    }

    func add(_ handler: @escaping @MainActor () -> Void) -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        let identifier = nextIdentifier
        nextIdentifier &+= 1
        if nextIdentifier == 0 { nextIdentifier = 1 }
        handlers[identifier] = handler
        return identifier
    }

    func remove(_ identifier: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        handlers[identifier] = nil
    }

    func handler(for identifier: UInt32) -> (@MainActor () -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return handlers[identifier]
    }
}

/// Carbon callback for `kEventHotKeyPressed`. Events on the application target are dispatched
/// by the main run loop, so this normally runs on the main thread already.
private func globalHotKeyEventCallback(_ call: EventHandlerCallRef?, _ event: EventRef?,
                                       _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                   nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
    guard status == noErr, hotKeyID.signature == GlobalHotKeyRegistry.signature,
          GlobalHotKeyRegistry.shared.handler(for: hotKeyID.id) != nil
    else { return OSStatus(eventNotHandledErr) }

    // Look the handler up again on the main actor (by id) so only plain values cross threads.
    let identifier = hotKeyID.id
    if Thread.isMainThread {
        MainActor.assumeIsolated { GlobalHotKeyRegistry.shared.handler(for: identifier)?() }
    } else {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { GlobalHotKeyRegistry.shared.handler(for: identifier)?() }
        }
    }
    return noErr
}
