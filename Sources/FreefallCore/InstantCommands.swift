import Foundation

/// Requests simple enough to run without asking the model: "open Safari", "scroll down", "new tab".
/// They still go through the risk gate and the executor's own checks. Anything this grammar doesn't
/// recognize exactly, or an `open` that fails, goes to the model as usual.
public enum InstantCommands {

    /// The commands for `instruction`, or nil when it needs the model.
    public static func actions(for instruction: String) -> [Action]? {
        let text = normalized(instruction)
        guard !text.isEmpty, text.count <= 60 else { return nil }
        if let keys = shortcuts[text] { return [.key([keys])] }
        if let scroll = scroll(text) { return [scroll] }
        if let open = open(text, original: instruction) { return [open] }
        return nil
    }

    // MARK: Grammar

    private static let shortcuts: [String: KeyCombo] = [
        "new tab": KeyCombo(modifiers: [.command], key: "t"),
        "open a new tab": KeyCombo(modifiers: [.command], key: "t"),
        "open new tab": KeyCombo(modifiers: [.command], key: "t"),
        "close tab": KeyCombo(modifiers: [.command], key: "w"),
        "close this tab": KeyCombo(modifiers: [.command], key: "w"),
        "close the tab": KeyCombo(modifiers: [.command], key: "w"),
        "new window": KeyCombo(modifiers: [.command], key: "n"),
        "open a new window": KeyCombo(modifiers: [.command], key: "n"),
        "reopen closed tab": KeyCombo(modifiers: [.command, .shift], key: "t"),
        "reload": KeyCombo(modifiers: [.command], key: "r"),
        "reload the page": KeyCombo(modifiers: [.command], key: "r"),
        "refresh": KeyCombo(modifiers: [.command], key: "r"),
        "refresh the page": KeyCombo(modifiers: [.command], key: "r"),
        "undo": KeyCombo(modifiers: [.command], key: "z"),
        "redo": KeyCombo(modifiers: [.command, .shift], key: "z"),
        "copy": KeyCombo(modifiers: [.command], key: "c"),
        "copy that": KeyCombo(modifiers: [.command], key: "c"),
        "paste": KeyCombo(modifiers: [.command], key: "v"),
        "paste it": KeyCombo(modifiers: [.command], key: "v"),
        "select all": KeyCombo(modifiers: [.command], key: "a"),
        "save": KeyCombo(modifiers: [.command], key: "s"),
        "save it": KeyCombo(modifiers: [.command], key: "s"),
        "find": KeyCombo(modifiers: [.command], key: "f"),
        "zoom in": KeyCombo(modifiers: [.command], key: "="),
        "zoom out": KeyCombo(modifiers: [.command], key: "-"),
        "next tab": KeyCombo(modifiers: [.command, .shift], key: "]"),
        "previous tab": KeyCombo(modifiers: [.command, .shift], key: "["),
    ]

    private static func scroll(_ text: String) -> Action? {
        let amounts: [String: Int] = ["": 5, " a bit": 2, " a little": 2, " a lot": 15, " more": 5]
        for (direction, sign) in [("down", 1), ("up", -1)] {
            for (suffix, lines) in amounts where text == "scroll \(direction)\(suffix)" {
                return .scroll(nil, dx: 0, dy: sign * lines)
            }
        }
        return nil
    }

    /// "open Safari", "launch Notes", "switch to Slack", "go to github.com". Only a short name or address:
    /// "open the settings", "open Safari and search for…" or "open my last email" need the model.
    private static func open(_ text: String, original: String) -> Action? {
        let verbs = ["open ", "launch ", "start ", "switch to ", "go to ", "open up "]
        guard let verb = verbs.filter({ text.hasPrefix($0) }).max(by: { $0.count < $1.count }) else { return nil }
        let target = String(text.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
        let words = target.split(separator: " ")
        guard !target.isEmpty, words.count <= 3 else { return nil }
        let looksLikeAddress = isAddress(target)
        if verb == "go to " && !looksLikeAddress { return nil } // "go to settings" is a place inside an app
        if !looksLikeAddress {
            let blocked: Set<Substring> = ["the", "my", "a", "an", "this", "that", "it", "new", "and", "then", "in", "on",
                                           "with", "for", "to", "from", "of", "all", "last", "latest", "first", "next",
                                           "previous", "settings", "preferences", "file", "folder", "tab", "window", "email",
                                           "message", "link", "page", "document"]
            guard words.allSatisfy({ !blocked.contains($0) }),
                  target.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "." }) else { return nil }
        }
        // The user's own spelling (the app name's case matters for display, not for launching).
        let originalTrimmed = stripPunctuation(original.trimmingCharacters(in: .whitespacesAndNewlines))
        let originalTarget = originalTrimmed.count >= target.count ? String(originalTrimmed.suffix(target.count)) : target
        return .open(originalTarget.lowercased() == target ? originalTarget : target)
    }

    private static func isAddress(_ target: String) -> Bool {
        guard !target.contains(" ") else { return false }
        if target.hasPrefix("http://") || target.hasPrefix("https://") { return true }
        let parts = target.split(separator: ".")
        guard parts.count >= 2, let tld = parts.last, (2...6).contains(tld.count), tld.allSatisfy(\.isLetter) else { return false }
        return parts.allSatisfy { !$0.isEmpty }
    }

    // MARK: Normalizing

    static func normalized(_ instruction: String) -> String {
        var t = stripPunctuation(instruction.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased()
        for prefix in ["please ", "can you ", "could you ", "hey freefall ", "freefall "] where t.hasPrefix(prefix) {
            t.removeFirst(prefix.count)
        }
        for suffix in [" please", " for me"] where t.hasSuffix(suffix) {
            t.removeLast(suffix.count)
        }
        return t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func stripPunctuation(_ s: String) -> String {
        var t = s
        while let last = t.last, ".!?".contains(last) { t.removeLast() }
        return t
    }
}

/// Short tips about an app's quirks, shown to the model in the `<screen>` block while that app is in front.
/// Built in for common apps; `custom` (from the user's AppNotes.json, keyed by bundle id) adds to or
/// replaces them.
public enum AppNotes {
    public static let builtIn: [String: String] = [
        "com.apple.Safari": "⌘L focuses the address bar; ⌘T opens a tab; type a URL then Return to load it",
        "com.google.Chrome": "⌘L focuses the address bar; ⌘T opens a tab; type a URL then Return to load it",
        "company.thebrowser.Browser": "⌘L opens the command bar for URLs and search; ⌘T opens a new tab",
        "org.mozilla.firefox": "⌘L focuses the address bar; ⌘T opens a tab",
        "com.apple.finder": "⇧⌘G opens Go to Folder (type a path); ⌘⌫ moves the selection to the Trash (destructive); Return renames",
        "com.apple.mail": "⌘N starts a message; ⇧⌘D sends it (needs confirmation); the To field takes Return between addresses",
        "com.apple.MobileSMS": "Return sends a message; ⌘N starts a new conversation",
        "com.tinyspeck.slackmacgap": "⌘K jumps to a channel or person; Return sends a message; ⇧Return adds a line break",
        "com.hnc.Discord": "⌘K jumps to a channel or server; Return sends a message",
        "com.apple.Notes": "⌘N makes a note; the first line becomes its title",
        "com.apple.iCal": "⌘N makes an event; type a natural phrase like 'Lunch tomorrow at 1pm'",
        "com.apple.reminders": "⌘N adds a reminder to the selected list",
        "com.apple.Music": "Space plays or pauses; ⌘F searches the library",
        "com.spotify.client": "Space plays or pauses; ⌘L focuses search",
        "com.apple.systempreferences": "⌘F or the sidebar search field finds a setting by name",
        "com.apple.Terminal": "Return runs the typed command: check commands before sending Return",
        "com.googlecode.iterm2": "Return runs the typed command: check commands before sending Return",
        "com.microsoft.VSCode": "⇧⌘P opens the command palette; ⌘P opens a file by name",
        "com.apple.TextEdit": "⌘N makes a document; ⌘S saves",
    ]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var customNotes: [String: String] = [:]

    /// Notes from the user, keyed by bundle id. An empty string hides a built-in note.
    public static var custom: [String: String] {
        get { lock.withLock { customNotes } }
        set { lock.withLock { customNotes = newValue } }
    }

    public static func note(forBundleID bundleID: String?) -> String? {
        guard let bundleID else { return nil }
        let note = custom[bundleID] ?? builtIn[bundleID]
        return note?.isEmpty == false ? note : nil
    }

    /// Parses an AppNotes.json file: `{"com.apple.Safari": "…"}`. Invalid files give no notes.
    public static func parse(_ data: Data) -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
}
