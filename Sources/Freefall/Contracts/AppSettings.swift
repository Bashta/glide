import AppKit
import Combine
import FreefallCore

/// How quickly the agent glides the pointer before clicking.
enum MouseSpeed: String, CaseIterable, Identifiable {
    case instant, fast, balanced, deliberate

    var id: String { rawValue }

    /// Pointer glide duration before a click/drag.
    var glideDuration: TimeInterval {
        switch self {
        case .instant: return 0
        case .fast: return 0.07
        case .balanced: return 0.18
        case .deliberate: return 0.45
        }
    }

    var displayName: String {
        switch self {
        case .instant: return "Instant"
        case .fast: return "Fast"
        case .balanced: return "Balanced"
        case .deliberate: return "Deliberate"
        }
    }
}

/// Global shortcut that shows/hides the Freefall panel.
enum HotKeyPreset: String, CaseIterable, Identifiable {
    case controlOptionSpace, controlSpace, optionSpace, commandShiftSpace

    var id: String { rawValue }

    /// Virtual key code (Space).
    var keyCode: UInt32 { 49 }

    /// Carbon modifier mask (cmdKey 0x0100, shiftKey 0x0200, optionKey 0x0800, controlKey 0x1000).
    var carbonModifiers: UInt32 {
        switch self {
        case .controlOptionSpace: return 0x1000 | 0x0800
        case .controlSpace: return 0x1000
        case .optionSpace: return 0x0800
        case .commandShiftSpace: return 0x0100 | 0x0200
        }
    }

    var displayName: String {
        switch self {
        case .controlOptionSpace: return "⌃⌥Space"
        case .controlSpace: return "⌃Space"
        case .optionSpace: return "⌥Space"
        case .commandShiftSpace: return "⇧⌘Space"
        }
    }
}

/// Model choices offered in the UI. `id` is passed to `claude --model`.
struct ModelChoice: Identifiable, Hashable {
    let id: String
    let name: String
    let detail: String

    static let all: [ModelChoice] = [
        ModelChoice(id: "haiku", name: "Fastest", detail: "Claude Haiku 5.5 — lowest latency"),
        ModelChoice(id: "sonnet", name: "Balanced", detail: "Claude Sonnet 5.5 — smarter, still quick"),
        ModelChoice(id: "opus", name: "Smartest", detail: "Claude Opus 5.5 — best for hard tasks"),
    ]

    static func named(_ id: String) -> ModelChoice {
        all.first(where: { $0.id == id }) ?? ModelChoice(id: id, name: id, detail: id)
    }
}

/// User preferences, persisted in UserDefaults. Read and written on the main actor.
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private let defaults: UserDefaults

    @Published var model: String { didSet { defaults.set(model, forKey: Keys.model) } }
    @Published var effort: String { didSet { defaults.set(effort, forKey: Keys.effort) } }
    @Published var mouseSpeed: MouseSpeed { didSet { defaults.set(mouseSpeed.rawValue, forKey: Keys.mouseSpeed) } }
    @Published var screenshotPolicy: ScreenshotPolicy { didSet { defaults.set(screenshotPolicy.rawValue, forKey: Keys.screenshotPolicy) } }
    /// Canvas / screenshot width in pixels (1024, 1280 or 1568).
    @Published var screenshotWidth: Int { didSet { defaults.set(screenshotWidth, forKey: Keys.screenshotWidth) } }
    @Published var maxStepsPerTask: Int { didSet { defaults.set(maxStepsPerTask, forKey: Keys.maxSteps) } }
    @Published var customInstructions: String { didSet { defaults.set(customInstructions, forKey: Keys.custom) } }
    /// Override for the `claude` binary path; empty = auto-detect.
    @Published var claudePath: String { didSet { defaults.set(claudePath, forKey: Keys.claudePath) } }
    /// BCP-47 locale for speech recognition; empty = system language.
    @Published var voiceLocale: String { didSet { defaults.set(voiceLocale, forKey: Keys.voiceLocale) } }
    /// Seconds of silence after which spoken words are sent as an instruction.
    @Published var voiceCommitPause: Double { didSet { defaults.set(voiceCommitPause, forKey: Keys.voicePause) } }
    @Published var speakReplies: Bool { didSet { defaults.set(speakReplies, forKey: Keys.speak) } }
    @Published var hotKey: HotKeyPreset { didSet { defaults.set(hotKey.rawValue, forKey: Keys.hotKey) } }
    /// Keep drawings on screen after a task finishes (until `clear` or a new task).
    @Published var keepAnnotations: Bool { didSet { defaults.set(keepAnnotations, forKey: Keys.keepAnnotations) } }
    /// Pause the agent while the user moves the mouse or types.
    @Published var pauseOnUserInput: Bool { didSet { defaults.set(pauseOnUserInput, forKey: Keys.pauseOnInput) } }
    @Published var hasCompletedOnboarding: Bool { didSet { defaults.set(hasCompletedOnboarding, forKey: Keys.onboarded) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        model = defaults.string(forKey: Keys.model) ?? "haiku"
        effort = defaults.string(forKey: Keys.effort) ?? "low"
        mouseSpeed = MouseSpeed(rawValue: defaults.string(forKey: Keys.mouseSpeed) ?? "") ?? .fast
        screenshotPolicy = ScreenshotPolicy(rawValue: defaults.string(forKey: Keys.screenshotPolicy) ?? "") ?? .auto
        let width = defaults.integer(forKey: Keys.screenshotWidth)
        screenshotWidth = [1024, 1280, 1568].contains(width) ? width : 1280
        let steps = defaults.integer(forKey: Keys.maxSteps)
        maxStepsPerTask = steps > 0 ? steps : 40
        customInstructions = defaults.string(forKey: Keys.custom) ?? ""
        claudePath = defaults.string(forKey: Keys.claudePath) ?? ""
        voiceLocale = defaults.string(forKey: Keys.voiceLocale) ?? ""
        let pause = defaults.double(forKey: Keys.voicePause)
        voiceCommitPause = pause > 0 ? pause : 0.7
        speakReplies = defaults.bool(forKey: Keys.speak)
        hotKey = HotKeyPreset(rawValue: defaults.string(forKey: Keys.hotKey) ?? "") ?? .controlOptionSpace
        keepAnnotations = defaults.object(forKey: Keys.keepAnnotations) as? Bool ?? true
        pauseOnUserInput = defaults.object(forKey: Keys.pauseOnInput) as? Bool ?? true
        hasCompletedOnboarding = defaults.bool(forKey: Keys.onboarded)
    }

    /// The snapshot the agent loop reads at the start of every turn.
    var agentSettings: AgentSettings {
        AgentSettings(model: model, effort: effort, maxStepsPerTask: maxStepsPerTask,
                      screenshotPolicy: screenshotPolicy, customInstructions: customInstructions,
                      claudePath: claudePath)
    }

    private enum Keys {
        static let model = "model"
        static let effort = "effort"
        static let mouseSpeed = "mouseSpeed"
        static let screenshotPolicy = "screenshotPolicy"
        static let screenshotWidth = "screenshotWidth"
        static let maxSteps = "maxStepsPerTask"
        static let custom = "customInstructions"
        static let claudePath = "claudePath"
        static let voiceLocale = "voiceLocale"
        static let voicePause = "voiceCommitPause"
        static let speak = "speakReplies"
        static let hotKey = "hotKey"
        static let keepAnnotations = "keepAnnotations"
        static let pauseOnInput = "pauseOnUserInput"
        static let onboarded = "hasCompletedOnboarding"
    }
}
