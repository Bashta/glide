import Foundation
import GlideCore

/// `glide-linux --ask`: what a keyboard shortcut runs. Asks for an instruction in a small prompt, carries it
/// out on the window that was in front, and reports through desktop notifications. Until Glide has its own
/// command bar on Linux, this is how it is used without a terminal.
///
/// `glide-linux --stop` ends a running task; pressing the shortcut again while one runs does the same.
@MainActor
enum AskMode {
    private static var pidFile: String {
        (ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"] ?? NSTemporaryDirectory()) + "/glide-linux.pid"
    }

    /// The pid of a task started by `--ask` that is still running.
    private static func runningTask() -> Int32? {
        guard let text = try? String(contentsOfFile: pidFile, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1, pid != getpid(),
              kill(pid, 0) == 0
        else { return nil }
        // A task that died without tidying up leaves its pid behind, and the system may have given that number
        // to another program since: only a process that is this program in ask mode counts.
        guard let commandLine = try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(pid)/cmdline")) else { return nil }
        let arguments = commandLine.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        guard arguments.first?.hasSuffix("glide-linux") == true, arguments.contains("--ask") else {
            try? FileManager.default.removeItem(atPath: pidFile)
            return nil
        }
        return pid
    }

    /// Stops the running task, if there is one. Returns whether there was.
    @discardableResult
    static func stop() -> Bool {
        guard let pid = runningTask() else { return false }
        // The task leads its own process group (see `run`), so the model CLI it started goes with it.
        kill(-pid, SIGTERM)
        try? FileManager.default.removeItem(atPath: pidFile)
        Notifier.show("Stopped.", urgent: false, lasting: 3)
        return true
    }

    static func run(settings: AgentSettings, instruction given: String?) async -> Int32 {
        // The shortcut doubles as Stop while a task runs.
        if stop() { return 0 }
        guard let instruction = given ?? prompt(), !instruction.isEmpty else { return 0 }
        setpgid(0, 0)
        try? "\(getpid())".write(toFile: pidFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: pidFile) }
        // Let the prompt close and the keyboard return to the window the instruction is about.
        try? await Task.sleep(for: .milliseconds(300))
        Notifier.show("Working on: \(instruction)", urgent: false, lasting: 60)
        let ui = NotifyingUI()
        let status = await DryRun.run(task: instruction, settings: settings, perception: LinuxPerception(), act: true,
                                      ui: ui, emit: { _ in })
        if !ui.reported { Notifier.show(status == 0 ? "Done." : "Stopped with a problem.", urgent: status != 0, lasting: 5) }
        return status
    }

    /// Asks for the instruction: Omarchy's input menu when it is there, else a zenity entry.
    private static func prompt() -> String? {
        let result = Subprocess.exists("omarchy-menu-input")
            ? Subprocess.run("omarchy-menu-input", ["Ask Glide", "--width", "720"])
            : Subprocess.run("zenity", ["--entry", "--title=Glide", "--text=What should Glide do?", "--width=560"])
        guard let result, result.succeeded else { return nil }
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Desktop notifications, one replacing the next.
enum Notifier {
    static func show(_ text: String, urgent: Bool, lasting seconds: Int) {
        _ = Subprocess.run("notify-send", ["-a", "Glide", "-u", urgent ? "critical" : "normal", "-t", String(seconds * 1000),
                                           "-h", "string:x-canonical-private-synchronous:glide", "Glide", text])
    }
}

/// Shows the agent's progress as notifications and asks confirmations in a dialog.
@MainActor
final class NotifyingUI: AgentUI {
    /// The task already told the user how it ended (a reply or an error).
    private(set) var reported = false

    func agentPhaseChanged(_ phase: AgentPhase) {}
    func agentMetrics(_ metrics: TurnMetrics) {}
    func agentTaskStarted(_ instruction: String) {}

    func agentActivity(_ text: String?) {
        guard let text, !text.isEmpty else { return }
        Notifier.show(text, urgent: false, lasting: 60)
    }

    func agentSaid(_ text: String) {
        reported = true
        Notifier.show(text, urgent: false, lasting: max(8, min(30, text.count / 12)))
    }

    func agentError(_ text: String) {
        reported = true
        Notifier.show(text, urgent: true, lasting: 20)
    }

    func agentConfirm(_ question: String) async -> Bool {
        let approved: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let result = Subprocess.run("zenity", ["--question", "--title=Glide", "--text=\(question)", "--ok-label=Continue",
                                                       "--cancel-label=Cancel", "--default-cancel", "--width=420"])
                continuation.resume(returning: result?.succeeded == true)
            }
        }
        // Let the dialog close before the next look, so the screen is the app's again.
        try? await Task.sleep(for: .milliseconds(350))
        return approved
    }
}
