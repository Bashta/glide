import CoreGraphics
import Foundation

/// A safety net that doesn't depend on the model: the prompt asks for `confirm` right before
/// anything outward-facing or destructive, and when that line is missing the agent loop asks the
/// user itself. Covers clicking a Send / Delete / Buy-style button, ⌘Return (send or submit in most
/// apps), ⇧⌘D in Mail, and Return or a `\n` in a messaging app, where Return sends.
///
/// Labels are matched in English only; this backs up the model's own `confirm`, it doesn't replace it.
enum RiskGate {

    /// The question to ask before `action`, or nil when it needs no approval.
    /// - Parameters:
    ///   - screen: The observation the model is acting on (element ids refer to it).
    ///   - openedApp: The target of an `open` earlier in the same batch: later keys and typing
    ///     probably go to that app rather than the one on `screen`.
    static func question(for action: Action, screen: ScreenObservation?, openedApp: String?) -> String? {
        let appName = openedApp ?? screen?.appName ?? "the app"
        switch action {
        case let .click(target, button, _, _):
            guard button == .left, let screen, let element = element(at: target, in: screen),
                  let label = riskyLabel(element) else { return nil }
            return "Click “\(label)” in \(screen.appName)?"

        case let .type(text), let .set(_, text):
            guard text.contains(where: \.isNewline), isMessagingApp(screen: screen, openedApp: openedApp) else { return nil }
            return "Type “\(text.truncatedForDisplay(40))” in \(appName)? Return sends the message."

        case let .key(combos):
            for combo in combos where combo.key == "return" || combo.key == "keypadenter" {
                let modifiers = Set(combo.modifiers)
                if modifiers.contains(.command) || modifiers.contains(.control) {
                    let shortcut = KeyCombo(modifiers: combo.modifiers, key: "Return").displayName
                    return "Press \(shortcut) in \(appName)? It usually sends or submits."
                }
                if modifiers.isDisjoint(with: [.shift, .option]), isMessagingApp(screen: screen, openedApp: openedApp) {
                    return "Press Return in \(appName)? It sends the message."
                }
            }
            let inMail = openedApp.map { normalizedAppName($0) == "mail" } ?? (screen?.bundleID == "com.apple.mail")
            if inMail, combos.contains(where: { $0.key == "d" && Set($0.modifiers) == [.command, .shift] }) {
                return "Send the message (⇧⌘D)?"
            }
            return nil

        default:
            return nil
        }
    }

    // MARK: Buttons

    /// Roles that commit something when clicked. Text fields are left out on purpose: a chat
    /// field's placeholder ("Send a message") is not a send button.
    private static let committingRoles: Set<String> = ["AXButton", "AXMenuItem", "AXMenuButton", "AXLink"]

    /// Label beginnings (whole words) of buttons that send, publish, pay or delete.
    private static let riskyPhrases: [[String]] = [
        ["send"], ["post"], ["publish"], ["submit"], ["reply"], ["tweet"],
        ["buy"], ["purchase"], ["pay"], ["place", "order"], ["place", "your", "order"], ["order", "now"],
        ["checkout"], ["check", "out"], ["proceed", "to", "checkout"], ["transfer"],
        ["delete"], ["remove"], ["erase"], ["discard"], ["empty", "trash"], ["empty", "bin"],
        ["move", "to", "trash"], ["move", "to", "bin"], ["uninstall"], ["sign", "out"], ["log", "out"],
    ]

    /// The element a click lands on: by id, or the smallest committing element under a point.
    static func element(at target: Target, in screen: ScreenObservation) -> UIElementInfo? {
        switch target {
        case let .element(id):
            return screen.elements.first { $0.id == id }
        case let .point(canvasPoint):
            let point = screen.canvas.toScreen(canvasPoint)
            return screen.elements
                .filter { committingRoles.contains($0.role) && $0.frame.contains(point) }
                .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        }
    }

    /// The element's label (cleaned for display) when clicking it looks outward-facing or destructive.
    static func riskyLabel(_ element: UIElementInfo) -> String? {
        guard committingRoles.contains(element.role), !element.isTextInput else { return nil }
        let words = element.label.lowercased().split { !$0.isLetter }.map(String.init)
        // Short labels only: a long link text that merely mentions "delete" is not a Delete button.
        guard !words.isEmpty, words.count <= 4, riskyPhrases.contains(where: { words.starts(with: $0) }) else { return nil }
        return ObservationFormatter.clean(element.label, max: 40)
    }

    // MARK: Messaging apps (Return sends)

    private static let messagingBundleIDs: Set<String> = [
        "com.apple.MobileSMS", "com.apple.iChat", "com.tinyspeck.slackmacgap", "com.hnc.Discord",
        "net.whatsapp.WhatsApp", "desktop.WhatsApp", "ru.keepcoder.Telegram", "org.telegram.desktop",
        "com.microsoft.teams", "com.microsoft.teams2", "org.whispersystems.signal-desktop",
        "com.facebook.archon.developerID", "jp.naver.line.mac", "com.tencent.xinWeChat", "com.skype.skype",
    ]

    private static let messagingAppNames: Set<String> = [
        "messages", "slack", "discord", "whatsapp", "telegram", "microsoft teams", "teams", "signal",
        "messenger", "line", "wechat", "skype",
    ]

    static func isMessagingApp(screen: ScreenObservation?, openedApp: String?) -> Bool {
        if let openedApp { return messagingAppNames.contains(normalizedAppName(openedApp)) }
        guard let screen else { return false }
        return screen.bundleID.map { messagingBundleIDs.contains($0) } ?? false
            || messagingAppNames.contains(normalizedAppName(screen.appName))
    }

    private static func normalizedAppName(_ name: String) -> String {
        var n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if n.hasSuffix(".app") { n.removeLast(4) }
        return n
    }
}
