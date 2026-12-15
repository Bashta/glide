import AppKit

/// Notices when the user grabs the mouse or keyboard while the agent is working, and when
/// they press Escape twice to stop it.
///
/// Uses an `NSEvent` global monitor (input aimed at other apps) plus a local `.keyDown`
/// monitor (Freefall's own windows, used only for Escape counting). Events Freefall posts
/// itself are recognized by `SyntheticInput.eventTag`, or as a fallback by arriving within
/// 50 ms of `SyntheticInput.lastPostUptime`, and never count as user input.
///
/// - Important: Global *key* monitoring needs Accessibility permission. Without it the
///   global monitor still reports mouse events but key presses silently never arrive, so
///   neither keyboard takeover nor double Escape in other apps can be detected.
@MainActor
final class UserActivityMonitor: UserActivityMonitoring {

    var agentActive = false {
        didSet {
            if agentActive != oldValue { resetTakeover() }
        }
    }

    var onUserTakeover: (() -> Void)?
    var onUserIdle: (() -> Void)?
    var onDoubleEscape: (() -> Void)?

    private enum Tuning {
        /// Accumulated real pointer travel (points) that counts as taking over.
        static let movementThreshold: CGFloat = 6
        /// Pointer travel older than this is forgotten, so slow drift never adds up to a takeover.
        static let movementMemory: TimeInterval = 0.5
        /// Quiet time after a takeover before `onUserIdle`.
        static let idleDelay: TimeInterval = 1.2
        static let doubleEscapeWindow: TimeInterval = 1.0
        /// Events this soon after Freefall posted input are treated as its own.
        static let syntheticEchoWindow: TimeInterval = 0.05
        static let escapeKeyCode: UInt16 = 53
    }

    private static let globalEvents: NSEvent.EventTypeMask = [
        .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseDragged, .rightMouseDragged, .scrollWheel, .keyDown,
    ]

    // nonisolated(unsafe) only so `deinit` can remove the monitors; all other access is on the main actor.
    nonisolated(unsafe) private var globalMonitor: Any?
    nonisolated(unsafe) private var localMonitor: Any?

    private var isTakenOver = false
    private var movement: CGFloat = 0
    private var lastMovementTimestamp: TimeInterval = 0
    private var lastRealInputUptime: TimeInterval = 0
    private var idleTask: Task<Void, Never>?
    private var lastEscapeTimestamp: TimeInterval?

    init() {}

    deinit {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
    }

    func start() {
        if globalMonitor == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: Self.globalEvents) { [weak self] event in
                self?.handle(event, insideFreefall: false)
            }
        }
        if localMonitor == nil {
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handle(event, insideFreefall: true)
                return event
            }
        }
    }

    func stop() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        resetTakeover()
        lastEscapeTimestamp = nil
    }

    // MARK: - Event handling

    private func handle(_ event: NSEvent, insideFreefall: Bool) {
        guard !isSynthetic(event) else { return }

        if event.type == .keyDown, event.keyCode == Tuning.escapeKeyCode, !event.isARepeat {
            registerEscape(at: event.timestamp)
        }
        // Typing into Freefall's own panel (e.g. a steering instruction) is never a takeover.
        guard !insideFreefall, agentActive else { return }
        registerRealInput(event)
    }

    private func registerEscape(at timestamp: TimeInterval) {
        if let last = lastEscapeTimestamp, timestamp - last <= Tuning.doubleEscapeWindow {
            lastEscapeTimestamp = nil
            onDoubleEscape?()
        } else {
            lastEscapeTimestamp = timestamp
        }
    }

    private func registerRealInput(_ event: NSEvent) {
        let now = ProcessInfo.processInfo.systemUptime

        if isTakenOver {
            // Any real input keeps the takeover alive; the idle task watches this timestamp.
            lastRealInputUptime = now
            return
        }

        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
            if event.timestamp - lastMovementTimestamp > Tuning.movementMemory { movement = 0 }
            lastMovementTimestamp = event.timestamp
            movement += hypot(event.deltaX, event.deltaY)
            guard movement > Tuning.movementThreshold else { return }
        default:
            break // Clicks, scrolls and key presses count immediately.
        }

        isTakenOver = true
        movement = 0
        lastRealInputUptime = now
        scheduleIdleCheck()
        onUserTakeover?()
    }

    /// One task per takeover: it sleeps until `idleDelay` after the latest real input and
    /// re-arms itself while input keeps arriving, instead of restarting a timer per event.
    private func scheduleIdleCheck() {
        guard idleTask == nil else { return }
        idleTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let remaining = self?.idleTimeRemaining else { return }
                if remaining <= 0 {
                    self?.endTakeover()
                    return
                }
                try? await Task.sleep(for: .seconds(remaining))
            }
        }
    }

    private var idleTimeRemaining: TimeInterval {
        lastRealInputUptime + Tuning.idleDelay - ProcessInfo.processInfo.systemUptime
    }

    private func endTakeover() {
        idleTask = nil
        guard isTakenOver else { return }
        isTakenOver = false
        movement = 0
        onUserIdle?()
    }

    private func resetTakeover() {
        idleTask?.cancel()
        idleTask = nil
        isTakenOver = false
        movement = 0
    }

    private func isSynthetic(_ event: NSEvent) -> Bool {
        if let cgEvent = event.cgEvent,
           cgEvent.getIntegerValueField(.eventSourceUserData) == SyntheticInput.eventTag {
            return true
        }
        let lastPost = SyntheticInput.lastPostUptime
        guard lastPost > 0 else { return false }
        let window = 0..<Tuning.syntheticEchoWindow
        return window.contains(event.timestamp - lastPost)
            || window.contains(ProcessInfo.processInfo.systemUptime - lastPost)
    }
}
