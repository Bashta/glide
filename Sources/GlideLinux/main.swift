import Foundation
import GlideCore

// glide-linux: Glide's command line on Linux. For now it only looks at the screen.
//
//   glide-linux --observe [--class <window class>] [--whole-display] [--screenshot <file.jpg>]
//       Prints the <screen> block the model would be shown for the front window (or the first window of
//       the given class) and how long the look took.

setvbuf(stdout, nil, _IOLBF, 0)

var arguments = Array(CommandLine.arguments.dropFirst())

func flag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}

func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...index + 1)
    return value
}

guard Hyprland.isRunning else {
    print("glide-linux needs a running Hyprland session (HYPRLAND_INSTANCE_SIGNATURE isn't set).")
    exit(2)
}

if flag("--observe") {
    let perception = LinuxPerception()
    perception.sharesNumbering = true
    perception.windowClassOverride = option("--class")
    let wholeDisplay = flag("--whole-display")
    let screenshotPath = option("--screenshot")
    let observation = await perception.observe(includeScreenshot: screenshotPath != nil, wholeDisplay: wholeDisplay)
    print(ObservationFormatter.format(observation))
    print("\n\(observation.elements.count) elements in \(observation.captureMilliseconds) ms"
        + (observation.truncated ? " (cut short)" : ""))
    if let screenshotPath {
        if let jpeg = observation.screenshotJPEG {
            try jpeg.write(to: URL(fileURLWithPath: screenshotPath))
            print("screenshot: \(screenshotPath) (\(jpeg.count / 1024) KB, canvas \(Int(observation.canvas.size.width))x\(Int(observation.canvas.size.height)))")
        } else {
            print("screenshot: not available")
        }
    }
    exit(0)
}

/// Settings for the debug modes, from the command line.
func debugSettings() -> AgentSettings {
    var settings = AgentSettings()
    if let model = option("--model") { settings.model = model }
    if let path = option("--claude-path") {
        settings.claudePath = path
    } else if let found = Subprocess.run("sh", ["-c", "command -v claude"]), found.succeeded {
        // Whatever `claude` this shell would run, before the core's list of usual install places.
        settings.claudePath = found.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return settings
}

if let task = option("--dry-run") {
    let perception = LinuxPerception()
    perception.windowClassOverride = option("--class")
    var settings = debugSettings()
    settings.customInstructions = linuxNotes
    exit(await DryRun.run(task: task, settings: settings, perception: perception))
}

/// What the model must know about this backend that the prompt doesn't say.
let linuxNotes = """
    The window manager is Hyprland: there is no Dock and no global menu bar. The drawing commands (circle, arrow, \
    box, highlight, note, draw) are not available yet: describe the place with `say` instead.
    """

if let task = option("--run-task") {
    let perception = LinuxPerception()
    perception.windowClassOverride = option("--class")
    let approves = flag("--yes")
    var settings = debugSettings()
    settings.customInstructions = linuxNotes
    exit(await DryRun.run(task: task, settings: settings, perception: perception, act: true, approves: approves))
}

/// `--act` takes several commands on one line, separated by semicolons. A semicolon inside quotes is text.
func splitCommands(_ line: String) -> String {
    var result = ""
    var quoted = false
    var escaped = false
    for character in line {
        if escaped {
            escaped = false
        } else if character == "\\" {
            escaped = true
        } else if character == "\"" {
            quoted.toggle()
        } else if character == ";", !quoted {
            result.append("\n")
            continue
        }
        result.append(character)
    }
    return result
}

if let commands = option("--act") {
    let perception = LinuxPerception()
    perception.sharesNumbering = true
    perception.windowClassOverride = option("--class")
    let outcome = await DirectActions(perception: perception).run(splitCommands(commands),
                                                                  approves: flag("--yes"), lookAfter: true, screenshot: false)
    outcome.log.forEach { print($0) }
    if let screen = outcome.screen { print("\n" + ObservationFormatter.format(screen)) }
    exit(outcome.log.contains { $0.hasPrefix("failed:") } ? 1 : 0)
}

if flag("--stop") {
    exit(AskMode.stop() ? 0 : 1)
}

if flag("--ask") {
    var settings = debugSettings()
    settings.customInstructions = linuxNotes
    exit(await AskMode.run(settings: settings, instruction: arguments.first))
}

if flag("--mcp") {
    var settings = debugSettings()
    settings.customInstructions = linuxNotes
    await MCPServer(settings: settings).run()
    exit(0)
}

print("""
    usage: glide-linux --observe [--class <window class>] [--whole-display] [--screenshot <file.jpg>]
           glide-linux --dry-run "<task>" [--model <id>] [--claude-path <path>] [--class <window class>]
           glide-linux --run-task "<task>" [--yes] [--model <id>] [--claude-path <path>] [--class <window class>]
               --run-task really clicks and types. Confirmations are declined unless --yes is given.
           glide-linux --act "<command>; <command>" [--yes] [--class <window class>]
               Runs action-language commands directly (no model) and prints the screen afterwards.
           glide-linux --ask ["<task>"]      (bind this to a key)
               Asks for an instruction in a prompt, runs it on the front window and reports with notifications.
               Run again, or --stop, to stop a running task.
           glide-linux --mcp
               Serves the observe, act and run_task tools over the Model Context Protocol (stdio).
    """)
exit(2)
