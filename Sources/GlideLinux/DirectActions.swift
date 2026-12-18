import Foundation
import GlideCore

/// Runs commands written in the action language directly, with no model in between: the `--act` debug mode
/// and the MCP server's `act` tool, where the calling agent is the model.
@MainActor
final class DirectActions: ActionExecutorDelegate {
    let perception: LinuxPerception
    private let executor: LinuxExecutor
    private var log: [String] = []
    private var approves = false

    init(perception: LinuxPerception) {
        self.perception = perception
        executor = LinuxExecutor(perception: perception)
        executor.delegate = self
    }

    struct Outcome {
        /// One line per command: what ran, what was said, what failed.
        var log: [String]
        /// The screen after the commands, when one was asked for.
        var screen: ScreenObservation?
    }

    /// Parses `commands` (one per line) and runs them in order, stopping at the first that fails. Element ids
    /// refer to the most recent look; when there hasn't been one, one is taken first.
    /// - Parameter approves: The answer to `confirm` lines and to typing into a password field.
    func run(_ commands: String, approves: Bool, lookAfter: Bool, screenshot: Bool) async -> Outcome {
        log = []
        self.approves = approves
        if perception.lastCanvas == nil { _ = await perception.observe(includeScreenshot: false) }
        var parser = StreamingActionParser()
        var touched = false
        for result in parser.feed(commands + "\n") + parser.finish() {
            switch result {
            case let .action(action):
                guard !action.isControl else { continue }
                touched = touched || action.touchesUI
                executor.enqueue(action)
            case let .prose(text):
                log.append("not a command, skipped: \(text)")
            case let .invalid(line, reason):
                log.append("invalid: \(line) (\(reason))")
            }
        }
        await executor.drain()
        for item in executor.takeFeedback() { log.append("failed: \(item)") }
        guard lookAfter else { return Outcome(log: log, screen: nil) }
        // Give the app a moment to show the result.
        if touched { try? await Task.sleep(for: .milliseconds(300)) }
        return Outcome(log: log, screen: await perception.observe(includeScreenshot: screenshot))
    }

    func executorWillPerform(_ action: Action, description: String) { log.append("ran: \(description)") }
    func executorDidFail(_ action: Action, error: String) {}
    func executorDidSay(_ text: String) { log.append("say: \(text)") }
    func executorNeedsConfirmation(_ message: String) async -> Bool {
        log.append("confirm: \(message) -> \(approves ? "approved" : "declined (pass approve to allow)")")
        return approves
    }
}
