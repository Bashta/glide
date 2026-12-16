import CoreGraphics
import Foundation

/// A safety net that doesn't depend on the model: the prompt asks for `confirm` right before
/// anything outward-facing or destructive, and when that line is missing the agent loop asks the
/// user itself. Covers clicking a Send / Delete / Buy-style button, ⌘Return (send or submit in most
/// apps), ⇧⌘D in Mail, and Return or a `\n` in a messaging app, where Return sends.
///
/// Labels are matched in English only; this backs up the model's own `confirm`, it doesn't replace it.
///
/// A model-written `confirm` right before the risky command waives the gate's own question only when
/// it names the same step (see `covers`): otherwise an injected `confirm "Open settings?"` followed by
/// a click on "Delete account" would get the harmless text approved and the deletion run unasked.
enum RiskGate {

    /// A question for the user, and the words a model-written `confirm` must contain to stand in for it.
    struct RiskQuestion: Equatable {
        var text: String
        /// Every one of these words must appear in the confirm. Empty: no confirm can stand in for it.
        var waiverWords: Set<String>
    }

    /// The question to ask before `action`, or nil when it needs no approval.
    static func question(for action: Action, screen: ScreenObservation?, openedApp: String?) -> String? {
        riskQuestion(for: action, screen: screen, openedApp: openedApp)?.text
    }

    /// The question to ask before `action`, with what a model-written `confirm` must say to cover it.
    /// - Parameters:
    ///   - screen: The observation the model is acting on (element ids refer to it).
    ///   - openedApp: The target of an `open` earlier in the same batch: later keys and typing
    ///     probably go to that app rather than the one on `screen`.
    static func riskQuestion(for action: Action, screen: ScreenObservation?, openedApp: String?) -> RiskQuestion? {
        let appName = openedApp ?? screen?.appName ?? "the app"
        switch action {
        case let .click(target, button, _, _):
            guard button == .left, let screen, let element = element(at: target, in: screen) else { return nil }
            if let label = riskyLabel(element) {
                return RiskQuestion(text: "Click “\(label)” in \(screen.appName)?", waiverWords: waiverWords(label))
            }
            if let warning = confirmsWarning(element, in: screen) {
                return RiskQuestion(text: "Click “\(ObservationFormatter.clean(element.label, max: 40))” in \(screen.appName)? The screen says “\(warning)”.",
                                    waiverWords: [])
            }
            return nil

        case let .drag(_, to):
            guard let screen, let element = element(at: to, in: screen, roles: nil),
                  isTrash(element.label) else { return nil }
            return RiskQuestion(text: "Drag to “\(ObservationFormatter.clean(element.label, max: 40))” in \(screen.appName)? It deletes what you drop.",
                                waiverWords: [])

        case let .type(text), let .set(_, text):
            if let command = dangerousShellText(text) {
                return RiskQuestion(text: "Type “\(command.truncatedForDisplay(40))” in \(appName)? It can change or delete files.",
                                    waiverWords: [])
            }
            guard text.contains(where: \.isNewline), isMessagingApp(screen: screen, openedApp: openedApp) else { return nil }
            return RiskQuestion(text: "Type “\(text.truncatedForDisplay(40))” in \(appName)? Return sends the message.",
                                waiverWords: ["send"])

        case let .key(combos):
            // Return or Space on a focused Send / Delete button presses it.
            if let screen, openedApp == nil,
               combos.contains(where: { ["return", "keypadenter", "space"].contains($0.key) && $0.modifiers.isEmpty }),
               let focused = screen.elements.first(where: \.focused), let label = riskyLabel(focused) {
                return RiskQuestion(text: "Press “\(label)” in \(screen.appName)? It's the focused button.",
                                    waiverWords: waiverWords(label))
            }
            for combo in combos where combo.key == "return" || combo.key == "keypadenter" {
                let modifiers = Set(combo.modifiers)
                if modifiers.contains(.command) || modifiers.contains(.control) {
                    let shortcut = KeyCombo(modifiers: combo.modifiers, key: "Return").displayName
                    return RiskQuestion(text: "Press \(shortcut) in \(appName)? It usually sends or submits.", waiverWords: ["send"])
                }
                if modifiers.isDisjoint(with: [.shift, .option]), isMessagingApp(screen: screen, openedApp: openedApp) {
                    return RiskQuestion(text: "Press Return in \(appName)? It sends the message.", waiverWords: ["send"])
                }
            }
            let inMail = openedApp.map { normalizedAppName($0) == "mail" } ?? (screen?.bundleID == "com.apple.mail")
            if inMail, combos.contains(where: { $0.key == "d" && Set($0.modifiers) == [.command, .shift] }) {
                return RiskQuestion(text: "Send the message (⇧⌘D)?", waiverWords: ["send"])
            }
            return nil

        default:
            return nil
        }
    }

    // MARK: Model-written confirms

    /// Small words a confirm may leave out ("Delete account" is covered by "Delete my account?").
    private static let waiverStopwords: Set<String> = ["to", "the", "a", "an", "your", "my", "now", "this", "it"]

    /// The words of a risky label a confirm must repeat: all of them but the stopwords.
    static func waiverWords(_ label: String) -> Set<String> {
        Set(words(label)).subtracting(waiverStopwords)
    }

    /// Whether a model-written `confirm` names the same step as the gate's question, so asking again
    /// would be redundant. A wrong "no" costs one extra prompt; a wrong "yes" skips a safety question,
    /// so this matches the target's own words rather than synonyms ("Remove this notification?" does
    /// not cover "Delete account", and "Delete the draft?" doesn't either).
    static func covers(_ confirmText: String, _ question: RiskQuestion) -> Bool {
        !question.waiverWords.isEmpty && Set(words(confirmText)).isSuperset(of: question.waiverWords)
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

    /// The element a click lands on: by id, or the smallest element of `roles` (any role for nil) under a point.
    static func element(at target: Target, in screen: ScreenObservation,
                        roles: Set<String>? = committingRoles) -> UIElementInfo? {
        switch target {
        case let .element(id):
            return screen.elements.first { $0.id == id }
        case let .point(canvasPoint):
            let point = screen.canvas.toScreen(canvasPoint)
            return screen.elements
                .filter { (roles?.contains($0.role) ?? true) && $0.frame.contains(point) }
                .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        }
    }

    /// The words of a label, lowercased, with invisible characters removed ("Se\u{200B}nd" is "send").
    static func words(_ label: String) -> [String] {
        let visible = String(String.UnicodeScalarView(label.unicodeScalars.filter { $0.properties.generalCategory != .format }))
        return visible.lowercased().split { !$0.isLetter }.map(String.init)
    }

    /// The element's label (cleaned for display) when clicking it looks outward-facing or destructive.
    static func riskyLabel(_ element: UIElementInfo) -> String? {
        guard committingRoles.contains(element.role), !element.isTextInput else { return nil }
        let words = words(element.label)
        // Short labels only: a long link text that merely mentions "delete" is not a Delete button.
        guard !words.isEmpty, words.count <= 4, riskyPhrases.contains(where: { words.starts(with: $0) }) else { return nil }
        return ObservationFormatter.clean(element.label, max: 40)
    }

    // MARK: Confirmation dialogs

    /// Generic confirm buttons: harmless alone, risky when they answer a warning.
    private static let confirmLabels: Set<String> = ["ok", "yes", "continue", "confirm", "proceed", "agree", "allow", "i understand"]

    /// Phrases of a warning that a confirm button would accept.
    private static let warningPhrases = [
        "delete", "erase", "permanently", "cannot be undone", "can't be undone", "can not be undone",
        "remove", "discard", "overwrite", "replace the existing", "will be lost", "send", "purchase", "pay",
        "empty the trash", "uninstall", "factory reset", "sign out", "log out",
    ]

    /// The warning text on screen when `element` is a generic confirm button ("OK", "Yes") and a visible text
    /// warns of deleting, sending or paying. (The text may be elsewhere on the screen: asking once too often
    /// is cheaper than confirming a deletion unasked.)
    static func confirmsWarning(_ element: UIElementInfo, in screen: ScreenObservation) -> String? {
        guard committingRoles.contains(element.role), !element.isTextInput,
              confirmLabels.contains(words(element.label).joined(separator: " ")) else { return nil }
        let texts = screen.elements.filter { $0.role == "AXStaticText" || $0.role == "AXHeading" }
            .map { ObservationFormatter.clean([$0.label, $0.value ?? ""].joined(separator: " "), max: 200) }
            + [screen.windowTitle ?? ""]
        for text in texts {
            let lowered = text.lowercased()
            let warns = warningPhrases.contains { phrase in
                lowered.range(of: "\\b" + NSRegularExpression.escapedPattern(for: phrase) + "\\b", options: .regularExpression) != nil
            }
            if warns {
                return text.trimmingCharacters(in: .whitespaces).truncatedForDisplay(60)
            }
        }
        return nil
    }

    // MARK: Trash

    static func isTrash(_ label: String) -> Bool {
        let w = words(label)
        return w.contains("trash") || w.contains("bin") || w.contains("delete")
    }

    // MARK: Shell commands

    /// Typed text that runs a command able to change or delete files: `sudo`, `rm -r`/`-f`, piping a download
    /// into a shell, disk erasing, `chmod -R`, … Returns the matching command.
    static func dangerousShellText(_ text: String) -> String? {
        let patterns = [
            #"(^|[\s;&|(])sudo\s"#, #"(^|[\s;&|(])rm\s+-[a-zA-Z]*[rf]"#, #"(curl|wget)[^\n|]*\|\s*(sudo\s+)?(ba|z)?sh\b"#,
            #"(^|[\s;&|(])mkfs"#, #"diskutil\s+(erase|partition|zero)"#, #"(^|[\s;&|(])dd\s+if="#,
            #"chmod\s+-R\s"#, #"chown\s+-R\s"#, #":\(\)\s*\{"#, #"git\s+push\s+(-f|--force)"#,
        ]
        for pattern in patterns {
            if let match = text.range(of: pattern, options: .regularExpression) {
                // The match may begin with the whitespace before the command.
                let start = text[match].firstIndex { !$0.isWhitespace } ?? match.lowerBound
                let range = start..<match.upperBound
                let lineStart = text[..<range.lowerBound].lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
                let lineEnd = text[range.lowerBound...].firstIndex(where: \.isNewline) ?? text.endIndex
                return String(text[lineStart..<lineEnd]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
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

/// Checks the executor runs on an element right before acting on it.
public enum ElementCheck {
    /// Whether an element's label changed in a way that matters for safety between the observation the model
    /// acted on and now: one of the labels is a Send / Delete-style one and the other isn't, or they start with
    /// different words ("Cancel" became "Delete", "Save" became "Send"). Cosmetic changes ("Send" vs
    /// "Send message") and changes between harmless labels don't count.
    public static func labelChangeMatters(role: String, old: String, new: String) -> Bool {
        let oldWords = RiskGate.words(old)
        let newWords = RiskGate.words(new)
        guard !oldWords.isEmpty, !newWords.isEmpty, oldWords != newWords else { return false }
        let oldRisky = RiskGate.riskyLabel(UIElementInfo(id: 0, role: role, label: old, frame: .zero)) != nil
        let newRisky = RiskGate.riskyLabel(UIElementInfo(id: 0, role: role, label: new, frame: .zero)) != nil
        if oldRisky != newRisky { return true }
        return oldRisky && newRisky && oldWords.first != newWords.first
    }
}

/// Which approvals cover typing into a password field.
public enum PasswordCheck {
    /// Whether an approved `confirm` covers the executor's password-field prompt for the next command:
    /// only when it says it is about a password. The gate's own questions never do, and neither does a
    /// generic "Fill in the form?".
    public static func confirmCovers(_ message: String) -> Bool {
        let words = Set(RiskGate.words(message))
        return words.contains("password") || words.contains("passcode") || words.contains("passwords")
    }
}
