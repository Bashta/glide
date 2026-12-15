import AppKit
import ApplicationServices

/// Accessibility helpers for the executor.
///
/// Every query sets a short per-element messaging timeout first, so an unresponsive app can
/// stall a call for at most a fraction of a second instead of the 6 s system default. The
/// global (system-wide) timeout is never changed, because that would affect perception too.
enum ActuationAX {
    /// Result of re-reading an element's frame.
    enum FrameReading {
        case frame(CGRect)
        /// The element no longer exists.
        case gone
        /// The frame couldn't be read (timeout, unsupported attribute, no permission).
        case unavailable
    }

    enum PressOutcome: Sendable {
        case performed
        case unsupported
        case failed
    }

    /// Per-element timeout for frame and focus queries.
    static let queryTimeout: Float = 0.3
    /// Per-element timeout for AXPress. Pressing a menu bar item (or an item that opens a modal)
    /// blocks until the menu or modal closes. The request is already delivered when the timeout
    /// hits, so a timeout counts as performed and this short value just bounds the wait.
    static let pressTimeout: Float = 0.1

    /// The element's live frame in Quartz global points (position and size read in one round trip).
    static func currentFrame(of element: AXUIElement) -> FrameReading {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        let attributes = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
        var values: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values)
        if status == .invalidUIElement { return .gone }
        guard status == .success, let list = values as? [AnyObject], list.count == 2 else { return .unavailable }
        guard let position = axValue(list[0]), let size = axValue(list[1]) else { return .unavailable }

        var origin = CGPoint.zero
        var extent = CGSize.zero
        if AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &extent) {
            return .frame(CGRect(origin: origin, size: extent))
        }
        // Per-attribute failures come back as AXValues of type .axError.
        var error = AXError.success
        if AXValueGetValue(position, .axError, &error), error == .invalidUIElement { return .gone }
        return .unavailable
    }

    /// True when the system-wide focused element is a secure (password) text field.
    ///
    /// Equivalent to `AXFocusedUIElement` of the system-wide element, but asked of the focused
    /// application directly so the query can carry its own short timeout.
    static func focusedElementIsSecure() -> Bool {
        guard let app = focusedApplication() else { return false }
        // Querying our own process from the main thread would stall until the timeout; the agent
        // never types into Freefall's own windows anyway.
        var pid: pid_t = 0
        if AXUIElementGetPid(app, &pid) == .success, pid == ProcessInfo.processInfo.processIdentifier { return false }
        AXUIElementSetMessagingTimeout(app, queryTimeout)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = axElement(focusedRef) else { return false }
        return isSecureTextField(focused)
    }

    /// Performs AXPress off the main thread if the element supports it.
    static func press(_ element: AXUIElement) async -> PressOutcome {
        let box = ElementBox(element: element)
        return await Task.detached(priority: .userInitiated) { () -> PressOutcome in
            AXUIElementSetMessagingTimeout(box.element, pressTimeout)
            var names: CFArray?
            guard AXUIElementCopyActionNames(box.element, &names) == .success,
                  let actions = names as? [String], actions.contains(kAXPressAction) else { return .unsupported }
            switch AXUIElementPerformAction(box.element, kAXPressAction as CFString) {
            case .success, .cannotComplete: return .performed
            default: return .failed
            }
        }.value
    }

    // MARK: - Private

    /// AXUIElement is an immutable CF handle that is safe to use from any thread.
    private struct ElementBox: @unchecked Sendable {
        let element: AXUIElement
    }

    private static func focusedApplication() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var appRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
           let app = axElement(appRef) {
            return app
        }
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return AXUIElementCreateApplication(pid)
    }

    private static func isSecureTextField(_ element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
              let list = values as? [AnyObject] else { return false }
        let secure = kAXSecureTextFieldSubrole as String
        return list.contains { ($0 as? String) == secure }
    }

    private static func axElement(_ ref: CFTypeRef?) -> AXUIElement? {
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private static func axValue(_ object: AnyObject) -> AXValue? {
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        return (object as! AXValue)
    }
}
