import Foundation
import GlideCore

/// `glide-linux --dry-run "task" [--model <id>]`: reads the real screen, asks the model, and prints the
/// commands it would run without running any of them. One model turn; nothing is clicked or typed.
@MainActor
enum DryRun {
    /// - Parameter act: Run the commands for real (`--run-task`) instead of printing the first reply's.
    /// - Parameter emit: Receives each line of the transcript (printed by default; the MCP server collects it).
    static func run(task: String, settings: AgentSettings, perception: LinuxPerception, act: Bool = false,
                    approves: Bool = false, ui customUI: AgentUI? = nil,
                    emit: @escaping (String) -> Void = { print($0) }) async -> Int32 {
        func print(_ line: String) { emit(line) }
        var agentSettings = settings
        if !act { agentSettings.maxStepsPerTask = 0 } // stop after the first reply
        agentSettings.instantCommands = false // these modes test the model
        let status = await ClaudeCLI.status(override: agentSettings.claudePath) // finds the CLI off the main thread
        guard status.isInstalled else {
            print("error: \(status.detail ?? "The Claude Code CLI wasn't found. Pass --claude-path.")")
            return 2
        }
        let frozen = agentSettings
        let session = ClaudeSession(configProvider: { ClaudeCLI.makeLaunchConfig(settings: frozen) }, prewarmStandby: false)
        defer { session.shutdown() }
        let printer = PrintingExecutor()
        printer.emit = emit
        let ui = PrintingUI()
        ui.emit = emit
        ui.approves = approves
        let executor: ActionExecuting = act ? LinuxExecutor(perception: perception) : printer
        let agent = AgentController(session: session, perception: perception, executor: executor, ui: customUI ?? ui,
                                    settings: { frozen })

        let observation = await perception.observe(includeScreenshot: false)
        print(ObservationFormatter.format(observation))
        print("\nUser: \(task)\n")

        printer.start = Date()
        agent.submit(task, source: .typed)
        // Wait for the loop to settle back to idle or error (max 60 s, or 5 minutes when acting).
        for _ in 0..<(act ? 3000 : 600) {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if !agent.phase.isBusy { break }
        }
        if let m = agent.lastMetrics {
            func ms(_ value: Int?) -> String { value.map { "\($0) ms" } ?? "-" }
            print("\nfirst token: \(ms(m.firstTokenMs))   first command: \(ms(m.firstActionMs))   turn: \(ms(m.turnMs))")
        }
        if case let .error(message) = agent.phase {
            print("error: \(message)")
            return 1
        }
        return 0
    }
}

/// Prints actions instead of performing them.
@MainActor
final class PrintingExecutor: ActionExecuting {
    weak var delegate: ActionExecutorDelegate?
    var isPaused = false
    var start = Date()
    var emit: (String) -> Void = { Swift.print($0) }
    private func print(_ line: String) { emit(line) }

    func enqueue(_ action: Action) {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        print(String(format: "%6d ms  ", ms) + action.shortDescription)
    }

    func drain() async {}
    func cancelAll() {}
    func takeFeedback() -> [String] { [] }
}

/// Prints what the agent says. Confirmations are declined unless `approves` is set.
@MainActor
final class PrintingUI: AgentUI {
    var approves = false
    var emit: (String) -> Void = { Swift.print($0) }
    private func print(_ line: String) { emit(line) }

    func agentPhaseChanged(_ phase: AgentPhase) {}
    func agentActivity(_ text: String?) { if let text { print("          \(text)") } }
    func agentSaid(_ text: String) { print("          say: \(text)") }
    func agentError(_ text: String) { print("error: \(text)") }
    func agentConfirm(_ question: String) async -> Bool {
        print("          confirm: \(question) -> \(approves ? "approved (--yes)" : "declined")")
        return approves
    }
    func agentMetrics(_ metrics: TurnMetrics) {}
    func agentTaskStarted(_ instruction: String) {}
}
