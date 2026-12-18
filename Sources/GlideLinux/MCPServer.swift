import Foundation
import GlideCore

/// `glide-linux --mcp`: a Model Context Protocol server on standard input and output (one JSON-RPC message per
/// line), so another agent can see and operate this desktop through Glide.
///
/// Tools: `observe` (the screen as Glide's element list, optionally with a screenshot), `act` (run commands in
/// Glide's action language) and `run_task` (hand a whole instruction to Glide's own agent loop).
@MainActor
final class MCPServer {
    private let perception = LinuxPerception()
    private lazy var actions = DirectActions(perception: perception)
    private let settings: AgentSettings

    init(settings: AgentSettings) {
        self.settings = settings
    }

    func run() async {
        for await line in Self.inputLines() {
            guard let data = line.data(using: .utf8), let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
                continue
            }
            await handle(message)
        }
    }

    /// Standard input, line by line, read on its own thread.
    private nonisolated static func inputLines() -> AsyncStream<String> {
        AsyncStream { continuation in
            let thread = Thread {
                while let line = readLine(strippingNewline: true) {
                    if !line.trimmingCharacters(in: .whitespaces).isEmpty { continuation.yield(line) }
                }
                continuation.finish()
            }
            thread.start()
        }
    }

    private func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }

    private func handle(_ message: [String: Any]) async {
        let method = message["method"] as? String ?? ""
        // A message without an id is a notification: nothing is sent back.
        guard let id = message["id"] else { return }
        func reply(_ result: [String: Any]) { send(["jsonrpc": "2.0", "id": id, "result": result]) }
        switch method {
        case "initialize":
            let asked = (message["params"] as? [String: Any])?["protocolVersion"] as? String
            reply(["protocolVersion": asked ?? "2025-06-18",
                   "capabilities": ["tools": [String: Any]()],
                   "serverInfo": ["name": "glide", "version": "0.1.0"],
                   "instructions": Self.instructions])
        case "ping":
            reply([:])
        case "tools/list":
            reply(["tools": Self.tools])
        case "tools/call":
            let params = message["params"] as? [String: Any] ?? [:]
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            reply(await call(params["name"] as? String ?? "", arguments))
        default:
            send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
        }
    }

    // MARK: Tools

    private static let instructions = """
        Glide sees and operates this Linux desktop (Hyprland). Call observe to get the front window as a numbered \
        element list, then act with commands that name those numbers, e.g. `click #4`, `set #7 "text"`, \
        `key ctrl+s`, `type "hello\\n"`, `open "Firefox"`. Ids are valid until the next observe or act result. \
        act returns the screen after the commands. Use ctrl, not cmd, for app shortcuts. \
        Apps without an element list (terminals, Chrome without accessibility) need \
        observe with screenshot and clicks at x,y in the screenshot's pixels.
        """

    private static let tools: [[String: Any]] = [
        [
            "name": "observe",
            "description": "Look at the screen: the front window's controls as a numbered list (#id role \"label\" @x,y), and optionally a screenshot whose pixels are the same coordinates. Read-only.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "screenshot": ["type": "boolean", "description": "Attach a JPEG of what the list describes. Default false."],
                    "whole_display": ["type": "boolean", "description": "Show the whole monitor instead of the front window. Default false."],
                    "window_class": ["type": "string", "description": "Look at the first window of this class (as `hyprctl clients` names it) instead of the front one, and keep acting on it. Pass an empty string to go back to the front window."],
                ] as [String: Any],
            ] as [String: Any],
            "annotations": ["readOnlyHint": true],
        ],
        [
            "name": "act",
            "description": "Run commands on the desktop, one per line, in Glide's action language: `click #12` (also `click #12 double`, `click #12 right`, `click 640,400`), `move T`, `drag T T`, `scroll [T] down 5` (up/down/left/right, in lines), `type \"text\"` (\\n is Return), `set #12 \"text\"` (replace a field's contents), `key ctrl+shift+t enter` (repeat with *N), `open \"App or URL\"`, `wait 500`. #ids come from the latest observe or act result. Stops at the first command that fails and returns what ran, what failed, and the screen afterwards. This really clicks and types.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "commands": ["type": "string", "description": "One command per line."],
                    "approve": ["type": "boolean", "description": "Answer yes to `confirm \"…\"` lines and to typing into a password field. Default false: they are declined and the rest is skipped. Set it only when the user approved that exact step."],
                    "screenshot": ["type": "boolean", "description": "Attach a screenshot of the screen afterwards. Default false."],
                ] as [String: Any],
                "required": ["commands"],
            ] as [String: Any],
        ],
        [
            "name": "run_task",
            "description": "Give Glide a whole instruction in plain words and let its own agent loop carry it out with the Claude Code CLI (observe, act, repeat, up to 40 steps). Returns the transcript. Slower than act and uses the user's Claude subscription; prefer observe and act when you can do the steps yourself.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "instruction": ["type": "string", "description": "What to do, as the user would say it."],
                    "model": ["type": "string", "description": "haiku (default), sonnet or opus."],
                    "dry_run": ["type": "boolean", "description": "Only print the first reply's commands; nothing is clicked or typed. Default false."],
                    "approve_confirmations": ["type": "boolean", "description": "Answer yes when Glide asks before something irreversible. Default false."],
                ] as [String: Any],
                "required": ["instruction"],
            ] as [String: Any],
        ],
    ]

    private func call(_ name: String, _ arguments: [String: Any]) async -> [String: Any] {
        switch name {
        case "observe":
            if let windowClass = arguments["window_class"] as? String {
                perception.windowClassOverride = windowClass.isEmpty ? nil : windowClass
            }
            let observation = await perception.observe(includeScreenshot: arguments["screenshot"] as? Bool ?? false,
                                                       wholeDisplay: arguments["whole_display"] as? Bool ?? false)
            return result(text: ObservationFormatter.format(observation), screen: observation)
        case "act":
            guard let commands = arguments["commands"] as? String, !commands.isEmpty else {
                return result(text: "act needs `commands`.", isError: true)
            }
            let outcome = await actions.run(commands, approves: arguments["approve"] as? Bool ?? false, lookAfter: true,
                                            screenshot: arguments["screenshot"] as? Bool ?? false)
            var text = outcome.log.joined(separator: "\n")
            if let screen = outcome.screen { text += "\n\n" + ObservationFormatter.format(screen) }
            return result(text: text, screen: outcome.screen, isError: outcome.log.contains { $0.hasPrefix("failed:") || $0.hasPrefix("invalid:") })
        case "run_task":
            guard let instruction = arguments["instruction"] as? String, !instruction.isEmpty else {
                return result(text: "run_task needs `instruction`.", isError: true)
            }
            var taskSettings = settings
            if let model = arguments["model"] as? String, !model.isEmpty { taskSettings.model = model }
            var transcript: [String] = []
            let status = await DryRun.run(task: instruction, settings: taskSettings, perception: perception,
                                          act: !(arguments["dry_run"] as? Bool ?? false),
                                          approves: arguments["approve_confirmations"] as? Bool ?? false,
                                          emit: { transcript.append($0) })
            return result(text: transcript.joined(separator: "\n"), isError: status != 0)
        default:
            return result(text: "Unknown tool: \(name)", isError: true)
        }
    }

    private func result(text: String, screen: ScreenObservation? = nil, isError: Bool = false) -> [String: Any] {
        var content: [[String: Any]] = [["type": "text", "text": text]]
        if let jpeg = screen?.screenshotJPEG {
            content.append(["type": "image", "data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"])
        }
        return ["content": content, "isError": isError]
    }
}
