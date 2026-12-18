import Foundation
import GlideCore

/// Runs the model's commands on Linux, one at a time.
///
/// A click on a listed element goes through the app's own accessibility action when it has one, so it
/// lands on the control whatever the pointer is doing and wherever the toolkit says the control is (GTK 4
/// reports positions that ignore container padding). Everything else uses the pointer and the keyboard.
///
/// The queue follows the same rules as the macOS executor: a failed command that touches the UI, or a
/// declined confirmation, drops the rest of the batch until the agent loop reads the feedback (`BatchDrop`).
@MainActor
final class LinuxExecutor: ActionExecuting {
    weak var delegate: ActionExecutorDelegate?
    var isPaused = false {
        didSet { if !isPaused { resumePauseWaiters() } }
    }
    private(set) var openedAppPID: Int32?

    private let perception: LinuxPerception
    private var queue: [Action] = []
    private var worker: Task<Void, Never>?
    private var generation = 0
    private var feedback: [String] = []
    private var batchDrop = BatchDrop()
    private var drainWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    /// Input and accessibility calls block, so they run here, off the main actor.
    private let work = DispatchQueue(label: "app.glide.actuation")

    private static let maxFeedbackItems = 12

    init(perception: LinuxPerception) {
        self.perception = perception
    }

    // MARK: ActionExecuting

    func enqueue(_ action: Action) {
        guard !action.isControl else { return }
        if batchDrop.isDropping {
            batchDrop.drop(action)
            return
        }
        queue.append(action)
        if worker == nil {
            let generation = generation
            worker = Task { [weak self] in await self?.runQueue(generation: generation) }
        }
    }

    func drain() async {
        guard worker != nil || !queue.isEmpty else { return }
        let id = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            drainWaiters[id] = continuation
        }
    }

    func cancelAll() {
        generation &+= 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        batchDrop = BatchDrop()
        openedAppPID = nil
        resumePauseWaiters()
        resumeDrainWaiters()
    }

    func takeFeedback() -> [String] {
        var items = feedback
        if let note = batchDrop.takeNote() { items.append(note) }
        feedback.removeAll()
        openedAppPID = nil
        return items
    }

    // MARK: Queue

    private func runQueue(generation gen: Int) async {
        while gen == generation, !Task.isCancelled {
            if isPaused {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    pauseWaiters.append(continuation)
                }
                continue
            }
            guard !queue.isEmpty else { break }
            await perform(queue.removeFirst(), generation: gen)
        }
        guard gen == generation else { return }
        worker = nil
        resumeDrainWaiters()
    }

    private func resumeDrainWaiters() {
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters.values { waiter.resume() }
    }

    private func resumePauseWaiters() {
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func addFeedback(_ text: String) {
        feedback.append(text)
        if feedback.count > Self.maxFeedbackItems { feedback.removeFirst(feedback.count - Self.maxFeedbackItems) }
    }

    // MARK: Performing

    private enum ExecutorError: Error {
        case failed(String)
        case declined(String)
    }

    private func perform(_ action: Action, generation gen: Int) async {
        do {
            try await execute(action)
        } catch ExecutorError.failed(let message) {
            guard gen == generation else { return }
            addFeedback(message)
            if BatchDrop.failureDropsRest(action) {
                batchDrop.start(.failed(action.shortDescription), dropping: queue)
                queue.removeAll()
            }
            delegate?.executorDidFail(action, error: message)
        } catch ExecutorError.declined(let message) {
            guard gen == generation else { return }
            addFeedback("User declined: \(message)")
            batchDrop.start(.declined, dropping: queue)
            queue.removeAll()
        } catch {}
    }

    /// Runs blocking work off the main actor.
    private func offMain<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            work.async { continuation.resume(returning: body()) }
        }
    }

    private func execute(_ action: Action) async throws {
        if action.touchesUI { delegate?.executorWillPerform(action, description: describe(action)) }
        switch action {
        case let .click(target, button, count, modifiers):
            try await click(target, button: button, count: count, modifiers: modifiers)
        case let .move(target):
            let point = try resolve(target).point
            guard await offMain({ Hyprland.moveCursor(to: point) }) else { throw ExecutorError.failed("the pointer couldn't be moved") }
        case let .drag(from, to):
            let start = try resolve(from).point, end = try resolve(to).point
            try await focusObservedWindow()
            if let error = await offMain({ Input.drag(from: start, to: end) }) { throw ExecutorError.failed("couldn't drag: \(error)") }
        case let .scroll(target, dx, dy):
            let point = try target.map { try resolve($0).point }
            try await focusObservedWindow()
            if let error = await offMain({ Input.scroll(at: point, dx: dx, dy: dy) }) {
                throw ExecutorError.failed("couldn't scroll: \(error); use `key pagedown` or `key pageup` instead")
            }
        case let .type(text):
            try await focusObservedWindow()
            if let error = await offMain({ Input.type(text) }) { throw ExecutorError.failed("couldn't type: \(error)") }
        case let .set(target, text):
            try await set(target, to: text)
        case let .key(combos):
            try await focusObservedWindow()
            for combo in combos {
                if let error = await offMain({ Input.press(combo) }) {
                    throw ExecutorError.failed("couldn't press \(combo.displayName): \(error)")
                }
            }
        case let .open(what):
            let result = await offMain { AppOpener.open(what) }
            if let error = result.error { throw ExecutorError.failed(error) }
            openedAppPID = result.pid
        case let .wait(milliseconds):
            try? await Task.sleep(for: .milliseconds(min(max(0, milliseconds), 10_000)))
        case let .say(text):
            delegate?.executorDidSay(text)
        case .annotate, .clearAnnotations:
            // There is no overlay on Linux yet; the drawing is skipped and the model is told.
            addFeedback("drawings aren't shown on Linux yet; describe the place with `say` instead")
        case let .confirm(question):
            guard await delegate?.executorNeedsConfirmation(question) ?? false else { throw ExecutorError.declined(question) }
        case .look, .done:
            break
        }
    }

    /// What the user is shown for an action. Text bound for a password field is left out.
    private func describe(_ action: Action) -> String {
        if case let .set(.element(id), _) = action, let element = perception.lastElements[id], element.info.isSecure {
            return "Fill in \(phrase(element))"
        }
        return action.shortDescription
    }

    // MARK: Targets

    private struct Resolved {
        var point: CGPoint
        var element: PerceivedElement?
    }

    private func resolve(_ target: Target) throws -> Resolved {
        switch target {
        case let .point(canvasPoint):
            guard let canvas = perception.lastCanvas else { throw ExecutorError.failed("there is no screen to point at yet") }
            return Resolved(point: canvas.toScreen(canvasPoint))
        case let .element(id):
            guard let element = perception.lastElements[id] else {
                throw ExecutorError.failed("#\(id) is not on the screen any more; `look` for the current elements")
            }
            return Resolved(point: element.info.frame.center, element: element)
        }
    }

    private func phrase(_ element: PerceivedElement) -> String {
        let name = ObservationFormatter.roleName(element.info.role, subrole: element.info.subrole)
        return element.info.label.isEmpty ? "the \(name)" : "the \(name) “\(element.info.label)”"
    }

    /// Typing and keys go to the window the model was shown, so it is brought to the front first.
    private func focusObservedWindow() async throws {
        guard let window = perception.lastWindow else {
            if let wanted = perception.windowClassOverride { throw ExecutorError.failed("there is no “\(wanted)” window") }
            return
        }
        let focused = await offMain { () -> Bool in
            if Hyprland.activeWindow()?.address == window.address { return true }
            guard Hyprland.focus(window) else { return false }
            Thread.sleep(forTimeInterval: 0.12)
            return true
        }
        guard focused else { throw ExecutorError.failed("the window “\(window.title)” is gone") }
    }

    private func click(_ target: Target, button: MouseButton, count: Int, modifiers: [KeyModifier]) async throws {
        let resolved = try resolve(target)
        if let element = resolved.element {
            guard element.info.enabled else { throw ExecutorError.failed("\(phrase(element)) is disabled") }
            // A plain click is the control's own action; it needs no pointer and no exact position.
            if button == .left, count == 1, modifiers.isEmpty {
                // A text field's action is "activate" (what Return does), not a click: focus it instead.
                let isField = element.info.isTextInput || element.info.isSecure
                let inMenu = element.info.layer == .menu
                let done = await offMain { () -> Bool in
                    if isField { return element.node.focus() }
                    if element.node.pressSelfOrDescendant() { return true }
                    // A row with no click of its own is chosen through its list; in a dropdown the list then
                    // takes it, as Return would.
                    guard AtspiRoles.structure.contains(element.info.role), element.node.selectInParent() else { return false }
                    if inMenu { _ = element.node.activateEnclosingList() }
                    return true
                }
                if done {
                    if isField { try await focusObservedWindow() }
                    return
                }
            }
        }
        try await focusObservedWindow()
        let point = resolved.point
        if let error = await offMain({ Input.click(at: point, button: button, count: count, modifiers: modifiers) }) {
            throw ExecutorError.failed("couldn't click: \(error)")
        }
    }

    private func set(_ target: Target, to text: String) async throws {
        let resolved = try resolve(target)
        if let element = resolved.element {
            guard element.info.enabled else { throw ExecutorError.failed("\(phrase(element)) is disabled") }
            if element.info.isSecure {
                // A password is typed only when the user says so for this field.
                let question = "Type into \(phrase(element))?"
                guard await delegate?.executorNeedsConfirmation(question) ?? false else { throw ExecutorError.declined(question) }
            }
            if await offMain({ element.node.setText(text) }) { return }
            // Not editable through accessibility: focus it, select what it holds and type over it.
            guard await offMain({ element.node.focus() }) else {
                throw ExecutorError.failed("\(phrase(element)) can't be focused; click it and `type` instead")
            }
        } else {
            try await click(target, button: .left, count: 1, modifiers: [])
        }
        try await focusObservedWindow()
        let error = await offMain { Input.press(KeyCombo(modifiers: [.control], key: "a")) ?? Input.type(text) }
        if let error { throw ExecutorError.failed("couldn't type: \(error)") }
    }
}
