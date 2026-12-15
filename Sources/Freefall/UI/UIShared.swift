import AppKit
import SwiftUI
import FreefallCore

// Shared pieces for Freefall's windows: editing shortcuts, permission polling, Claude Code
// status, and small reusable SwiftUI views. Everything here is prefixed `UI` to stay clear
// of other components in the module.

extension Color {
    /// Freefall's accent, for the few places it is used.
    static let uiAccent = Color(nsColor: Brand.accent)
}

// MARK: - Editing shortcuts

/// Cut/copy/paste/select-all/undo for windows of an accessory app, which may have no Edit
/// menu to supply those key equivalents.
@MainActor
enum UIEditingShortcuts {
    static func perform(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        let action: Selector?
        if flags == .command {
            switch key {
            case "x": action = #selector(NSText.cut(_:))
            case "c": action = #selector(NSText.copy(_:))
            case "v": action = #selector(NSText.paste(_:))
            case "a": action = #selector(NSText.selectAll(_:))
            case "z": action = Selector(("undo:"))
            default: action = nil
            }
        } else if flags == [.command, .shift], key == "z" {
            action = Selector(("redo:"))
        } else {
            action = nil
        }
        guard let action else { return false }
        return NSApp.sendAction(action, to: nil, from: nil)
    }
}

/// A standard titled window that supports editing shortcuts and ⌘W without an app menu.
final class UIEditableWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w", styleMask.contains(.closable) {
            performClose(nil)
            return true
        }
        return UIEditingShortcuts.perform(event)
    }
}

// MARK: - Permissions

/// Polls TCC permission states once a second while active (TCC posts no change notifications).
@MainActor
final class UIPermissionMonitor: ObservableObject {
    @Published private(set) var states: [PermissionKind: PermissionState] = [:]
    @Published private(set) var requesting: Set<PermissionKind> = []

    private let permissions: PermissionsProviding
    private var pollTask: Task<Void, Never>?

    init(permissions: PermissionsProviding) {
        self.permissions = permissions
        refresh()
    }

    func state(_ kind: PermissionKind) -> PermissionState { states[kind] ?? .notDetermined }

    func refresh() {
        var next: [PermissionKind: PermissionState] = [:]
        for kind in PermissionKind.allCases { next[kind] = permissions.state(kind) }
        if next != states { states = next }
    }

    /// Starts or stops the 1 s polling loop (call with the owning window's visibility).
    func setActive(_ active: Bool) {
        if active {
            refresh()
            guard pollTask == nil else { return }
            pollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    self?.refresh()
                }
            }
        } else {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    func request(_ kind: PermissionKind) {
        guard !requesting.contains(kind) else { return }
        requesting.insert(kind)
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.permissions.request(kind)
            self.requesting.remove(kind)
            self.refresh()
        }
    }

    /// Requests several permissions one after another (e.g. microphone, then speech).
    func requestInOrder(_ kinds: [PermissionKind]) {
        let pending = kinds.filter { state($0) != .granted && !requesting.contains($0) }
        guard !pending.isEmpty else { return }
        requesting.formUnion(pending)
        Task { @MainActor [weak self] in
            for kind in pending {
                guard let self else { return }
                _ = await self.permissions.request(kind)
                self.requesting.remove(kind)
                self.refresh()
            }
        }
    }

    func openSystemSettings(_ kind: PermissionKind) {
        permissions.openSystemSettings(kind)
    }
}

// MARK: - Claude Code status

/// Fetches `ClaudeStatus` on demand; a newer check supersedes one in flight.
@MainActor
final class UIClaudeStatusModel: ObservableObject {
    @Published private(set) var status: ClaudeStatus?
    @Published private(set) var isChecking = false

    private let fetch: () async -> ClaudeStatus
    private var task: Task<Void, Never>?

    init(fetch: @escaping () async -> ClaudeStatus) {
        self.fetch = fetch
    }

    var isReady: Bool { status.map { $0.isInstalled && $0.loggedIn } ?? false }

    func recheck() {
        task?.cancel()
        isChecking = true
        task = Task { @MainActor [weak self] in
            guard let fetch = self?.fetch else { return }
            let result = await fetch()
            guard let self, !Task.isCancelled else { return }
            self.status = result
            self.isChecking = false
        }
    }
}

// MARK: - Views

/// A short shell command in monospace with a copy button.
struct UICommandSnippet: View {
    let command: String
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 6) {
            Text(command)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
            Button {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(command, forType: .string)
                copied = true
                resetTask?.cancel()
                resetTask = Task { @MainActor in
                    do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.borderless)
            .help(copied ? "Copied" : "Copy command")
            .accessibilityLabel(copied ? "Copied" : "Copy \(command)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.07)))
    }
}

/// A permission's state with Grant / Open System Settings actions.
struct UIPermissionRow: View {
    let title: String
    let detail: String
    let state: PermissionState
    let isRequesting: Bool
    let onGrant: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            UIStateIcon(state: state)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if state == .granted {
                Text("Granted").font(.system(size: 12)).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 6) {
                    Button("Open System Settings", action: onOpenSettings)
                        .buttonStyle(.link)
                        .font(.system(size: 11.5))
                    Button(action: onGrant) {
                        if isRequesting {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Grant")
                        }
                    }
                    .disabled(isRequesting)
                }
            }
        }
    }
}

/// Granted (green check), denied (red), or pending (hollow circle).
struct UIStateIcon: View {
    let state: PermissionState

    var body: some View {
        Group {
            switch state {
            case .granted:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .denied:
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            case .notDetermined:
                Image(systemName: "circle").foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 15))
        .frame(width: 18)
        .accessibilityLabel(state == .granted ? "Granted" : state == .denied ? "Not granted" : "Not set up")
    }
}

extension PermissionState {
    /// The combined state of several permissions (granted only when all are).
    static func uiCombined(_ states: [PermissionState]) -> PermissionState {
        if states.allSatisfy({ $0 == .granted }) { return .granted }
        if states.contains(.denied) { return .denied }
        return .notDetermined
    }
}
