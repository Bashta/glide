import AppKit
import Combine
import SwiftUI
import FreefallCore

/// The floating command bar: a non-activating panel that takes typing without making
/// Freefall the active app, so the user's frontmost app stays frontmost. Also the agent
/// loop's `AgentUI`.
@MainActor
final class CommandPanelController: PanelPresenting {
    weak var delegate: PanelDelegate?

    private let model: CommandPanelModel
    private let meter = CommandPanelVoiceMeter()
    private let panel: CommandPanelWindow
    private var subscriptions: Set<AnyCancellable> = []

    /// Content height reported by SwiftUI; the panel's top edge stays put as it changes.
    private var contentHeight: CGFloat = CommandPanelView.rowHeight
    private var resizeScheduled = false
    /// Top-left (Cocoa) of the panel after the user dragged it; reused for this session.
    private var draggedTopLeft: NSPoint?
    private var lastAppliedFrame: NSRect = .zero
    private var isApplyingFrame = false

    private var confirmContinuation: CheckedContinuation<Bool, Never>?
    private var confirmToken: UUID?
    private var wasKeyBeforeConfirm = false
    private var confirmShownUptime: TimeInterval = 0
    private var lastEscapeUptime: TimeInterval = 0
    /// Ends the click-through that lets the agent's clicks reach the app under the panel.
    private var clickThroughTask: Task<Void, Never>?

    private static let topInset: CGFloat = 10
    private static let doubleEscapeInterval: TimeInterval = 1
    /// A Return this soon after the confirm card appears was already on its way: it doesn't approve.
    private static let confirmReturnDelay: TimeInterval = 0.4
    /// How long the panel stays click-through after the agent's pointer arrives under it.
    private static let clickThroughSlack: TimeInterval = 0.6

    init(settings: AppSettings) {
        model = CommandPanelModel(modelID: settings.model)
        panel = CommandPanelWindow(
            contentRect: NSRect(x: 0, y: 0, width: CommandPanelView.width, height: CommandPanelView.rowHeight),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: true)
        configurePanel()
        wireModel()

        settings.$model
            .removeDuplicates()
            .sink { [weak self] id in self?.model.modelID = id }
            .store(in: &subscriptions)

        // The model menu lists the providers that are usable: rebuild it when the model, a key or a
        // base URL changes. @Published fires before the value is stored, so read it on the next tick.
        model.modelSections = settings.modelMenuSections(keys: APIKeyStore.shared)
        Publishers.MergeMany(
            settings.$model.map { _ in () }.eraseToAnyPublisher(),
            settings.$providerBaseURLs.map { _ in () }.eraseToAnyPublisher(),
            APIKeyStore.shared.$revision.map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self, weak settings] in
            guard let self, let settings else { return }
            let sections = settings.modelMenuSections(keys: APIKeyStore.shared)
            if self.model.modelSections != sections { self.model.modelSections = sections }
        }
        .store(in: &subscriptions)

        NotificationCenter.default.publisher(for: NSWindow.didMoveNotification, object: panel)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.panelDidMove() }
            }
            .store(in: &subscriptions)

        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.publisher(for: name, object: panel)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.model.panelIsKey != self.panel.isKeyWindow else { return }
                        self.model.panelIsKey = self.panel.isKeyWindow
                    }
                }
                .store(in: &subscriptions)
        }

        NotificationCenter.default.publisher(for: UIAgentPointer.willMoveNotification)
            .sink { [weak self] note in
                guard let move = UIAgentPointer.move(from: note) else { return }
                MainActor.assumeIsolated { self?.agentPointerWillMove(to: move.point, duration: move.duration) }
            }
            .store(in: &subscriptions)

        UIActivation.startTracking()
    }

    private func configurePanel() {
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.worksWhenModal = true
        panel.appearance = NSAppearance(named: .darkAqua)

        let host = CommandPanelHostingView(rootView: CommandPanelView(model: model, meter: meter))
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = NSRect(x: 0, y: 0, width: CommandPanelView.width, height: CommandPanelView.rowHeight)
        panel.contentView = host

        panel.onEscape = { [weak self] in self?.handleEscape() }
        panel.onReturn = { [weak self] in self?.handleReturn() }
    }

    private func wireModel() {
        model.onReturn = { [weak self] in self?.handleReturn() }
        model.onEscape = { [weak self] in self?.handleEscape() }
        model.onStop = { [weak self] in self?.delegate?.panelRequestedStop() }
        model.onToggleVoice = { [weak self] in self?.delegate?.panelToggledVoice() }
        model.onNewConversation = { [weak self] in self?.delegate?.panelRequestedNewConversation() }
        model.onSettings = { [weak self] in self?.delegate?.panelRequestedSettings() }
        model.onRetry = { [weak self] in
            guard let self, let instruction = self.model.retryInstruction else { return }
            self.delegate?.panelSubmitted(instruction)
            self.resignKeyFocus()
        }
        model.onSelectModel = { [weak self] id in
            self?.model.modelID = id
            self?.delegate?.panelSelectedModel(id)
        }
        model.onConfirm = { [weak self] approved in self?.resolveConfirmation(approved) }
        model.onContentHeightChange = { [weak self] height in self?.contentHeightChanged(height) }
    }

    // MARK: - PanelPresenting

    var isVisible: Bool { panel.isVisible }

    func show() {
        guard !panel.isVisible else { return }
        applyFrame(initialFrame())
        let fade = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = fade ? 0 : 1
        panel.orderFrontRegardless()
        if fade {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
    }

    func hide() {
        resolveConfirmation(false, restoreFocus: false)
        guard panel.isVisible else { return }
        panel.orderOut(nil)
    }

    /// Hides the panel if it has keyboard focus; otherwise shows it (if needed) and focuses it.
    func toggle() {
        if panel.isVisible && panel.isKeyWindow { hide() } else { focusInput() }
    }

    func focusInput() {
        show()
        // makeKeyAndOrderFront on a non-activating panel takes keyboard focus without activating Freefall.
        panel.makeKeyAndOrderFront(nil)
        // The SwiftUI text field is created on first layout; force it, and retry once if still absent.
        panel.contentView?.layoutSubtreeIfNeeded()
        if !focusField() {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { _ = self?.focusField() }
            }
        }
    }

    /// Puts the caret at the end of the text field. Returns false if the field doesn't exist yet.
    @discardableResult
    private func focusField() -> Bool {
        guard let field = model.textField, panel.isVisible else { return false }
        if panel.firstResponder !== field.currentEditor() {
            panel.makeFirstResponder(field)
        }
        if let editor = field.currentEditor() {
            editor.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
        }
        return true
    }

    /// Gives keyboard focus back to the frontmost app without hiding the panel, before the agent
    /// acts there: synthetic keystrokes go to whichever window is key. Also hands activation back
    /// if Freefall itself is active (after Settings, onboarding or launch).
    func resignKeyFocus() {
        if panel.isKeyWindow, panel.isVisible {
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
        UIActivation.yieldToPreviousApp()
    }

    func setListening(_ listening: Bool) {
        if model.isListening != listening { model.isListening = listening }
        if !listening { meter.reset() }
    }

    func setVoiceLevel(_ level: Float) {
        guard model.isListening else { return }
        meter.update(level)
    }

    func setLiveTranscript(_ text: String?) {
        let value = text.flatMap { $0.isEmpty ? nil : $0 }
        if model.liveTranscript != value { model.liveTranscript = value }
    }

    func setModel(_ modelID: String) {
        if model.modelID != modelID { model.modelID = modelID }
    }

    func setSetupHint(_ text: String?) {
        let value = text.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        if model.setupHint != value { model.setupHint = value }
    }

    // MARK: - AgentUI

    func agentPhaseChanged(_ phase: AgentPhase) {
        if case .error = phase, model.phase != phase {
            // The agent reports the error message just before switching to `.error`: that message ended the task.
            model.taskErrorID = model.messages.last.flatMap { $0.role == .error ? $0.id : nil }
        }
        if model.phase != phase { model.phase = phase }
        if !phase.isBusy && model.activity != nil { model.activity = nil }
    }

    func agentActivity(_ text: String?) {
        if model.activity != text { model.activity = text }
    }

    func agentSaid(_ text: String) {
        model.append(.agent, text)
    }

    func agentError(_ text: String) {
        model.append(.error, text)
    }

    func agentConfirm(_ question: String) async -> Bool {
        // A newer confirmation supersedes (declines) any pending one and inherits its focus state.
        let wasKey = confirmContinuation != nil ? wasKeyBeforeConfirm : (panel.isVisible && panel.isKeyWindow)
        resolveConfirmation(false, restoreFocus: false)
        let token = UUID()
        confirmToken = token
        wasKeyBeforeConfirm = wasKey
        confirmShownUptime = ProcessInfo.processInfo.systemUptime
        model.confirmation = question
        // Never grab the keyboard to ask: keys the user meant for another app (a Return included)
        // would land on the card. It is answered with a click, or Return / Escape once the user
        // has focused the panel themselves.
        if wasKey { focusInput() } else { show() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                confirmContinuation = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.confirmToken == token else { return }
                self.resolveConfirmation(false)
            }
        }
    }

    func agentMetrics(_ metrics: TurnMetrics) {
        model.metrics = metrics
    }

    func agentTaskStarted(_ instruction: String) {
        model.resetConversation(instruction: instruction)
        model.activity = nil
        model.metrics = nil
        // Typed or spoken, the task acts in the user's app: the keyboard must not stay in the panel.
        resignKeyFocus()
    }

    // MARK: - Keys

    private func handleReturn() {
        let text = model.input.trimmingCharacters(in: .whitespacesAndNewlines)
        if confirmContinuation != nil {
            guard text.isEmpty else {
                // Typed words answer the card as a steer, never as a yes: decline it, then send them.
                model.input = ""
                resolveConfirmation(false, restoreFocus: false)
                delegate?.panelSubmitted(text)
                resignKeyFocus()
                return
            }
            // Only an empty field approves (whitespace is just cleared), and not with a Return
            // that was already on its way when the card appeared.
            guard model.input.isEmpty else {
                model.input = ""
                return
            }
            guard ProcessInfo.processInfo.systemUptime - confirmShownUptime >= Self.confirmReturnDelay else { return }
            resolveConfirmation(true)
            return
        }
        guard !text.isEmpty else { return }
        model.input = ""
        delegate?.panelSubmitted(text)
        // The agent acts in the user's app next (a steer included): hand the keyboard back.
        resignKeyFocus()
    }

    /// Escape declines a pending confirmation, otherwise clears the field; two presses within
    /// 1 s stop a busy agent; on an empty field with nothing running it hides the panel.
    private func handleEscape() {
        if confirmContinuation != nil {
            resolveConfirmation(false)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let isDouble = now - lastEscapeUptime < Self.doubleEscapeInterval
        lastEscapeUptime = now
        if isDouble && model.phase.isBusy {
            lastEscapeUptime = 0
            delegate?.panelRequestedStop()
            return
        }
        if !model.input.isEmpty {
            model.input = ""
        } else if !model.phase.isBusy {
            hide()
        }
    }

    /// Resumes the pending `agentConfirm`. With `restoreFocus`, hands the keyboard back to the
    /// frontmost app after an approval (the agent acts there next), or after a decline if the
    /// panel only became key to answer.
    private func resolveConfirmation(_ approved: Bool, restoreFocus: Bool = true) {
        guard let continuation = confirmContinuation else { return }
        confirmContinuation = nil
        confirmToken = nil
        model.confirmation = nil
        continuation.resume(returning: approved)
        if restoreFocus && (approved || !wasKeyBeforeConfirm) { resignKeyFocus() }
    }

    // MARK: - Agent pointer

    /// The agent's pointer is heading for `point` (Quartz). Screenshots and the element list leave
    /// the panel out, so a target under it is fair game: let clicks fall through to the app below
    /// until shortly after the pointer gets there.
    private func agentPointerWillMove(to point: CGPoint, duration: TimeInterval) {
        guard panel.isVisible,
              ScreenGeometry.quartzRect(fromCocoa: panel.frame).insetBy(dx: -4, dy: -4).contains(point) else { return }
        panel.ignoresMouseEvents = true
        clickThroughTask?.cancel()
        let hold = max(0, duration) + Self.clickThroughSlack
        clickThroughTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(hold)) } catch { return }
            guard let self else { return }
            self.clickThroughTask = nil
            self.panel.ignoresMouseEvents = false
        }
    }

    /// Debug (`--panel-snapshot`): renders the panel's content to a PNG and describes its geometry.
    func debugSnapshot(to url: URL) -> String {
        guard let view = panel.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "no content view" }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        return "window \(panel.frame) contentHeight \(contentHeight) view \(view.bounds)"
    }

    // MARK: - Geometry

    private func contentHeightChanged(_ height: CGFloat) {
        let rounded = max(CommandPanelView.rowHeight, ceil(height))
        guard abs(rounded - contentHeight) > 0.5 else { return }
        contentHeight = rounded
        // Resize after the current SwiftUI layout pass rather than inside it.
        guard !resizeScheduled else { return }
        resizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.resizeScheduled = false
                self.resizeKeepingTop()
            }
        }
    }

    private func resizeKeepingTop() {
        let frame = panel.frame
        guard abs(frame.height - contentHeight) > 0.5 else { return }
        applyFrame(NSRect(x: frame.minX, y: frame.maxY - contentHeight, width: CommandPanelView.width, height: contentHeight))
    }

    /// The dragged position if it is still on a screen, else top center of the screen with the mouse.
    private func initialFrame() -> NSRect {
        let size = NSSize(width: CommandPanelView.width, height: contentHeight)
        if let topLeft = draggedTopLeft,
           NSScreen.screens.contains(where: { $0.frame.contains(NSPoint(x: topLeft.x + 40, y: topLeft.y - 10)) }) {
            return NSRect(x: topLeft.x, y: topLeft.y - size.height, width: size.width, height: size.height)
        }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return NSRect(origin: .zero, size: size) }
        let top = visible.maxY - Self.topInset
        return NSRect(x: (visible.midX - size.width / 2).rounded(), y: top - size.height, width: size.width, height: size.height)
    }

    private func applyFrame(_ frame: NSRect) {
        lastAppliedFrame = frame
        isApplyingFrame = true
        panel.setFrame(frame, display: true)
        isApplyingFrame = false
        panel.invalidateShadow()
    }

    /// Remembers user drags (ignoring our own `setFrame` calls, whether reported now or later).
    private func panelDidMove() {
        let frame = panel.frame
        guard panel.isVisible, !isApplyingFrame, frame.origin != lastAppliedFrame.origin else { return }
        lastAppliedFrame = frame
        draggedTopLeft = NSPoint(x: frame.minX, y: frame.maxY)
    }
}

/// Buttons (Stop, Continue, Cancel…) act on the first click even while the panel isn't key,
/// which is most of the time while the agent works.
private final class CommandPanelHostingView: NSHostingView<CommandPanelView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Borderless, non-activating, key-capable panel.
private final class CommandPanelWindow: NSPanel {
    var onEscape: (() -> Void)?
    var onReturn: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// The agent's own keystrokes and clicks never reach the panel (they could otherwise type an
    /// instruction into it, submit it as a steer, stop the task or answer a confirmation).
    override func sendEvent(_ event: NSEvent) {
        if UISyntheticInputFilter.isSynthetic(event) { return }
        super.sendEvent(event)
    }

    /// Escape when the text field isn't first responder (NSPanel would otherwise close).
    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        // Return / keypad Enter when the text field isn't first responder.
        if event.keyCode == 36 || event.keyCode == 76 {
            onReturn?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if UISyntheticInputFilter.isSynthetic(event) { return true }
        if super.performKeyEquivalent(with: event) { return true }
        return UIEditingShortcuts.perform(event)
    }
}
