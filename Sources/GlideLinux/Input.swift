import CVirtualPointer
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

    /// The modifier names `wtype -M` takes. `cmd` means the platform's shortcut key, which is Ctrl here: the
    /// core's own shortcuts (instant commands such as "new tab") and a model's Mac habits then do the right
    /// thing. Super is the window manager's key and is not sent.
    static func modifierName(_ modifier: KeyModifier) -> String? {
        switch modifier {
        case .command: return "ctrl"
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

    /// The virtual pointer, opened on first use; nil when the compositor doesn't offer one.
    private static let pointer: OpaquePointer? = glide_pointer_open()

    static var canScroll: Bool { pointer != nil }

    /// Linux button codes.
    private static func buttonCode(_ button: MouseButton) -> Int {
        switch button {
        case .left: return 272
        case .right: return 273
        case .middle: return 274
        }
    }

    private static func setButton(_ button: MouseButton, pressed: Bool) -> Bool {
        if let pointer {
            glide_pointer_button(pointer, UInt32(buttonCode(button)), pressed)
            return true
        }
        return Hyprland.setButton(buttonCode(button), pressed: pressed, modifiers: "")
    }

    /// Holds modifier keys down around `body` (a ctrl-click, a shift-drag). A virtual keyboard's keys are
    /// released when its client exits, so one `wtype` stays alive holding them while `body` runs.
    private static func holding(_ modifiers: [KeyModifier], for duration: TimeInterval, _ body: () -> String?) -> String? {
        let names = modifiers.compactMap(modifierName)
        guard !names.isEmpty else { return body() }
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        holder.arguments = ["wtype"] + names.flatMap { ["-M", $0] } + ["-s", String(Int(duration * 1000))]
            + names.reversed().flatMap { ["-m", $0] }
        holder.standardOutput = FileHandle.nullDevice
        holder.standardError = FileHandle.nullDevice
        do { try holder.run() } catch { return "wtype isn't installed" }
        Thread.sleep(forTimeInterval: 0.08)
        let result = body()
        holder.waitUntilExit()
        return result
    }

    /// Moves the pointer to `point` (layout coordinates) and clicks there. Returns an error message, or nil.
    static func click(at point: CGPoint, button: MouseButton, count: Int, modifiers: [KeyModifier]) -> String? {
        guard Hyprland.moveCursor(to: point) else { return "the pointer couldn't be moved" }
        Thread.sleep(forTimeInterval: 0.03)
        return holding(modifiers, for: 0.25 + 0.12 * Double(max(1, count))) {
            for index in 0..<max(1, count) {
                if index > 0 { Thread.sleep(forTimeInterval: 0.06) }
                guard setButton(button, pressed: true) else { return "the click was refused" }
                Thread.sleep(forTimeInterval: 0.03)
                guard setButton(button, pressed: false) else { return "the click was refused" }
            }
            return nil
        }
    }

    /// Presses the left button at `start`, moves to `end` in steps an app can follow, and releases.
    static func drag(from start: CGPoint, to end: CGPoint) -> String? {
        guard Hyprland.moveCursor(to: start) else { return "the pointer couldn't be moved" }
        Thread.sleep(forTimeInterval: 0.05)
        guard setButton(.left, pressed: true) else { return "the button press was refused" }
        Thread.sleep(forTimeInterval: 0.08)
        let steps = 12
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            Hyprland.moveCursor(to: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
            Thread.sleep(forTimeInterval: 0.015)
        }
        Thread.sleep(forTimeInterval: 0.08)
        guard setButton(.left, pressed: false) else { return "the button release was refused" }
        return nil
    }

    /// Turns the wheel where the pointer is (after moving it to `point`, when given). `dy > 0` scrolls down.
    /// Lines are turned into wheel notches at three lines a notch, the usual setting.
    static func scroll(at point: CGPoint?, dx: Int, dy: Int) -> String? {
        guard let pointer else { return "this compositor has no virtual pointer, so the wheel can't be turned" }
        if let point {
            guard Hyprland.moveCursor(to: point) else { return "the pointer couldn't be moved" }
            Thread.sleep(forTimeInterval: 0.03)
        }
        func notches(_ lines: Int) -> Int32 {
            lines == 0 ? 0 : Int32((lines < 0 ? -1 : 1) * max(1, Int((Double(abs(lines)) / 3).rounded())))
        }
        glide_pointer_scroll(pointer, false, notches(dy))
        glide_pointer_scroll(pointer, true, notches(dx))
        return nil
    }
}
