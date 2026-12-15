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
    private var lastEscapeUptime: TimeInterval = 0

    private static let topInset: CGFloat = 10
    private static let doubleEscapeInterval: TimeInterval = 1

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

        NotificationCenter.default.publisher(for: NSWindow.didMoveNotification, object: panel)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.panelDidMove() }
            }
            .store(in: &subscriptions)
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

        let host = NSHostingView(rootView: CommandPanelView(model: model, meter: meter))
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
        resolveConfirmation(false)
        guard panel.isVisible else { return }
        panel.orderOut(nil)
    }

    func toggle() {
        if panel.isVisible { hide() } else { focusInput() }
    }

    func focusInput() {
        show()
        // makeKeyAndOrderFront on a non-activating panel takes keyboard focus without activating Freefall.
        panel.makeKeyAndOrderFront(nil)
        guard let field = model.textField else { return }
        if panel.firstResponder !== field.currentEditor() {
            panel.makeFirstResponder(field)
        }
        if let editor = field.currentEditor() {
            editor.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
        }
    }

    /// Gives keyboard focus back to the frontmost app without hiding the panel (e.g. before the
    /// agent types into another app). No-op if the panel isn't key.
    func resignKeyFocus() {
        guard panel.isKeyWindow, panel.isVisible else { return }
        panel.orderOut(nil)
        panel.orderFrontRegardless()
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
        model.phase = phase
        if !phase.isBusy { model.activity = nil }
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
        // A newer confirmation supersedes (declines) any pending one.
        resolveConfirmation(false)
        let token = UUID()
        confirmToken = token
        wasKeyBeforeConfirm = panel.isVisible && panel.isKeyWindow
        model.confirmation = question
        focusInput()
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
    }

    // MARK: - Keys

    private func handleReturn() {
        if confirmContinuation != nil {
            resolveConfirmation(true)
            return
        }
        let text = model.input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        model.input = ""
        delegate?.panelSubmitted(text)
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

    private func resolveConfirmation(_ approved: Bool) {
        guard let continuation = confirmContinuation else { return }
        confirmContinuation = nil
        confirmToken = nil
        model.confirmation = nil
        continuation.resume(returning: approved)
        if !wasKeyBeforeConfirm { resignKeyFocus() }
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

/// Borderless, non-activating, key-capable panel.
private final class CommandPanelWindow: NSPanel {
    var onEscape: (() -> Void)?
    var onReturn: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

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
        if super.performKeyEquivalent(with: event) { return true }
        return UIEditingShortcuts.perform(event)
    }
}
