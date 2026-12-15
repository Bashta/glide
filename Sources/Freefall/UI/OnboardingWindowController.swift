import AppKit
import SwiftUI
import FreefallCore

/// First-run window: the AI model (Claude Code or an API provider) plus the permissions Freefall needs, with live state.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    /// Called after the user presses Start or Continue anyway (the window is already closed).
    var onFinish: (() -> Void)?

    private let settings: AppSettings
    private let window: UIEditableWindow
    private let permissionMonitor: UIPermissionMonitor
    private let claudeStatus: UIClaudeStatusModel

    init(settings: AppSettings, claudeStatus: @escaping () async -> ClaudeStatus,
         permissions: PermissionsProviding, hotKeyName: String) {
        self.settings = settings
        permissionMonitor = UIPermissionMonitor(permissions: permissions)
        self.claudeStatus = UIClaudeStatusModel(fetch: claudeStatus)
        window = UIEditableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: true)
        super.init()

        window.title = "Welcome to Freefall"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.delegate = self
        let host = NSHostingView(rootView: OnboardingView(
            settings: settings,
            keys: APIKeyStore.shared,
            permissions: permissionMonitor,
            claude: self.claudeStatus,
            hotKeyName: hotKeyName,
            onFinish: { [weak self] in self?.finish() },
            onHeightChange: { [weak self] height in self?.fitHeight(height) }))
        // The window follows the content's height (step 1 grows with an API provider's rows) instead.
        host.sizingOptions = []
        window.contentView = host
    }

    /// Resizes the window to the content's ideal height, keeping its top edge (within the screen).
    private func fitHeight(_ height: CGFloat) {
        let target = ceil(height)
        guard target > 0, abs(window.frame.height - target) > 0.5 else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                var frame = self.window.frame
                let maxHeight = (self.window.screen ?? NSScreen.main)?.visibleFrame.height ?? target
                let newHeight = min(target, maxHeight)
                frame.origin.y += frame.height - newHeight
                frame.size.height = newHeight
                if let visible = (self.window.screen ?? NSScreen.main)?.visibleFrame, frame.minY < visible.minY {
                    frame.origin.y = visible.minY
                }
                self.window.setFrame(frame, display: true, animate: false)
            }
        }
    }

    func show() {
        NSApp.activate()
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
        permissionMonitor.setActive(true)
        if !claudeStatus.isChecking { claudeStatus.recheck() }
    }

    /// Debug (`--panel-snapshot`): renders the window's content to a PNG.
    func debugSnapshot(to url: URL) -> String {
        window.uiDebugSnapshot(to: url)
    }

    private func finish() {
        settings.hasCompletedOnboarding = true
        window.close()
        onFinish?()
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        permissionMonitor.setActive(false)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        permissionMonitor.setActive(window.isVisible && window.occlusionState.contains(.visible))
    }

    /// Coming back from Terminal (after `claude auth login`) re-checks automatically.
    func windowDidBecomeKey(_ notification: Notification) {
        if !claudeStatus.isReady && !claudeStatus.isChecking { claudeStatus.recheck() }
    }
}

// MARK: - View

private struct OnboardingView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var keys: APIKeyStore
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject var claude: UIClaudeStatusModel
    let hotKeyName: String
    let onFinish: () -> Void
    let onHeightChange: (CGFloat) -> Void
    @StateObject private var providerState = UIProviderSetupState()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.top, 36)
                .padding(.bottom, 24)
            VStack(alignment: .leading, spacing: 0) {
                OnboardingStep(number: 1, title: "AI model: " + (settings.apiPreset?.title ?? "Claude Code"),
                               state: aiState, isBusy: !usesAPI && claude.isChecking) {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("AI model", selection: Binding(get: { settings.providerID },
                                                              set: { settings.selectProvider($0) })) {
                            Text("Claude Code (subscription)").tag(AppSettings.claudeProviderID)
                            Divider()
                            ForEach(ModelPreset.all) { Text($0.title).tag($0.id) }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 300, alignment: .leading)
                        if let preset = settings.apiPreset {
                            VStack(alignment: .leading, spacing: 8) {
                                UIProviderSetup(preset: preset, settings: settings, keys: keys,
                                                state: providerState, compact: true)
                                Text(settings.privacyNote(for: preset))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.tertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } else {
                            claudeDetail
                        }
                    }
                }
                Divider().padding(.leading, 40)
                permissionStep(number: 2, kinds: [.screenRecording], title: "Screen Recording") {
                    Text("Lets Freefall see your screen. macOS may ask you to reopen Freefall after granting it.")
                }
                Divider().padding(.leading, 40)
                permissionStep(number: 3, kinds: [.accessibility], title: "Accessibility") {
                    Text(PermissionKind.accessibility.purpose)
                }
                Divider().padding(.leading, 40)
                permissionStep(number: 4, kinds: [.microphone, .speechRecognition],
                               title: "Microphone & Speech Recognition", optional: true) {
                    Text("Talk to Freefall instead of typing. Speech is recognized on your Mac.")
                }
            }
            .padding(.horizontal, 4)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
            Spacer(minLength: 20)
            footer
        }
        .padding(.horizontal, 32)
        .padding(.bottom, 24)
        .frame(width: 560)
        .frame(minHeight: 620)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { proxy in
            Color.clear.preference(key: OnboardingHeightKey.self, value: proxy.size.height)
        })
        .onPreferenceChange(OnboardingHeightKey.self) { onHeightChange($0) }
        .frame(maxHeight: .infinity, alignment: .top)
        .onAppear(perform: resetProviderState)
        .onChange(of: settings.providerID) { _, _ in resetProviderState() }
    }

    private func resetProviderState() {
        if let preset = settings.apiPreset, providerState.presetID != preset.id {
            providerState.reset(for: preset, settings: settings)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "cursorarrow.rays")
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(Color.uiAccent)
                .accessibilityHidden(true)
            Text("Welcome to Freefall")
                .font(.system(size: 24, weight: .semibold))
            Text("Let an AI model use your Mac with you. Type or talk; it clicks, types and points things out while you watch.")
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var claudeDetail: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let status = claude.status, !status.isInstalled {
                Text("Install Claude Code, then run claude in Terminal once to sign in:")
                UICommandSnippet(command: "curl -fsSL https://claude.ai/install.sh | bash")
            } else if claude.isReady, let status = claude.status {
                Text(status.version.map { "Claude Code \($0) is ready." } ?? "Claude Code is ready.")
            } else {
                Text("Freefall uses the Claude Code you already use in Terminal, with your subscription. If claude works in Terminal, you're set. If not, run it once and sign in:")
            }
            HStack(spacing: 10) {
                if !claude.isReady {
                    UICommandSnippet(command: "claude")
                }
                Button("Re-check") { claude.recheck() }
                    .disabled(claude.isChecking)
            }
            if let detail = claude.status?.detail, !detail.isEmpty, !claude.isReady {
                Text(detail).font(.system(size: 11)).foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func permissionStep<Detail: View>(number: Int, kinds: [PermissionKind], title: String,
                                              optional: Bool = false,
                                              @ViewBuilder detail: () -> Detail) -> some View {
        let state = PermissionState.uiCombined(kinds.map(permissions.state))
        let requesting = kinds.contains { permissions.requesting.contains($0) }
        let detailView = detail()
        return OnboardingStep(number: number, title: title, optional: optional, state: state, isBusy: requesting) {
            VStack(alignment: .leading, spacing: 8) {
                detailView
                if state != .granted {
                    HStack(spacing: 10) {
                        Button("Grant") { permissions.requestInOrder(kinds) }
                            .disabled(requesting)
                        Button("Open System Settings") {
                            let missing = kinds.first { permissions.state($0) != .granted } ?? kinds[0]
                            permissions.openSystemSettings(missing)
                        }
                        .buttonStyle(.link)
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack(alignment: .center, spacing: 12) {
            Text("Press \(hotKeyName) anywhere to open Freefall")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            Button("Continue anyway", action: onFinish)
                .buttonStyle(.borderless)
            Button(action: onFinish) {
                Text("Start").frame(minWidth: 64)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.uiAccent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(!requiredReady)
        }
    }

    private var usesAPI: Bool { settings.apiPreset != nil }

    /// Step 1: the selected AI is usable (Claude Code signed in, or the provider has its key, base URL and
    /// model).
    private var aiState: PermissionState {
        if settings.apiPreset != nil { return aiReady ? .granted : .denied }
        return claudeState
    }

    private var aiReady: Bool {
        if settings.apiPreset != nil { return settings.apiSetupProblem(keys: keys) == nil }
        return claude.isReady
    }

    private var claudeState: PermissionState {
        guard let status = claude.status else { return .notDetermined }
        return status.isInstalled && status.loggedIn ? .granted : .denied
    }

    /// The AI model ready plus every required permission granted.
    private var requiredReady: Bool {
        aiReady && PermissionKind.allCases.filter(\.isRequired).allSatisfy { permissions.state($0) == .granted }
    }
}

/// The onboarding content's ideal height, so the window can fit it.
private struct OnboardingHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// One numbered checklist row with a live status icon.
private struct OnboardingStep<Detail: View>: View {
    let number: Int
    let title: String
    var optional = false
    let state: PermissionState
    let isBusy: Bool
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                if isBusy {
                    ProgressView().controlSize(.small)
                } else if state == .granted {
                    UIStateIcon(state: .granted)
                } else {
                    Text("\(number)")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .overlay(Circle().strokeBorder(Color.secondary.opacity(0.5), lineWidth: 1))
                }
            }
            .frame(width: 22, height: 20)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(title).font(.system(size: 13.5, weight: .semibold))
                    if optional {
                        Text("Optional").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                detail()
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 14)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Step \(number): \(title), \(state == .granted ? "done" : "not done")")
    }
}
