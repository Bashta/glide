import CAtspi
import Foundation

/// One object in an app's accessibility tree, read through AT-SPI. Owns a reference to it.
///
/// Every property is a D-Bus call to the app, so read each once and keep the value. Calls are made from
/// `LinuxPerception`'s queue or the executor's, never concurrently.
final class Accessible: @unchecked Sendable {
    let raw: UnsafeMutablePointer<AtspiAccessible>

    init(owning raw: UnsafeMutablePointer<AtspiAccessible>) {
        self.raw = raw
    }

    deinit {
        g_object_unref(raw)
    }

    /// Connects to the accessibility bus. Safe to call more than once.
    static func start() {
        _ = started
    }

    private static let started: Bool = {
        atspi_init()
        // An app that stopped answering must not hold a look up: 250 ms a call, 1 s while an app starts.
        atspi_set_timeout(250, 1000)
        return true
    }()

    /// The root whose children are the running apps, or nil when there is no accessibility bus.
    static func desktop() -> Accessible? {
        start()
        return atspi_get_desktop(0).map(Accessible.init(owning:))
    }

    /// Names the same object across looks: its app's bus name and its path there.
    var identity: String {
        let object = raw.pointee.parent
        let bus = object.app.flatMap { $0.pointee.bus_name }.map { String(cString: $0) } ?? ""
        return bus + (object.path.map { String(cString: $0) } ?? "")
    }

    private static func take(_ string: UnsafeMutablePointer<gchar>?) -> String {
        guard let string else { return "" }
        defer { g_free(string) }
        return String(cString: string)
    }

    var name: String { Self.take(atspi_accessible_get_name(raw, nil)) }
    var summary: String { Self.take(atspi_accessible_get_description(raw, nil)) }
    /// AT-SPI's role name, e.g. "push button". Not translated.
    var roleName: String { Self.take(atspi_accessible_get_role_name(raw, nil)) }
    var processID: Int32 { Int32(truncatingIfNeeded: atspi_accessible_get_process_id(raw, nil)) }
    var childCount: Int { max(0, Int(atspi_accessible_get_child_count(raw, nil))) }

    func child(at index: Int) -> Accessible? {
        atspi_accessible_get_child_at_index(raw, gint(index), nil).map(Accessible.init(owning:))
    }

    struct States {
        var showing = false
        var enabled = false
        var focused = false
        var selected = false
        var checked = false
        var pressed = false
        var editable = false
        var multiLine = false
        var active = false
    }

    var states: States {
        guard let set = atspi_accessible_get_state_set(raw) else { return States() }
        defer { g_object_unref(set) }
        func has(_ state: AtspiStateType) -> Bool { atspi_state_set_contains(set, state) != 0 }
        return States(showing: has(ATSPI_STATE_SHOWING) && has(ATSPI_STATE_VISIBLE),
                      // GTK 4 sets only "sensitive", Qt and Chromium set both.
                      enabled: has(ATSPI_STATE_ENABLED) || has(ATSPI_STATE_SENSITIVE),
                      focused: has(ATSPI_STATE_FOCUSED), selected: has(ATSPI_STATE_SELECTED),
                      checked: has(ATSPI_STATE_CHECKED), pressed: has(ATSPI_STATE_PRESSED),
                      editable: has(ATSPI_STATE_EDITABLE), multiLine: has(ATSPI_STATE_MULTI_LINE),
                      active: has(ATSPI_STATE_ACTIVE))
    }

    /// The object's rectangle relative to its top-level window, or nil when it has no place on screen.
    /// (On Wayland an app doesn't know where its window is, so screen-relative extents mean the same.)
    var frameInWindow: CGRect? {
        guard let component = atspi_accessible_get_component_iface(raw) else { return nil }
        defer { g_object_unref(component) }
        guard let rect = atspi_component_get_extents(component, ATSPI_COORD_TYPE_WINDOW, nil) else { return nil }
        defer { g_free(rect) }
        let r = rect.pointee
        guard r.width > 0, r.height > 0 else { return nil }
        return CGRect(x: Double(r.x), y: Double(r.y), width: Double(r.width), height: Double(r.height))
    }

    /// The object's text (a field's contents, a paragraph), cut to `limit` characters, with its full length.
    func text(limit: Int) -> (text: String, length: Int)? {
        guard let text = atspi_accessible_get_text_iface(raw) else { return nil }
        defer { g_object_unref(text) }
        let length = Int(atspi_text_get_character_count(text, nil))
        guard length > 0 else { return ("", 0) }
        return (Self.take(atspi_text_get_text(text, 0, gint(min(length, limit)), nil)), length)
    }

    /// A slider's or spinner's number.
    var numericValue: Double? {
        guard let value = atspi_accessible_get_value_iface(raw) else { return nil }
        defer { g_object_unref(value) }
        return atspi_value_get_current_value(value, nil)
    }

    var parent: Accessible? {
        atspi_accessible_get_parent(raw, nil).map(Accessible.init(owning:))
    }

    /// The names of the object's actions, lowercased, in order.
    private func actionNames(_ action: UnsafeMutablePointer<AtspiAction>) -> [String] {
        (0..<max(0, atspi_action_get_n_actions(action, nil))).map {
            Self.take(atspi_action_get_action_name(action, $0, nil)).lowercased()
        }
    }

    /// Action names that mean "what a click does", across GTK, Qt and Chromium.
    private static let pressNames = ["click", "press", "dodefault", "activate", "toggle", "jump", "open", "select",
                                     "check", "uncheck", "expand or contract"]

    /// Runs the first action with one of `names`. False when the object has none of them or it failed.
    func perform(anyOf names: [String]) -> Bool {
        guard let action = atspi_accessible_get_action_iface(raw) else { return false }
        defer { g_object_unref(action) }
        guard let index = actionNames(action).firstIndex(where: names.contains) else { return false }
        return atspi_action_do_action(action, gint(index), nil) != 0
    }

    /// Presses the object the way a click would, through its own action. False when it has no such action
    /// (a list row's only action may be "scroll to", which is not a click).
    func press() -> Bool {
        perform(anyOf: Self.pressNames)
    }

    /// Presses the object, or else the first thing inside it that can be pressed (a dropdown is a box around
    /// its button).
    func pressSelfOrDescendant(depth: Int = 0) -> Bool {
        if press() { return true }
        guard depth < 3 else { return false }
        for index in 0..<min(childCount, 6) {
            if let child = child(at: index), child.pressSelfOrDescendant(depth: depth + 1) { return true }
        }
        return false
    }

    /// Selects the object in its container (a row in a list), through the container's selection.
    func selectInParent() -> Bool {
        guard let parent, let selection = atspi_accessible_get_selection_iface(parent.raw) else { return false }
        defer { g_object_unref(selection) }
        let index = atspi_accessible_get_index_in_parent(raw, nil)
        return index >= 0 && atspi_selection_select_child(selection, index, nil) != 0
    }

    /// Runs the nearest enclosing "default.activate" action: what Return does in a list, which is how a
    /// dropdown takes the selected row.
    func activateEnclosingList() -> Bool {
        var node = parent
        for _ in 0..<6 {
            guard let current = node else { return false }
            if current.perform(anyOf: ["default.activate"]) { return true }
            node = current.parent
        }
        return false
    }

    func focus() -> Bool {
        guard let component = atspi_accessible_get_component_iface(raw) else { return false }
        defer { g_object_unref(component) }
        return atspi_component_grab_focus(component, nil) != 0
    }

    /// Replaces an editable text object's contents. False when it isn't editable through AT-SPI.
    func setText(_ text: String) -> Bool {
        guard let editable = atspi_accessible_get_editable_text_iface(raw) else { return false }
        defer { g_object_unref(editable) }
        return atspi_editable_text_set_text_contents(editable, text, nil) != 0
    }
}
