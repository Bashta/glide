import Foundation
import GlideCore

/// A window as Hyprland reports it. Frames are in the compositor's global layout coordinates (logical
/// pixels, origin at the top-left of the layout, y down), which is the screen space the Linux backend uses
/// everywhere `GlideCore` says "screen points".
struct HyprWindow {
    var address: String
    var pid: Int32
    var appClass: String
    var title: String
    var frame: CGRect
    var monitor: Int
    var workspace: Int
    var isXWayland: Bool

    init?(_ json: [String: Any]) {
        guard let address = json["address"] as? String,
              let at = json["at"] as? [Double], at.count == 2,
              let size = json["size"] as? [Double], size.count == 2 else { return nil }
        self.address = address
        pid = Int32(json["pid"] as? Int ?? 0)
        appClass = json["class"] as? String ?? ""
        title = json["title"] as? String ?? ""
        frame = CGRect(x: at[0], y: at[1], width: size[0], height: size[1])
        monitor = json["monitor"] as? Int ?? 0
        workspace = (json["workspace"] as? [String: Any])?["id"] as? Int ?? 0
        isXWayland = json["xwayland"] as? Bool ?? false
    }
}

struct HyprMonitor {
    var id: Int
    var name: String
    /// The monitor's place in the layout, in logical pixels.
    var frame: CGRect
    var scale: Double
    var isFocused: Bool
    var activeWorkspace: Int

    init?(_ json: [String: Any]) {
        guard let id = json["id"] as? Int, let width = json["width"] as? Double, let height = json["height"] as? Double
        else { return nil }
        self.id = id
        name = json["name"] as? String ?? ""
        scale = max(0.1, json["scale"] as? Double ?? 1)
        // A rotated monitor reports its panel's size; quarter turns swap the two.
        let turned = [1, 3, 5, 7].contains(json["transform"] as? Int ?? 0)
        let size = CGSize(width: (turned ? height : width) / scale, height: (turned ? width : height) / scale)
        frame = CGRect(x: json["x"] as? Double ?? 0, y: json["y"] as? Double ?? 0, width: size.width, height: size.height)
        isFocused = json["focused"] as? Bool ?? false
        activeWorkspace = (json["activeWorkspace"] as? [String: Any])?["id"] as? Int ?? 0
    }
}

/// Talks to Hyprland through `hyprctl`.
enum Hyprland {
    static var isRunning: Bool {
        ProcessInfo.processInfo.environment["HYPRLAND_INSTANCE_SIGNATURE"] != nil
    }

    private static func json(_ command: String) -> Any? {
        guard let result = Subprocess.run("hyprctl", ["-j", command]), result.succeeded else { return nil }
        return try? JSONSerialization.jsonObject(with: result.output)
    }

    static func activeWindow() -> HyprWindow? {
        (json("activewindow") as? [String: Any]).flatMap(HyprWindow.init)
    }

    static func windows() -> [HyprWindow] {
        (json("clients") as? [[String: Any]] ?? []).compactMap(HyprWindow.init)
    }

    static func monitors() -> [HyprMonitor] {
        (json("monitors") as? [[String: Any]] ?? []).compactMap(HyprMonitor.init)
    }

    static func cursor() -> CGPoint? {
        guard let position = json("cursorpos") as? [String: Any],
              let x = position["x"] as? Double, let y = position["y"] as? Double else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// Hyprland 0.55 and later are scripted in Lua (`hyprctl eval`); earlier ones take `hyprctl dispatch
    /// <name> <args>`. Asked once.
    private static let usesLua: Bool = {
        Subprocess.run("hyprctl", ["eval", "return 1"])?.text.contains("ok") == true
    }()

    /// Runs one dispatcher, written both ways. Returns false when Hyprland refused it.
    @discardableResult
    private static func dispatch(lua: String, classic: [String]) -> Bool {
        let arguments = usesLua ? ["eval", "hl.dispatch(\(lua))"] : ["dispatch"] + classic
        guard let result = Subprocess.run("hyprctl", arguments) else { return false }
        return result.succeeded && result.text.trimmingCharacters(in: .whitespacesAndNewlines) == "ok"
    }

    /// A string as a Lua (or shell-free) literal.
    private static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ") + "\""
    }

    /// Puts the pointer at a point in layout coordinates.
    @discardableResult
    static func moveCursor(to point: CGPoint) -> Bool {
        let x = Int(point.x.rounded()), y = Int(point.y.rounded())
        return dispatch(lua: "hl.dsp.cursor.move({ x = \(x), y = \(y) })", classic: ["movecursor", "\(x) \(y)"])
    }

    /// Brings a window to the front and gives it the keyboard.
    @discardableResult
    static func focus(_ window: HyprWindow) -> Bool {
        dispatch(lua: "hl.dsp.focus({ window = \(quoted("address:" + window.address)) })",
                 classic: ["focuswindow", "address:" + window.address])
    }

    /// Starts a command the way the compositor starts apps (detached from this process).
    @discardableResult
    static func launch(_ command: String) -> Bool {
        dispatch(lua: "hl.dsp.exec_cmd(\(quoted(command)))", classic: ["exec", command])
    }

    /// Presses and releases a pointer button (a Linux button code) where the pointer is.
    @discardableResult
    static func pressButton(_ code: Int, modifiers: String) -> Bool {
        let down = dispatch(lua: "hl.dsp.send_key_state({ mods = \(quoted(modifiers)), key = \"mouse:\(code)\", state = \"down\" })",
                            classic: ["sendkeystate", "\(modifiers),mouse:\(code),down,activewindow"])
        let up = dispatch(lua: "hl.dsp.send_key_state({ mods = \(quoted(modifiers)), key = \"mouse:\(code)\", state = \"up\" })",
                          classic: ["sendkeystate", "\(modifiers),mouse:\(code),up,activewindow"])
        return down && up
    }
}
