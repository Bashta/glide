import AppKit
import SwiftUI
import FreefallCore

/// State behind the command panel's SwiftUI content. Owned and driven by `CommandPanelController`.
@MainActor
final class CommandPanelModel: ObservableObject {
    struct Message: Identifiable, Equatable {
        enum Role: Equatable { case user, agent, error }
        let id = UUID()
        let role: Role
        let text: String
    }

    @Published var input = ""
    @Published var phase: AgentPhase = .idle
    @Published var isListening = false
    @Published var liveTranscript: String?
    @Published private(set) var messages: [Message] = []
    @Published var activity: String?
    /// The pending confirmation question, if any.
    @Published var confirmation: String?
    /// The panel has keyboard focus, so Return / Escape reach it (the confirm card shows those keys only then).
    @Published var panelIsKey = false
    @Published var metrics: TurnMetrics?
    @Published var setupHint: String?
    @Published var modelID: String

    /// Callbacks wired by the controller (all invoked on the main actor).
    var onReturn: () -> Void = {}
    var onEscape: () -> Void = {}
    var onStop: () -> Void = {}
    var onToggleVoice: () -> Void = {}
    var onNewConversation: () -> Void = {}
    var onSettings: () -> Void = {}
    var onSelectModel: (String) -> Void = { _ in }
    var onConfirm: (Bool) -> Void = { _ in }
    var onRetry: () -> Void = {}
    var onContentHeightChange: (CGFloat) -> Void = { _ in }

    /// The live text field, so the controller can focus it.
    weak var textField: NSTextField?

    /// Older messages are dropped beyond this to keep the view cheap.
    private static let messageLimit = 200

    init(modelID: String) {
        self.modelID = modelID
    }

    func append(_ role: Message.Role, _ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        messages.append(Message(role: role, text: trimmed))
        if messages.count > Self.messageLimit {
            messages.removeFirst(messages.count - Self.messageLimit)
        }
    }

    func resetConversation(instruction: String?) {
        messages.removeAll()
        if let instruction { append(.user, instruction) }
    }

    /// The model menu: Claude Code, then each usable API provider (rebuilt by the controller when a
    /// key, base URL or the model changes).
    @Published var modelSections: [ModelMenuSection] = []

    var latencyText: String? {
        guard let metrics else { return nil }
        func seconds(_ ms: Int) -> String { String(format: "%.1f s", Double(ms) / 1000) }
        if let ms = metrics.firstActionMs { return "first action \(seconds(ms))" }
        if let ms = metrics.firstTokenMs { return "first token \(seconds(ms))" }
        if let ms = metrics.turnMs { return "turn \(seconds(ms))" }
        return nil
    }

    /// The error message that ended the current task (set when the phase turns to `.error`). Other errors,
    /// shown while idle (voice, shortcut), get no Try Again.
    var taskErrorID: UUID?

    /// The instruction to run again from the error card: the task's instruction, while the task has just
    /// ended with an error that is still the newest message. Nil otherwise. (Steers sent during the task
    /// are not included: Try Again repeats the original instruction.)
    var retryInstruction: String? {
        guard case .error = phase, let last = messages.last, last.role == .error, last.id == taskErrorID else { return nil }
        return messages.last(where: { $0.role == .user })?.text
    }

    var hasDetails: Bool {
        setupHint != nil || !(liveTranscript ?? "").isEmpty || !messages.isEmpty
            || !(activity ?? "").isEmpty || confirmation != nil || latencyText != nil
    }
}

/// Microphone level for the waveform, kept separate so ~20 Hz updates only redraw the mic button.
@MainActor
final class CommandPanelVoiceMeter: ObservableObject {
    @Published private(set) var level: CGFloat = 0

    func update(_ raw: Float) {
        let clamped = CGFloat(min(max(raw, 0), 1))
        // Rise fast, fall a little slower, so the bars read as speech rather than flicker.
        let next = clamped > level ? clamped : level * 0.55 + clamped * 0.45
        if abs(next - level) > 0.01 || (next == 0 && level != 0) { level = next }
    }

    func reset() {
        if level != 0 { level = 0 }
    }
}

// MARK: - Command-like text

/// Splits text into plain and command-like runs: anything in backticks, plus a few known
/// Claude Code / npm commands, so they can be shown in selectable monospace.
enum CommandPanelCommandText {
    private static let commandPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\bclaude (?:auth (?:login|logout|status)|login|logout|update|doctor|setup-token)\b|\bnpm (?:install|i) -g @anthropic-ai/claude-code\b"#)

    static func attributed(_ text: String, baseSize: CGFloat) -> AttributedString {
        var result = AttributedString()
        for (index, part) in text.components(separatedBy: "`").enumerated() {
            if index % 2 == 1 {
                result += code(part, size: baseSize)
            } else {
                result += highlightingKnownCommands(in: part, size: baseSize)
            }
        }
        return result
    }

    private static func highlightingKnownCommands(in text: String, size: CGFloat) -> AttributedString {
        guard let regex = commandPattern else { return AttributedString(text) }
        let ns = text as NSString
        var result = AttributedString()
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if match.range.location > cursor {
                result += AttributedString(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            }
            result += code(ns.substring(with: match.range), size: size)
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length { result += AttributedString(ns.substring(from: cursor)) }
        return result
    }

    private static func code(_ text: String, size: CGFloat) -> AttributedString {
        var run = AttributedString(text)
        run.font = .system(size: size - 0.5, design: .monospaced)
        run.backgroundColor = Color.white.opacity(0.1)
        return run
    }
}
