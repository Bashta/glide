import AppKit
import Combine
import FreefallCore
import os

/// Wires the components together. Owns every long-lived object.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let log = Logger(subsystem: "app.freefall", category: "app")
    private let settings = AppSettings.shared

    private var permissions: PermissionsManager!
    private var perception: PerceptionEngine!
    private var overlay: OverlayController!
    private var executor: ActionExecutor!
    private var panel: CommandPanelController!
    private var speaker: ReplySpeaker!
    private var uiFanout: AgentUIFanout!
    private var session: ClaudeSession!
    private var agent: AgentController!
    private var speech: SpeechListener!
    private var activity: UserActivityMonitor!
    private var hotKey: GlobalHotKey?
    private var statusItem: StatusItemController!
    private var settingsWindow: SettingsWindowController!
    private var onboarding: OnboardingWindowController?

    private var cancellables = Set<AnyCancellable>()
    private var annotationFadeTask: Task<Void, Never>?

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = CommandLine.arguments

        if arguments.contains("--bench") {
            Task { [settings] in
                let code = await LatencyBench.run(arguments: arguments, settings: settings)
                exit(code)
            }
            return
        }

        permissions = PermissionsManager()
        perception = PerceptionEngine(settings: settings)
        overlay = OverlayController()
        executor = ActionExecutor(resolver: perception, overlay: overlay, settings: settings)
        panel = CommandPanelController(settings: settings)
        speaker = ReplySpeaker(settings: settings)
        speech = SpeechListener(settings: settings)
        uiFanout = AgentUIFanout(panel: panel, speaker: speaker, speech: speech)

        let settings = self.settings
        session = ClaudeSession(configProvider: { ClaudeCLI.makeLaunchConfig(settings: settings.agentSettings) })
        agent = AgentController(session: session, perception: perception, executor: executor, ui: uiFanout,
                                settings: { settings.agentSettings })

        perception.start()

        if arguments.contains("--dump-screen") {
            dumpScreenAndExit()
            return
        }
        if let i = arguments.firstIndex(of: "--dry-run") {
            let task = i + 1 < arguments.count ? arguments[i + 1] : "What's on my screen?"
            Task { [settings, perception] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let perception else { exit(1) }
                exit(await DryRun.run(task: task, settings: settings, perception: perception))
            }
            return
        }

        panel.delegate = self
        panel.setModel(settings.model)

        agent.onPhaseChange = { [weak self] phase in self?.agentPhaseChanged(phase) }
        uiFanout.onTaskStarted = { [weak self] in self?.taskStarted() }

        wireSpeech()
        wireActivityMonitor()
        registerHotKey()
        observeSettings()

        statusItem = StatusItemController(
            hotKeyName: settings.hotKey.displayName,
            onShowPanel: { [weak self] in self?.showPanel() },
            onNewConversation: { [weak self] in self?.newConversation() },
            onSettings: { [weak self] in self?.settingsWindow.show() },
            onSetup: { [weak self] in self?.showOnboarding() },
            onQuit: { NSApp.terminate(nil) }
        )

        settingsWindow = SettingsWindowController(
            settings: settings,
            claudeStatus: { await ClaudeCLI.status(override: settings.claudePath) },
            permissions: permissions
        )

        let needsSetup = !settings.hasCompletedOnboarding
            || PermissionKind.allCases.contains { $0.isRequired && permissions.state($0) != .granted }
        if needsSetup {
            showOnboarding()
        } else {
            showPanel()
        }

        Task { await refreshClaudeStatus() }

        // Spawn the Claude Code process now so the first instruction doesn't pay its startup cost.
        // This sends nothing to the model and uses no tokens.
        agent.prewarm()
    }

    func applicationWillTerminate(_ notification: Notification) {
        speech?.stop()
        speaker?.stop()
        activity?.stop()
        perception?.stop()
        session?.shutdown()
        hotKey?.unregister()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return true
    }

    // MARK: Panel

    private func showPanel() {
        panel.focusInput()
        agent.prewarm()
    }

    private func togglePanel() {
        if panel.isVisible {
            panel.hide()
        } else {
            showPanel()
        }
    }

    private func newConversation() {
        agent.newConversation()
        overlay.clearAnnotations()
        overlay.hideAgentCursor()
        panel.setLiveTranscript(nil)
    }

    private func showOnboarding() {
        let controller = OnboardingWindowController(
            settings: settings,
            claudeStatus: { [settings] in await ClaudeCLI.status(override: settings.claudePath) },
            permissions: permissions,
            hotKeyName: settings.hotKey.displayName
        )
        controller.onFinish = { [weak self] in
            guard let self else { return }
            self.onboarding = nil
            // Screen Recording may have just been granted: restart capture.
            self.perception.stop()
            self.perception.start()
            Task { await self.refreshClaudeStatus() }
            self.showPanel()
        }
        onboarding = controller
        controller.show()
    }

    private func refreshClaudeStatus() async {
        let status = await ClaudeCLI.status(override: settings.claudePath)
        if !status.isInstalled {
            panel.setSetupHint("Claude Code isn't installed. Install it from claude.com/claude-code, then run claude in Terminal once to sign in.")
        } else if !status.loggedIn {
            panel.setSetupHint("Claude Code isn't signed in. Run claude in Terminal once and sign in there.")
        } else {
            panel.setSetupHint(nil)
        }
    }

    // MARK: Agent state

    private func agentPhaseChanged(_ phase: AgentPhase) {
        activity.agentActive = phase.isBusy
        overlay.setWorking(phase.isBusy && phase != .paused)
        switch phase {
        case .idle:
            overlay.hideAgentCursor()
            scheduleAnnotationFadeIfNeeded()
        case .error:
            overlay.hideAgentCursor()
            Task { await refreshClaudeStatus() }
        default:
            annotationFadeTask?.cancel()
        }
    }

    private func taskStarted() {
        annotationFadeTask?.cancel()
        overlay.clearAnnotations()
    }

    /// With "keep drawings" off, drawings fade a few seconds after the task ends.
    private func scheduleAnnotationFadeIfNeeded() {
        annotationFadeTask?.cancel()
        guard !settings.keepAnnotations else { return }
        annotationFadeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            self?.overlay.clearAnnotations()
        }
    }

    // MARK: Voice

    private func wireSpeech() {
        speech.onPartial = { [weak self] text in
            self?.panel.setLiveTranscript(text.isEmpty ? nil : text)
        }
        speech.onUtterance = { [weak self] text in
            guard let self else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            self.panel.setLiveTranscript(nil)
            self.agent.submit(trimmed, source: .voice)
        }
        speech.onLevel = { [weak self] level in self?.panel.setVoiceLevel(level) }
        speech.onError = { [weak self] message in
            guard let self else { return }
            self.panel.setListening(false)
            self.panel.agentError(message)
        }
    }

    private func toggleVoice() {
        if speech.isListening {
            speech.stop()
            panel.setListening(false)
            panel.setLiveTranscript(nil)
        } else {
            speaker.stop()
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.speech.start()
                    self.panel.setListening(true)
                    self.agent.prewarm()
                } catch {
                    self.panel.setListening(false)
                    self.panel.agentError(error.localizedDescription)
                }
            }
        }
    }

    // MARK: User activity

    private func wireActivityMonitor() {
        activity = UserActivityMonitor()
        activity.onUserTakeover = { [weak self] in
            guard let self, self.settings.pauseOnUserInput else { return }
            self.agent.userTookOver()
        }
        activity.onUserIdle = { [weak self] in
            guard let self, self.agent.phase == .paused else { return }
            self.agent.userResumed()
        }
        activity.onDoubleEscape = { [weak self] in
            guard let self, self.agent.phase.isBusy else { return }
            self.agent.stop()
        }
        activity.start()
    }

    // MARK: Hotkey & settings

    private func registerHotKey() {
        hotKey?.unregister()
        hotKey = GlobalHotKey(preset: settings.hotKey) { [weak self] in self?.togglePanel() }
        if hotKey == nil {
            log.error("Could not register global shortcut \(self.settings.hotKey.displayName, privacy: .public)")
            panel.agentError("The shortcut \(settings.hotKey.displayName) is used by another app. Pick another one in Settings.")
        }
    }

    private func observeSettings() {
        // Anything that changes how the Claude process is launched restarts it (between tasks).
        Publishers.MergeMany(
            settings.$model.map { _ in () }.eraseToAnyPublisher(),
            settings.$effort.map { _ in () }.eraseToAnyPublisher(),
            settings.$customInstructions.map { _ in () }.eraseToAnyPublisher(),
            settings.$claudePath.map { _ in () }.eraseToAnyPublisher()
        )
        .dropFirst(4)
        .debounce(for: .milliseconds(600), scheduler: RunLoop.main)
        .sink { [weak self] in
            guard let self else { return }
            self.panel.setModel(self.settings.model)
            self.agent.settingsChanged()
            Task { await self.refreshClaudeStatus() }
        }
        .store(in: &cancellables)

        settings.$hotKey
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] preset in
                guard let self else { return }
                // @Published fires before the stored value changes; register on the next tick.
                DispatchQueue.main.async {
                    self.registerHotKey()
                    self.statusItem?.updateHotKeyName(preset.displayName)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: Debug

    /// `Freefall --dump-screen`: print what the model would see for the frontmost app, then quit.
    private func dumpScreenAndExit() {
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            let text = await perception.debugDump()
            FileHandle.standardOutput.write(Data((text + "\n").utf8))
            exit(0)
        }
    }
}

// MARK: - PanelDelegate

extension AppDelegate: PanelDelegate {
    func panelSubmitted(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        agent.submit(trimmed, source: .typed)
    }

    func panelRequestedStop() {
        agent.stop()
    }

    func panelToggledVoice() {
        toggleVoice()
    }

    func panelRequestedNewConversation() {
        newConversation()
    }

    func panelRequestedSettings() {
        settingsWindow.show()
    }

    func panelSelectedModel(_ modelID: String) {
        settings.model = modelID
        panel.setModel(modelID)
    }
}

// MARK: - AgentUI fan-out

/// Forwards the agent's UI calls to the panel, speaks replies when enabled, and lets the
/// app react to new tasks.
@MainActor
final class AgentUIFanout: AgentUI {
    private let panel: CommandPanelController
    private let speaker: ReplySpeaker
    private let speech: SpeechListener
    var onTaskStarted: (() -> Void)?

    init(panel: CommandPanelController, speaker: ReplySpeaker, speech: SpeechListener) {
        self.panel = panel
        self.speaker = speaker
        self.speech = speech
    }

    func agentPhaseChanged(_ phase: AgentPhase) { panel.agentPhaseChanged(phase) }
    func agentActivity(_ text: String?) { panel.agentActivity(text) }

    func agentSaid(_ text: String) {
        panel.agentSaid(text)
        // Don't talk over the microphone: the recognizer would transcribe our own voice.
        if !speech.isListening { speaker.speak(text) }
    }

    func agentError(_ text: String) { panel.agentError(text) }
    func agentConfirm(_ question: String) async -> Bool { await panel.agentConfirm(question) }
    func agentMetrics(_ metrics: TurnMetrics) { panel.agentMetrics(metrics) }

    func agentTaskStarted(_ instruction: String) {
        speaker.stop()
        onTaskStarted?()
        panel.agentTaskStarted(instruction)
    }
}
