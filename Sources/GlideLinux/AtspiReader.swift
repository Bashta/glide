import Foundation
import GlideCore

/// An element of the last look, with the object to act on.
struct PerceivedElement: @unchecked Sendable {
    var info: UIElementInfo
    var node: Accessible
}

struct TreeReading: Sendable {
    var elements: [PerceivedElement] = []
    /// The walk stopped early (time budget, visit cap or element cap).
    var truncated = false
    /// The app has an accessibility tree at all.
    var appFound = false
}

/// Walks the front window's accessibility tree and lists its controls in reading order.
///
/// The walk is bounded by a visit cap and a time budget, because each property read is a D-Bus call to the
/// app. Frames come back relative to the window (a Wayland app doesn't know where its window is), so they
/// are moved by the window's position as Hyprland reports it.
struct AtspiReader {
    private static let maxDepth = 30
    private static let maxVisits = 4000
    private static let maxElements = 220
    private static let maxStaticTexts = 80
    private static let valueLimit = 200
    /// Centers of two elements this close vertically are on the same line.
    private static let lineTolerance: CGFloat = 8

    private let window: HyprWindow
    private let deadline: Date
    private var visits = 0
    private var staticTexts = 0
    private var reading = TreeReading()
    /// The top-level object's own rectangle in window coordinates. Its origin is subtracted from every
    /// frame, for toolkits whose window object starts past (0,0) (client-side shadows).
    private var windowOrigin = CGPoint.zero
    private var windowSize = CGSize.zero

    static func read(window: HyprWindow, budget: TimeInterval) -> TreeReading {
        var reader = AtspiReader(window: window, deadline: Date().addingTimeInterval(budget))
        reader.run()
        return reader.reading
    }

    private init(window: HyprWindow, deadline: Date) {
        self.window = window
        self.deadline = deadline
    }

    private var exhausted: Bool {
        visits >= Self.maxVisits || Date() >= deadline
    }

    private mutating func run() {
        guard let app = Self.application(for: window), let top = Self.topLevel(of: app, matching: window) else { return }
        reading.appFound = true
        if let frame = top.frameInWindow {
            windowOrigin = frame.origin
            windowSize = frame.size
        } else {
            windowSize = window.frame.size
        }
        visit(top, depth: 0, layer: nil, parent: "")
        order()
    }

    // MARK: Finding the window

    /// The accessibility app that owns `window`: the one with its pid, else one named like its class.
    private static func application(for window: HyprWindow) -> Accessible? {
        guard let desktop = Accessible.desktop() else { return nil }
        var byName: Accessible?
        let wanted = window.appClass.lowercased()
        for index in 0..<desktop.childCount {
            guard let app = desktop.child(at: index) else { continue }
            if app.processID == window.pid, window.pid != 0 { return app }
            let name = app.name.lowercased()
            if byName == nil, !name.isEmpty, !wanted.isEmpty, wanted.contains(name) || name.contains(wanted) { byName = app }
        }
        return byName
    }

    /// The app's top-level object for `window`: the active one, else the one with its title, else the
    /// first that is showing.
    private static func topLevel(of app: Accessible, matching window: HyprWindow) -> Accessible? {
        var titled: Accessible?
        var showing: Accessible?
        for index in 0..<app.childCount {
            guard let top = app.child(at: index) else { continue }
            let states = top.states
            guard states.showing else { continue }
            if states.active { return top }
            if titled == nil, !window.title.isEmpty, top.name == window.title { titled = top }
            if showing == nil { showing = top }
        }
        return titled ?? showing
    }

    // MARK: Walking

    private mutating func visit(_ node: Accessible, depth: Int, layer: ElementLayer?, parent: String) {
        guard !exhausted else {
            reading.truncated = true
            return
        }
        visits += 1
        let states = node.states
        // Anything not showing hides its whole subtree (a collapsed panel, another tab's page).
        guard depth == 0 || states.showing else { return }
        let roleName = node.roleName
        let mapped = AtspiRoles.map(roleName, states: states, parent: parent)
        let layer = ElementLayers.layer(role: mapped.role, subrole: mapped.subrole, isFocusedWindow: true) ?? layer

        if depth > 0 {
            collect(node, mapped: mapped, states: states, layer: layer, isMenuBarItem: parent == "menu bar")
        }
        guard depth < Self.maxDepth, !AtspiRoles.leaf.contains(mapped.role) else { return }
        for index in 0..<node.childCount {
            guard let child = node.child(at: index) else { continue }
            visit(child, depth: depth + 1, layer: layer, parent: roleName)
            if exhausted { break }
        }
    }

    private mutating func collect(_ node: Accessible, mapped: AtspiRoles.Mapped, states: Accessible.States,
                                  layer: ElementLayer?, isMenuBarItem: Bool) {
        var role = mapped.role
        let isInteractive = AtspiRoles.interactive.contains(role)
        let isStructure = AtspiRoles.structure.contains(role)
        let isText = AtspiRoles.text.contains(role)
        guard isInteractive || isStructure || isText else { return }
        if isText, staticTexts >= Self.maxStaticTexts { return }
        guard let local = node.frameInWindow else { return }
        let inWindow = CGRect(x: local.minX - windowOrigin.x, y: local.minY - windowOrigin.y,
                              width: local.width, height: local.height)
        // Scrolled out of view, or in a part of the tree that isn't drawn.
        let bounds = CGRect(origin: .zero, size: windowSize).insetBy(dx: -1, dy: -1)
        guard bounds.contains(CGPoint(x: inWindow.midX, y: inWindow.midY)) else { return }

        var label = node.name
        var value: String?
        var valueLength: Int?
        if role == "AXSecureTextField" {
            // A password field's contents are never read.
        } else if UIElementInfo.textInputRoles.contains(role) {
            if let text = node.text(limit: Self.valueLimit) {
                if Self.isMasked(text.text) {
                    // GTK 4 gives a password entry the plain text role and masks what it holds.
                    role = "AXSecureTextField"
                } else {
                    value = text.text
                    valueLength = text.length
                }
            }
        } else if AtspiRoles.toggles.contains(role) {
            value = states.checked ? "1" : "0"
        } else if role == "AXSlider", let number = node.numericValue {
            value = number == number.rounded() ? String(Int(number)) : String(format: "%.2f", number)
        } else if isText, label.isEmpty {
            label = node.text(limit: Self.valueLimit)?.text ?? ""
        }
        if label.isEmpty { label = node.summary }
        if label.isEmpty, AtspiRoles.childLabel.contains(role) { label = Self.descendantLabel(of: node, depth: 0) }
        // Text and rows say nothing without words; an unnamed control can still be clicked.
        if label.isEmpty, !isInteractive { return }
        if isText { staticTexts += 1 }

        let frame = inWindow.offsetBy(dx: window.frame.minX, dy: window.frame.minY)
        let info = UIElementInfo(id: 0, role: role, subrole: mapped.subrole, label: label, value: value, frame: frame,
                                 enabled: states.enabled, focused: states.focused,
                                 selected: states.selected || (role == "AXButton" && (states.pressed || states.checked)),
                                 isMenuBarItem: isMenuBarItem, layer: layer, valueLength: valueLength)
        reading.elements.append(PerceivedElement(info: info, node: node))
    }

    /// True for the bullets a toolkit shows in place of a password.
    private static func isMasked(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { "●•*∙⬤".contains($0) }
    }

    /// The first name or text under an unlabeled control (a button holding a label, a row holding cells).
    private static func descendantLabel(of node: Accessible, depth: Int) -> String {
        guard depth < 3 else { return "" }
        for index in 0..<min(node.childCount, 8) {
            guard let child = node.child(at: index) else { continue }
            let name = child.name
            if !name.isEmpty { return name }
            if let text = child.text(limit: valueLimit)?.text, !text.isEmpty { return text }
            let deeper = descendantLabel(of: child, depth: depth + 1)
            if !deeper.isEmpty { return deeper }
        }
        return ""
    }

    // MARK: Ordering

    /// Cuts the list to the element cap (layers, the focused control and other controls first) and sorts it
    /// into reading order. `ElementNumbering` gives the ids.
    private mutating func order() {
        var kept = reading.elements
        if kept.count > Self.maxElements {
            reading.truncated = true
            func rank(_ e: PerceivedElement) -> Int {
                if e.info.layer != nil { return 0 }
                if e.info.focused { return 1 }
                if AtspiRoles.interactive.contains(e.info.role) { return 2 }
                return AtspiRoles.structure.contains(e.info.role) ? 3 : 4
            }
            let ranked = kept.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            kept = ranked.prefix(Self.maxElements).map(\.element)
        }
        kept.sort { $0.info.frame.midY < $1.info.frame.midY }
        var lines: [[PerceivedElement]] = []
        for element in kept {
            if let first = lines.last?.first, element.info.frame.midY - first.info.frame.midY <= Self.lineTolerance {
                lines[lines.count - 1].append(element)
            } else {
                lines.append([element])
            }
        }
        kept = lines.flatMap { $0.sorted { $0.info.frame.minX < $1.info.frame.minX } }
        reading.elements = kept
    }
}

/// Gives elements their ids. An element keeps its id while it stays on screen in the same window, which the
/// change lists in `<screen>` blocks rely on; new elements get the next free numbers in reading order.
struct ElementNumbering {
    private var window = ""
    private var ids: [String: Int] = [:]
    private var next = 1

    mutating func number(_ elements: inout [PerceivedElement], window address: String) {
        if address != window {
            window = address
            ids = [:]
            next = 1
        }
        var current: [String: Int] = [:]
        var used = Set<Int>()
        for index in elements.indices {
            let key = elements[index].node.identity
            let id: Int
            if let known = ids[key], !used.contains(known) {
                id = known
            } else {
                id = next
                next += 1
            }
            used.insert(id)
            current[key] = id
            elements[index].info.id = id
        }
        // Forget what left the screen. Start over when the numbers have grown far past what is shown.
        ids = current
        if next > 2000, elements.count < 400 {
            ids = [:]
            next = 1
            number(&elements, window: address)
        }
    }
}
