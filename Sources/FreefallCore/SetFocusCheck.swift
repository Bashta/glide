import Foundation

/// Decides whether `set` may select all and type: the keyboard focus must be on the target.
///
/// `set` clicks the target, presses ⌘A and types. If the click lands on a label, padding or a
/// page that is still loading, focus stays where it was (often a document), and ⌘A plus typing
/// replaces the whole document. So `set` refuses targets that can't take text, and before ⌘A
/// checks that focus really landed on the target.
public enum SetFocusCheck {
    /// How the focused element relates to the target element.
    public enum FocusRelation: Equatable, Sendable {
        /// The very same element.
        case same
        /// One sits inside the other, a few parents up (a combo box and its inner text field).
        case related
        /// A known element that is neither.
        case different
        /// No focused element could be read (the app reports none, or didn't answer).
        case unknown
    }

    public enum Decision: Equatable, Sendable {
        case proceed
        /// Focus hasn't landed yet: read it again.
        case wait
        /// Nothing may be typed; the message is feedback for the model.
        case refuse(String)
    }

    /// Interactive roles that never take text. Everything else passes the preflight, including
    /// date fields, table cells and unknown or empty roles, because those can be valid targets.
    static let nonTextRoles: Set<String> = [
        "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXMenuItem", "AXMenuBarItem", "AXTab", "AXSwitch", "AXToggle", "AXDisclosureTriangle",
        "AXSlider", "AXIncrementor", "AXStepper", "AXColorWell", "AXStaticText", "AXImage",
    ]

    /// Focus on one of these after a click means the click missed the field: ⌘A would select the
    /// whole page, list or document, and typed letters could fire a web page's shortcuts.
    static let containerRoles: Set<String> = [
        "AXWebArea", "AXList", "AXOutline", "AXTable", "AXBrowser", "AXScrollArea",
    ]

    /// A refusal when element `#id` has a role that never takes text, checked before anything
    /// moves; nil when `set` may go ahead.
    public static func preflight(targetRole: String?, id: Int) -> String? {
        guard let role = targetRole, nonTextRoles.contains(role) else { return nil }
        let name = displayName(role)
        return "#\(id) is \(article(for: name)) \(name), not a text field; nothing was typed"
    }

    /// Whether the focus reading shows the target has the keyboard: the same element, or a
    /// related one that isn't a whole page, list or scroll area (a click into a web field can
    /// leave focus on the page around it for a moment).
    public static func focusLanded(focusedRole: String?, relation: FocusRelation) -> Bool {
        switch relation {
        case .same: return true
        case .related: return !isContainer(focusedRole)
        case .different, .unknown: return false
        }
    }

    /// The decision after clicking the target, for one focus reading.
    ///
    /// - Element targets: the focus must be the target or related to it. Another element waits
    ///   until the deadline (Chrome briefly reports the page as focused right after a click),
    ///   then refuses. An unknown focus proceeds, as before, because some apps (Electron) report
    ///   no focus at all.
    /// - Point targets: there is no element to compare with, so only a focused page, list, scroll
    ///   area or non-text control waits and then refuses; anything else, or no reading, proceeds.
    public static func decide(targetIsElement: Bool, focusedRole: String?, relation: FocusRelation,
                              deadlinePassed: Bool, targetName: String) -> Decision {
        let blocked: Bool
        if targetIsElement {
            blocked = relation != .unknown && !focusLanded(focusedRole: focusedRole, relation: relation)
        } else {
            blocked = isContainer(focusedRole) || focusedRole.map(nonTextRoles.contains) == true
        }
        guard blocked else { return .proceed }
        guard deadlinePassed else { return .wait }
        let place = focusedRole.map { role -> String in
            let name = displayName(role)
            return "\(article(for: name)) \(name)"
        } ?? "another element"
        return .refuse("\(targetName) did not take keyboard focus (focus is in \(place)); nothing was typed. "
                       + "Look again or click it first")
    }

    private static func isContainer(_ role: String?) -> Bool {
        role.map(containerRoles.contains) ?? false
    }

    /// The element list's short role name, except static text reads as "label".
    private static func displayName(_ role: String) -> String {
        role == "AXStaticText" ? "label" : ObservationFormatter.roleName(role)
    }

    private static func article(for word: String) -> String {
        guard let first = word.lowercased().first else { return "a" }
        return "aeiou".contains(first) ? "an" : "a"
    }
}

/// Decides whether ⌘L put the focus in the browser's address bar, so a URL plus Return can be
/// typed there. Anything else (a web page's own field, no reading, a different app) means the
/// page opens in a new tab instead: a duplicate tab is better than typing a URL into a page.
public enum AddressBarCheck {
    /// Roles an address bar has in the supported browsers.
    public static let roles: Set<String> = ["AXTextField", "AXComboBox"]

    /// `inWebArea` is nil when the parent walk couldn't finish (a read failed or it went too
    /// deep); that counts as "maybe inside a page".
    public static func accepts(role: String?, inWebArea: Bool?, pidMatches: Bool) -> Bool {
        guard let role, roles.contains(role), pidMatches else { return false }
        return inWebArea == false
    }
}
