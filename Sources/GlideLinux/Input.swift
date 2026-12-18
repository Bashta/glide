import Foundation
import GlideCore

/// Keyboard and pointer input on a wlroots compositor: `wtype` types (virtual-keyboard protocol), Hyprland
/// moves the pointer and presses its buttons.
enum Input {
    static let canType = Subprocess.exists("wtype")

    /// Key names from the action language to XKB keysym names, for `wtype -k`.
    private static let keysyms: [String: String] = [
        "return": "Return", "enter": "Return", "keypadenter": "KP_Enter", "tab": "Tab", "space": "space",
        "delete": "BackSpace", "forwarddelete": "Delete", "escape": "Escape", "left": "Left", "right": "Right",
        "up": "Up", "down": "Down", "home": "Home", "end": "End", "pageup": "Page_Up", "pagedown": "Page_Down",
        "capslock": "Caps_Lock", "volumeup": "XF86AudioRaiseVolume", "volumedown": "XF86AudioLowerVolume",
        "mute": "XF86AudioMute", "help": "Help",
        "=": "equal", "-": "minus", ",": "comma", ".": "period", "/": "slash", ";": "semicolon", "'": "apostrophe",
        "[": "bracketleft", "]": "bracketright", "\\": "backslash", "`": "grave",
    ]

    static func keysym(for key: String) -> String? {
        if let name = keysyms[key] { return name }
        if key.count == 1, let c = key.first, c.isLetter || c.isNumber { return key }
        if key.hasPrefix("f"), let n = Int(key.dropFirst()), (1...24).contains(n) { return "F\(n)" }
        return nil
    }

    /// The modifier names `wtype -M` takes. `cmd` is the Super key, which Hyprland uses for its own shortcuts.
    static func modifierName(_ modifier: KeyModifier) -> String? {
        switch modifier {
        case .command: return "logo"
        case .shift: return "shift"
        case .option: return "alt"
        case .control: return "ctrl"
        case .function: return nil
        }
    }

    /// Presses one combination, `repeatCount` times. Returns an error message, or nil when it was sent.
    static func press(_ combo: KeyCombo) -> String? {
        guard let key = keysym(for: combo.key) else { return "there is no “\(combo.key)” key here" }
        let modifiers = combo.modifiers.compactMap(modifierName)
        var arguments: [String] = []
        for _ in 0..<combo.repeatCount {
            arguments += modifiers.flatMap { ["-M", $0] } + ["-k", key] + modifiers.reversed().flatMap { ["-m", $0] }
        }
        return run(arguments)
    }

    /// Types text into whatever has the keyboard. A newline presses Return and a tab presses Tab.
    static func type(_ text: String) -> String? {
        var arguments: [String] = []
        var pending = ""
        var failure: String?
        func flush() {
            guard !pending.isEmpty, failure == nil else { return }
            if pending.hasPrefix("-") {
                // `wtype` would read this as an option: send what is queued, then this piece through stdin.
                failure = run(arguments) ?? typeThroughStdin(pending)
                arguments = []
            } else {
                arguments.append(pending)
            }
            pending = ""
        }
        for character in text {
            if character == "\n" || character == "\t" {
                flush()
                arguments += ["-k", character == "\n" ? "Return" : "Tab"]
            } else {
                pending.append(character)
            }
        }
        flush()
        return failure ?? run(arguments)
    }

    private static func typeThroughStdin(_ text: String) -> String? {
        guard let result = Subprocess.run("wtype", ["-"], input: Data(text.utf8)) else { return "wtype isn't installed" }
        return result.succeeded ? nil : "the keyboard input was refused"
    }

    private static func run(_ arguments: [String]) -> String? {
        guard !arguments.isEmpty else { return nil }
        guard let result = Subprocess.run("wtype", arguments) else { return "wtype isn't installed" }
        return result.succeeded ? nil : "the keyboard input was refused"
    }

    /// Linux button codes, as Hyprland's `mouse:` keys name them.
    private static func buttonCode(_ button: MouseButton) -> Int {
        switch button {
        case .left: return 272
        case .right: return 273
        case .middle: return 274
        }
    }

    /// Moves the pointer to `point` (layout coordinates) and clicks there. Returns an error message, or nil.
    static func click(at point: CGPoint, button: MouseButton, count: Int, modifiers: [KeyModifier]) -> String? {
        guard Hyprland.moveCursor(to: point) else { return "the pointer couldn't be moved" }
        let mods = modifiers.compactMap(modifierName).map { $0 == "logo" ? "SUPER" : $0.uppercased() }.joined(separator: " ")
        for _ in 0..<max(1, count) {
            guard Hyprland.pressButton(buttonCode(button), modifiers: mods) else { return "the click was refused" }
            Thread.sleep(forTimeInterval: 0.04)
        }
        return nil
    }
}
