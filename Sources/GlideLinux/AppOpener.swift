import Foundation

/// `open "…"`: switches to a running app's window, starts an installed app, or opens a URL.
enum AppOpener {
    struct Result {
        /// The pid of the window brought to the front, when there is one.
        var pid: Int32?
        var error: String?
    }

    static func open(_ what: String) -> Result {
        let target = what.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return Result(error: "open needs an app name or a URL") }
        if let url = URL(string: target), let scheme = url.scheme?.lowercased(), ["http", "https", "file", "mailto"].contains(scheme) {
            guard Subprocess.run("xdg-open", [target])?.succeeded == true else { return Result(error: "couldn't open \(target)") }
            return Result()
        }
        if let window = runningWindow(named: target) {
            guard Hyprland.focus(window) else { return Result(error: "couldn't switch to \(target)") }
            return Result(pid: window.pid)
        }
        guard let entry = desktopEntry(named: target) else { return Result(error: "no app named “\(target)” is installed") }
        // The app may be running under a window class unlike its name ("Calculator" is omacalc).
        if let window = runningWindow(of: entry) {
            guard Hyprland.focus(window) else { return Result(error: "couldn't switch to \(entry.name)") }
            return Result(pid: window.pid)
        }
        guard Hyprland.launch(entry.command) else { return Result(error: "couldn't start \(entry.name)") }
        // Wait for its window, so the keys that follow go to the new app.
        for _ in 0..<40 {
            Thread.sleep(forTimeInterval: 0.1)
            if let window = runningWindow(named: target) ?? runningWindow(of: entry) {
                Hyprland.focus(window)
                return Result(pid: window.pid)
            }
        }
        return Result()
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// A window whose class or shown name matches `name` ("Chrome" matches "google-chrome").
    private static func runningWindow(named name: String) -> HyprWindow? {
        let wanted = normalized(name)
        guard !wanted.isEmpty else { return nil }
        let windows = Hyprland.windows()
        return windows.first { normalized(LinuxPerception.displayName(forClass: $0.appClass)) == wanted || normalized($0.appClass) == wanted }
            ?? windows.first { normalized($0.appClass).contains(wanted) }
    }

    struct Entry {
        var name: String
        var command: String
        /// What the app's windows may be classed as: the entry's file name, its StartupWMClass and its program.
        var windowClasses: [String] = []
    }

    /// A window of the app `entry` describes.
    private static func runningWindow(of entry: Entry) -> HyprWindow? {
        let classes = Set(entry.windowClasses.map(normalized).filter { !$0.isEmpty })
        return Hyprland.windows().first { classes.contains(normalized($0.appClass)) } ?? runningWindow(named: entry.name)
    }

    /// The installed app (a `.desktop` entry) called `name`, exactly or else by the start of its name.
    static func desktopEntry(named name: String) -> Entry? {
        let wanted = normalized(name)
        var partial: Entry?
        for directory in applicationDirectories() {
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: directory) else { continue }
            for file in files.sorted() where file.hasSuffix(".desktop") {
                guard let entry = parse(path: directory + "/" + file) else { continue }
                let entryName = normalized(entry.name)
                if entryName == wanted || normalized(String(file.dropLast(8))) == wanted { return entry }
                if partial == nil, entryName.hasPrefix(wanted) || entryName.hasSuffix(wanted) { partial = entry }
            }
        }
        return partial
    }

    private static func applicationDirectories() -> [String] {
        let environment = ProcessInfo.processInfo.environment
        let home = environment["XDG_DATA_HOME"] ?? NSHomeDirectory() + "/.local/share"
        let system = (environment["XDG_DATA_DIRS"] ?? "/usr/local/share:/usr/share").split(separator: ":").map(String.init)
        return ([home] + system).map { $0 + "/applications" }
    }

    /// Reads `Name` and `Exec` from the `[Desktop Entry]` group; hidden and non-application entries are skipped.
    static func parse(path: String) -> Entry? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var name: String?
        var exec: String?
        var wmClass: String?
        var inMainGroup = false
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("[") {
                inMainGroup = line == "[Desktop Entry]"
                continue
            }
            guard inMainGroup else { continue }
            if line.hasPrefix("Name="), name == nil { name = String(line.dropFirst(5)) }
            if line.hasPrefix("Exec="), exec == nil { exec = String(line.dropFirst(5)) }
            if line.hasPrefix("StartupWMClass="), wmClass == nil { wmClass = String(line.dropFirst(15)) }
            if line == "NoDisplay=true" || line == "Hidden=true" || line == "Type=Link" { return nil }
        }
        guard let name, let exec else { return nil }
        // Field codes (%U, %f, …) stand for files to open; there are none.
        let command = exec.split(separator: " ").filter { !($0.count == 2 && $0.hasPrefix("%")) }.joined(separator: " ")
        let file = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let program = command.split(separator: " ").first.map { URL(fileURLWithPath: String($0)).lastPathComponent } ?? ""
        return Entry(name: name, command: command, windowClasses: [file, wmClass ?? "", program])
    }
}
