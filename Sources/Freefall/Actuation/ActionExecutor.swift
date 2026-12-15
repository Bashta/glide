import AppKit
import ApplicationServices
import FreefallCore
import os

/// Runs the model's actions strictly in order on a single worker task.
///
/// - `enqueue` returns immediately; a worker starts when the queue was idle.
/// - `drain()` waits until the queue is empty and nothing is in flight (any number of callers).
/// - `cancelAll()` drops the queue, cancels the in-flight action (input loops stop at their next
///   step, without leaving keys or buttons pressed) and resumes all drainers.
/// - While `isPaused`, the worker waits before starting the next action.
///
/// Failures (unresolvable elements, unknown keys, failed `open`) are reported to the delegate and
/// as feedback, and the queue keeps going. A declined confirmation (explicit `confirm`, typing into
/// a password field, or a guarded shortcut such as ⌘Q) drops the rest of the queue, and later
/// actions are dropped too until the agent loop has read the feedback (`takeFeedback`) or called
/// `cancelAll`, so commands the model is still streaming can't run past the user's "no".
@MainActor
final class ActionExecutor: ActionExecuting {
    weak var delegate: ActionExecutorDelegate?

    var isPaused = false {
        didSet {
            if !isPaused { resumePauseWaiters() }
        }
    }

    private let resolver: any ElementResolving
    private let overlay: any OverlayPresenting
    private let settings: AppSettings
    private let input: InputController
    private let launcher: AppLauncher

    private var queue: [Action] = []
    private var worker: Task<Void, Never>?
    /// Bumped by `cancelAll`; a worker or action from an older generation must not report back.
    private var generation = 0
    private var drainWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    private var feedback: [String] = []
    private var lastApprovalUptime: TimeInterval?
    private var isDroppingAfterDecline = false
    private var droppedAfterDeclineCount = 0

    private static let logger = Logger(subsystem: "app.freefall", category: "executor")
    /// A confirmation approved this recently also covers password typing and guarded shortcuts.
    private static let approvalWindow: TimeInterval = 15
    private static let maxFeedbackItems = 20
    private static let maxWait = 15_000
    private static let passwordPrompt = "Type into a password field?"
    /// Half the side of the square drawn around a point target.
    private static let pointAnnotationRadius: CGFloat = 22

    private static let clickSettle: Duration = .milliseconds(35)
    private static let keySettle: Duration = .milliseconds(15)
    private static let typeSettle: Duration = .milliseconds(10)

    init(resolver: any ElementResolving, overlay: any OverlayPresenting, settings: AppSettings,
         input: InputController = InputController(), launcher: AppLauncher = AppLauncher()) {
        self.resolver = resolver
        self.overlay = overlay
        self.settings = settings
        self.input = input
        self.launcher = launcher
        launcher.prewarm()
    }

    // MARK: - ActionExecuting

    func enqueue(_ action: Action) {
        guard !action.isControl else { return }
        if isDroppingAfterDecline {
            droppedAfterDeclineCount += 1
            Self.logger.info("Dropped \(action.actuationKind, privacy: .public) after a declined confirmation")
            return
        }
        queue.append(action)
        startWorkerIfNeeded()
    }

    func drain() async {
        guard isBusy else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || !isBusy {
                    continuation.resume()
                } else {
                    drainWaiters[id] = continuation
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in self?.resumeDrainWaiter(id) }
        }
    }

    func cancelAll() {
        generation &+= 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        isDroppingAfterDecline = false
        droppedAfterDeclineCount = 0
        lastApprovalUptime = nil
        resumePauseWaiters() // a paused (now stale) worker wakes up and exits
        resumeDrainWaiters()
    }

    func takeFeedback() -> [String] {
        var items = feedback
        if droppedAfterDeclineCount > 0 {
            items.append("skipped \(droppedAfterDeclineCount) later command(s) after the user declined")
        }
        feedback.removeAll()
        droppedAfterDeclineCount = 0
        isDroppingAfterDecline = false
        return items
    }

    // MARK: - Queue

    private var isBusy: Bool { worker != nil || !queue.isEmpty }

    private func startWorkerIfNeeded() {
        guard worker == nil else { return }
        let generation = generation
        worker = Task { [weak self] in
            await self?.runQueue(generation: generation)
        }
    }

    private func runQueue(generation gen: Int) async {
        while gen == generation, !Task.isCancelled {
            if isPaused {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    pauseWaiters.append(continuation)
                }
                continue
            }
            guard !queue.isEmpty else { break }
            let action = queue.removeFirst()
            await perform(action, generation: gen)
        }
        // After cancelAll, the new generation owns `worker` and the drainers were already resumed.
        guard gen == generation else { return }
        worker = nil
        resumeDrainWaiters()
    }

    private func resumeDrainWaiters() {
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters.values { waiter.resume() }
    }

    private func resumeDrainWaiter(_ id: UUID) {
        drainWaiters.removeValue(forKey: id)?.resume()
    }

    private func resumePauseWaiters() {
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func addFeedback(_ text: String) {
        feedback.append(text)
        if feedback.count > Self.maxFeedbackItems {
            feedback.removeFirst(feedback.count - Self.maxFeedbackItems)
        }
    }

    // MARK: - Performing

    private enum ExecutorError: Error {
        /// Reported to the delegate and fed back to the model.
        case failed(String)
        /// The user said no: feed back and drop the rest of the queue.
        case declined(String)
    }

    /// Where an action lands on screen.
    private struct ResolvedTarget {
        var point: CGPoint
        var element: ResolvedElement?
    }

    private func perform(_ action: Action, generation gen: Int) async {
        let started = ContinuousClock.now
        let outcome: String
        do {
            try await execute(action, generation: gen)
            outcome = "done"
        } catch ExecutorError.failed(let message) {
            outcome = "failed"
            if gen == generation {
                addFeedback(message)
                delegate?.executorDidFail(action, error: message)
                Self.logger.error("\(action.actuationKind, privacy: .public) failed: \(message, privacy: .public)")
            }
        } catch ExecutorError.declined(let message) {
            outcome = "declined"
            if gen == generation {
                addFeedback("User declined: \(message)")
                queue.removeAll()
                isDroppingAfterDecline = true
            }
        } catch {
            outcome = "cancelled"
        }
        let elapsed = (ContinuousClock.now - started).actuationMilliseconds
        Self.logger.debug("\(action.actuationKind, privacy: .public) \(outcome, privacy: .public) in \(elapsed, format: .fixed(precision: 1)) ms")
    }

    private func execute(_ action: Action, generation gen: Int) async throws {
        switch action {
        case let .click(target, button, count, modifiers):
            let mods = modifiers.isEmpty ? "" : " with " + KeyCombo(modifiers: modifiers, key: "").displayName
            announce(action, "\(Self.clickVerb(button: button, count: count)) \(phrase(for: target))\(mods)")
            try await click(resolve(target), button: button, count: count, modifiers: modifiers)

        case .move(let target):
            announce(action, "Move to \(phrase(for: target))")
            await glide(to: try resolve(target).point)

        case let .drag(from, to):
            announce(action, "Drag \(phrase(for: from)) to \(phrase(for: to))")
            let start = try resolve(from)
            let end = try resolve(to)
            await glide(to: start.point)
            try Task.checkCancellation()
            let duration = max(0.2, settings.mouseSpeed.glideDuration * 1.5)
            overlay.moveAgentCursor(to: end.point, duration: duration)
            await input.drag(from: start.point, to: end.point, duration: duration)
            await settle(Self.clickSettle)

        case let .scroll(target, dx, dy):
            announce(action, Self.scrollDescription(dx: dx, dy: dy) + (target.map { " in \(phrase(for: $0))" } ?? ""))
            var point: CGPoint?
            if let target {
                let resolved = try resolve(target)
                await glide(to: resolved.point)
                try Task.checkCancellation()
                point = resolved.point
            }
            await input.scroll(at: point, dx: dx, dy: dy)

        case .type(let text):
            let isSecure = ActuationAX.focusedElementIsSecure()
            announce(action, isSecure ? "Type into a password field" : "Type “\(text.truncatedForDisplay(40))”")
            if isSecure { try await requireApproval(Self.passwordPrompt, generation: gen) }
            try Task.checkCancellation()
            await input.type(text)
            await settle(Self.typeSettle)

        case let .set(target, text):
            try await set(target, to: text, action: action, generation: gen)

        case .key(let combos):
            announce(action, "Press " + combos.map(\.displayName).joined(separator: " "))
            let unknown = input.unknownKeys(in: combos)
            guard unknown.isEmpty else {
                throw ExecutorError.failed("unknown key " + unknown.map { "\"\($0)\"" }.joined(separator: ", "))
            }
            if let prompt = Self.guardedShortcutPrompt(for: combos) {
                try await requireApproval(prompt, generation: gen)
            }
            try Task.checkCancellation()
            await input.press(combos)
            await settle(Self.keySettle)

        case .open(let target):
            announce(action, "Open \(target.truncatedForDisplay(48))")
            let result: String
            do {
                result = try await launcher.open(target)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ExecutorError.failed(error.localizedDescription)
            }
            try Task.checkCancellation()
            addFeedback(result)

        case .wait(let milliseconds):
            announce(action, action.shortDescription)
            try await Task.sleep(for: .milliseconds(min(max(milliseconds, 0), Self.maxWait)))

        case .say(let text):
            announce(action, text.truncatedForDisplay(60))
            delegate?.executorDidSay(text)

        case .annotate(let annotation):
            announce(action, action.shortDescription)
            overlay.showAnnotation(try resolveAnnotation(annotation))

        case .clearAnnotations:
            announce(action, action.shortDescription)
            overlay.clearAnnotations()

        case .confirm(let message):
            announce(action, action.shortDescription)
            try await askUser(message, generation: gen)

        case .look, .done:
            return // handled by the agent loop
        }
    }

    private func announce(_ action: Action, _ description: String) {
        delegate?.executorWillPerform(action, description: description)
    }

    // MARK: - Pointer actions

    private func click(_ target: ResolvedTarget, button: MouseButton, count: Int, modifiers: [KeyModifier]) async throws {
        await glide(to: target.point)
        try Task.checkCancellation()

        // Menu items respond reliably to AXPress (no hover/timing issues); fall back to clicking.
        if button == .left, count == 1, modifiers.isEmpty,
           let element = target.element, let axElement = element.axElement,
           element.info.isMenuBarItem || element.info.role == "AXMenuItem" || element.info.role == "AXMenuBarItem" {
            let outcome = await ActuationAX.press(axElement)
            try Task.checkCancellation()
            if outcome == .performed {
                overlay.showClickRipple(at: target.point)
                await settle(Self.clickSettle)
                return
            }
        }

        await input.click(at: target.point, button: button, count: count, modifiers: modifiers)
        overlay.showClickRipple(at: target.point)
        await settle(Self.clickSettle)
    }

    /// Focuses the target with a click, selects all, then types the text (or deletes when empty).
    private func set(_ target: Target, to text: String, action: Action, generation gen: Int) async throws {
        let knownSecure = elementInfo(for: target)?.isSecure ?? false
        announce(action, knownSecure
                 ? "Fill password field \(phrase(for: target))"
                 : "Set \(phrase(for: target)) to “\(text.truncatedForDisplay(32))”")
        let resolved = try resolve(target)
        if knownSecure { try await requireApproval(Self.passwordPrompt, generation: gen) }

        await glide(to: resolved.point)
        try Task.checkCancellation()
        await input.click(at: resolved.point, button: .left, count: 1, modifiers: [])
        overlay.showClickRipple(at: resolved.point)
        await settle(Self.clickSettle)
        try Task.checkCancellation()

        // The element list may not have flagged it (e.g. a coordinate target): check what got focus.
        if !knownSecure, ActuationAX.focusedElementIsSecure() {
            try await requireApproval(Self.passwordPrompt, generation: gen)
        }
        try Task.checkCancellation()

        await input.press([KeyCombo(modifiers: [.command], key: "a")])
        await settle(Self.keySettle)
        try Task.checkCancellation()
        if text.isEmpty {
            await input.press([KeyCombo(key: "delete")])
            await settle(Self.keySettle)
        } else {
            await input.type(text)
            await settle(Self.typeSettle)
        }
    }

    /// Glides the real pointer and the overlay's cursor badge together.
    private func glide(to point: CGPoint) async {
        let duration = glideDuration(to: point)
        overlay.moveAgentCursor(to: point, duration: duration)
        await input.moveMouse(to: point, duration: duration)
    }

    /// The configured glide, shortened for short hops (40 % minimum, full length from 600 pt).
    private func glideDuration(to point: CGPoint) -> TimeInterval {
        let base = settings.mouseSpeed.glideDuration
        guard base > 0 else { return 0 }
        let from = input.mouseLocation
        let distance = Double(hypot(point.x - from.x, point.y - from.y))
        guard distance >= 1 else { return 0 }
        return base * min(1, max(0.4, distance / 600))
    }

    /// Short sleep so the target app can keep up; cancellation is noticed by the next check.
    private func settle(_ duration: Duration) async {
        try? await Task.sleep(for: duration)
    }

    // MARK: - Targets

    private func resolve(_ target: Target) throws -> ResolvedTarget {
        switch target {
        case .element(let id):
            guard let element = resolver.resolve(elementID: id), let frame = currentFrame(of: element) else {
                throw ExecutorError.failed(Self.goneMessage(id))
            }
            guard let point = Self.onScreenPoint(in: frame) else {
                throw ExecutorError.failed("#\(id) is off screen; scroll it into view or look again")
            }
            return ResolvedTarget(point: point, element: element)
        case .point(let canvasPoint):
            let point = resolver.currentCanvas.toScreen(canvasPoint)
            guard ScreenGeometry.screen(containingQuartz: point) != nil else {
                throw ExecutorError.failed("\(Self.pointText(canvasPoint)) is outside the screen")
            }
            return ResolvedTarget(point: point, element: nil)
        }
    }

    /// The element's live frame from its AX handle (falling back to the observed frame); nil when
    /// the element is gone or has no size.
    private func currentFrame(of element: ResolvedElement) -> CGRect? {
        var frame = element.info.frame
        if let axElement = element.axElement {
            switch ActuationAX.currentFrame(of: axElement) {
            case .frame(let live): frame = live
            case .gone: return nil
            case .unavailable: break
            }
        }
        return frame.width > 0 && frame.height > 0 ? frame : nil
    }

    /// The frame's center if it is on a display, else the center of its largest visible part.
    private static func onScreenPoint(in frame: CGRect) -> CGPoint? {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if ScreenGeometry.screen(containingQuartz: center) != nil { return center }
        var best = CGRect.null
        for screen in NSScreen.screens {
            let visible = frame.intersection(ScreenGeometry.quartzFrame(of: screen))
            guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { continue }
            if best.isNull || visible.width * visible.height > best.width * best.height { best = visible }
        }
        return best.isNull ? nil : CGPoint(x: best.midX, y: best.midY)
    }

    private func elementInfo(for target: Target) -> UIElementInfo? {
        guard case .element(let id) = target else { return nil }
        return resolver.resolve(elementID: id)?.info
    }

    /// `“Send”`, `button #12` (no label), `#12` (unknown) or `640,412`.
    private func phrase(for target: Target) -> String {
        switch target {
        case .element(let id):
            guard let info = resolver.resolve(elementID: id)?.info else { return "#\(id)" }
            let label = info.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty { return "“\(label.truncatedForDisplay(32))”" }
            return "\(ObservationFormatter.roleName(info.role, subrole: info.subrole)) #\(id)"
        case .point(let point):
            return Self.pointText(point)
        }
    }

    private static func pointText(_ point: CGPoint) -> String {
        "\(Int(point.x.rounded())),\(Int(point.y.rounded()))"
    }

    private static func goneMessage(_ id: Int) -> String {
        "#\(id) is no longer on screen; look again"
    }

    private static func clickVerb(button: MouseButton, count: Int) -> String {
        switch (button, count) {
        case (.right, _): return "Right-click"
        case (.middle, _): return "Middle-click"
        case (.left, 2): return "Double-click"
        case (.left, 3...): return "Triple-click"
        case (.left, _): return "Click"
        }
    }

    private static func scrollDescription(dx: Int, dy: Int) -> String {
        if dy != 0 { return "Scroll \(dy > 0 ? "down" : "up") \(abs(dy))" }
        return "Scroll \(dx > 0 ? "right" : "left") \(abs(dx))"
    }

    // MARK: - Annotations

    private func resolveAnnotation(_ annotation: Annotation) throws -> ResolvedAnnotation {
        let canvas = resolver.currentCanvas
        var rect: CGRect?
        if let canvasRect = annotation.rect {
            rect = canvas.toScreen(canvasRect.standardized)
        } else if let target = annotation.target {
            switch target {
            case .element(let id):
                guard let element = resolver.resolve(elementID: id), let frame = currentFrame(of: element) else {
                    throw ExecutorError.failed(Self.goneMessage(id))
                }
                rect = frame
            case .point(let canvasPoint):
                let point = canvas.toScreen(canvasPoint)
                let r = Self.pointAnnotationRadius
                rect = CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2)
            }
        }
        return ResolvedAnnotation(kind: annotation.kind,
                                  rect: rect,
                                  points: annotation.points.map { canvas.toScreen($0) },
                                  label: annotation.label,
                                  color: Self.color(named: annotation.color))
    }

    /// Named system colors or `#RRGGBB` / `#RGB`; nil (overlay default) otherwise.
    private static func color(named raw: String?) -> NSColor? {
        guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty else {
            return nil
        }
        switch name {
        case "red": return .systemRed
        case "orange": return .systemOrange
        case "yellow": return .systemYellow
        case "green": return .systemGreen
        case "blue": return .systemBlue
        case "purple": return .systemPurple
        case "pink": return .systemPink
        case "white": return .white
        case "black": return .black
        case "gray", "grey": return .systemGray
        case "cyan": return .systemCyan
        case "teal": return .systemTeal
        case "indigo": return .systemIndigo
        case "brown": return .systemBrown
        case "mint": return .systemMint
        default: break
        }
        guard name.hasPrefix("#") else { return nil }
        var hex = String(name.dropFirst())
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        guard hex.count == 6, hex.allSatisfy(\.isHexDigit), let value = UInt32(hex, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
                       green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255,
                       alpha: 1)
    }

    // MARK: - Confirmation

    /// Asks the user unless a confirmation was approved within the last 15 s.
    private func requireApproval(_ message: String, generation gen: Int) async throws {
        if let last = lastApprovalUptime,
           ProcessInfo.processInfo.systemUptime - last < Self.approvalWindow {
            return
        }
        try await askUser(message, generation: gen)
    }

    /// Asks the user; records the approval time or throws `.declined`. Throws `CancellationError`
    /// if the queue was cancelled while the question was up.
    private func askUser(_ message: String, generation gen: Int) async throws {
        let approved = await delegate?.executorNeedsConfirmation(message) ?? false
        guard gen == generation, !Task.isCancelled else { throw CancellationError() }
        guard approved else { throw ExecutorError.declined(message) }
        lastApprovalUptime = ProcessInfo.processInfo.systemUptime
    }

    private struct GuardedShortcut {
        let modifiers: Set<KeyModifier>
        let key: String
        let finderOnly: Bool
        /// "{app}" is replaced with the frontmost app's name.
        let prompt: String
    }

    private static let guardedShortcuts: [GuardedShortcut] = [
        GuardedShortcut(modifiers: [.command], key: "q", finderOnly: false, prompt: "Quit {app} (⌘Q)?"),
        GuardedShortcut(modifiers: [.command, .shift], key: "q", finderOnly: false, prompt: "Log out of your Mac (⇧⌘Q)?"),
        GuardedShortcut(modifiers: [.command, .option, .shift], key: "q", finderOnly: false,
                        prompt: "Log out of your Mac immediately (⌥⇧⌘Q)?"),
        GuardedShortcut(modifiers: [.control, .command], key: "q", finderOnly: false, prompt: "Lock the screen (⌃⌘Q)?"),
        GuardedShortcut(modifiers: [.command, .option], key: "escape", finderOnly: false,
                        prompt: "Open the Force Quit window (⌥⌘⎋)?"),
        GuardedShortcut(modifiers: [.command], key: "delete", finderOnly: true,
                        prompt: "Move the selected items to the Trash (⌘⌫)?"),
        GuardedShortcut(modifiers: [.command, .shift], key: "delete", finderOnly: true, prompt: "Empty the Trash (⇧⌘⌫)?"),
        GuardedShortcut(modifiers: [.command, .option, .shift], key: "delete", finderOnly: true,
                        prompt: "Empty the Trash without asking (⌥⇧⌘⌫)?"),
    ]

    /// The confirmation prompt for the first guarded shortcut in `combos`, if any.
    private static func guardedShortcutPrompt(for combos: [KeyCombo]) -> String? {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let inFinder = frontmost?.bundleIdentifier == "com.apple.finder"
        for combo in combos {
            let modifiers = Set(combo.modifiers)
            guard let shortcut = guardedShortcuts.first(where: {
                $0.key == combo.key && $0.modifiers == modifiers && (!$0.finderOnly || inFinder)
            }) else { continue }
            return shortcut.prompt.replacingOccurrences(of: "{app}", with: frontmost?.localizedName ?? "the app")
        }
        return nil
    }
}

private extension Action {
    /// Kind name for logs (never includes typed text or labels).
    var actuationKind: String {
        switch self {
        case .click: return "click"
        case .move: return "move"
        case .drag: return "drag"
        case .scroll: return "scroll"
        case .type: return "type"
        case .set: return "set"
        case .key: return "key"
        case .open: return "open"
        case .wait: return "wait"
        case .look: return "look"
        case .say: return "say"
        case .annotate: return "annotate"
        case .clearAnnotations: return "clear"
        case .confirm: return "confirm"
        case .done: return "done"
        }
    }
}

private extension Duration {
    var actuationMilliseconds: Double {
        let parts = components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }
}
