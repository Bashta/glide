#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

// MARK: - Stable element ids

/// Keeps element ids stable from one look to the next, so a `<screen>` can list only what changed.
///
/// Each look's elements are matched to the previous look's: first by the accessibility object itself
/// (`Identity`, when the perception layer has one) with the same role, then by role, subrole, label and
/// layer at about the same place (or, when exactly one element on each side has that role and label, anywhere,
/// so a scrolled or moved control keeps its id). A matched element keeps its id; a new one gets an id never
/// used before in this app, so an id the model saw earlier can't come back as a different element. Ids
/// start over from 1 for another app, and when nothing at all matched (a different screen entirely).
public struct ElementIDTracker<Identity: Hashable> {
    /// Elements with centers this close (in points) and the same role and label are the same element.
    public static var nearDistance: CGFloat { 24 }

    private struct Remembered {
        var info: UIElementInfo
        var identity: Identity?
    }

    private var previous: [Remembered] = []
    private var pid: Int32?
    /// The next fresh id.
    public private(set) var nextID = 1

    public init() {}

    /// Forget the previous look: the next one is numbered from 1.
    public mutating func reset() {
        previous = []
        pid = nil
        nextID = 1
    }

    /// `elements` (one look, in list order) with stable ids, and the tracker to keep if this look is the one
    /// that counts (the perception layer publishes only the newest of overlapping looks).
    /// - Parameter identities: The accessibility object of each element (same order), nil where unknown.
    public func assigning(_ elements: [UIElementInfo], identities: [Identity?], pid: Int32) -> (elements: [UIElementInfo], tracker: Self) {
        var next = self
        let ids = next.assignIDs(elements, identities: identities, pid: pid)
        var result = elements
        for index in result.indices { result[index].id = ids[index] }
        next.previous = zip(result, identities.padded(to: result.count)).map { Remembered(info: $0, identity: $1) }
        next.pid = pid
        return (result, next)
    }

    /// Assigns and keeps the result (see `assigning`).
    public mutating func assign(_ elements: [UIElementInfo], identities: [Identity?], pid: Int32) -> [UIElementInfo] {
        let (result, next) = assigning(elements, identities: identities, pid: pid)
        self = next
        return result
    }

    private mutating func assignIDs(_ elements: [UIElementInfo], identities: [Identity?], pid: Int32) -> [Int] {
        guard pid == self.pid, !previous.isEmpty else { return freshIDs(count: elements.count) }
        let identities = identities.padded(to: elements.count)
        var ids = [Int?](repeating: nil, count: elements.count)
        var claimed = [Bool](repeating: false, count: previous.count)
        var matched = 0

        // 1. The same accessibility object, still the same kind of element.
        var byIdentity: [Identity: Int] = [:]
        for (index, old) in previous.enumerated() {
            guard let identity = old.identity, byIdentity[identity] == nil else { continue }
            byIdentity[identity] = index
        }
        for (index, element) in elements.enumerated() {
            guard let identity = identities[index], let old = byIdentity[identity], !claimed[old],
                  previous[old].info.role == element.role else { continue }
            ids[index] = previous[old].info.id
            claimed[old] = true
            matched += 1
        }

        // 2. Same role, label and layer: nearest pairs first, within `nearDistance`, or a unique pair anywhere.
        var oldByKey: [MatchKey: [Int]] = [:]
        for (index, old) in previous.enumerated() where !claimed[index] {
            oldByKey[MatchKey(old.info), default: []].append(index)
        }
        var newByKey: [MatchKey: [Int]] = [:]
        for (index, element) in elements.enumerated() where ids[index] == nil {
            newByKey[MatchKey(element), default: []].append(index)
        }
        for (key, newIndices) in newByKey {
            guard let oldIndices = oldByKey[key] else { continue }
            let unique = newIndices.count == 1 && oldIndices.count == 1
            var pairs: [(new: Int, old: Int, distance: CGFloat)] = []
            for n in newIndices {
                for o in oldIndices {
                    let distance = Self.distance(elements[n].frame, previous[o].info.frame)
                    if unique || distance <= Self.nearDistance { pairs.append((n, o, distance)) }
                }
            }
            pairs.sort { a, b in
                if a.distance != b.distance { return a.distance < b.distance }
                if a.new != b.new { return a.new < b.new }
                return a.old < b.old
            }
            for pair in pairs where ids[pair.new] == nil && !claimed[pair.old] {
                ids[pair.new] = previous[pair.old].info.id
                claimed[pair.old] = true
                matched += 1
            }
        }

        // 3. Nothing matched: a new screen, numbered afresh. Otherwise new elements get unused ids.
        guard matched > 0 else { return freshIDs(count: elements.count) }
        let highest = previous.map(\.info.id).max() ?? 0
        nextID = max(nextID, highest + 1)
        return ids.map { id in
            if let id { return id }
            defer { nextID += 1 }
            return nextID
        }
    }

    private mutating func freshIDs(count: Int) -> [Int] {
        nextID = count + 1
        return (0..<count).map { $0 + 1 }
    }

    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let dx = a.midX - b.midX
        let dy = a.midY - b.midY
        return (dx * dx + dy * dy).squareRoot()
    }

    private struct MatchKey: Hashable {
        var role: String
        var subrole: String?
        var label: String
        var isMenuBarItem: Bool
        var layer: ElementLayer?

        init(_ info: UIElementInfo) {
            role = info.role
            subrole = info.subrole
            label = info.label
            isMenuBarItem = info.isMenuBarItem
            layer = info.layer
        }
    }
}

private extension Array {
    /// The array cut or padded with nils to `count` elements.
    func padded<T>(to count: Int) -> [T?] where Element == T? {
        if self.count >= count { return Array(prefix(count)) }
        return self + [T?](repeating: nil, count: count - self.count)
    }
}

// MARK: - Change lists

/// The full element list the model was last shown, kept to write the next screens as change lists.
public struct ScreenListBase: Sendable, Equatable {
    /// The `time` of the `<screen>` that carried it.
    public var time: String
    var appName: String
    var pid: Int32
    var windowTitle: String?
    var canvas: Canvas
    var section: ScreenParts.ElementSection
    var runningApps: String?
    /// Element lines by id.
    var lines: [Int: String]
    /// Change lists sent since this full list.
    public var changeListsSent = 0
}

/// Writes each `<screen>` in full or, when the screen is mostly the one the model last saw in full, as a
/// compact change list against that full list:
///
///     elements: same window as the full list at 12:00:05; only changes are listed (every other element there is unchanged)
///     changed:
///     #11 field "Search" ="cats" @640,60 520x28 (focused)
///     added:
///     #57 button "Go" @700,60
///     removed: #13 #14
///
/// A change list always describes the difference from that one full list (not from the previous change
/// list), so the model needs only the full list and the newest change list: the current elements are the
/// full list with the changed lines replaced, the added ones added and the removed ones gone.
///
/// The full list goes out instead when there is no full list to build on, the caller asks for one (a new task
/// or instruction, a failed or refused step), the app, window or canvas changed, the full list may no longer
/// be in what the model reads (`baseVisible`), every `maxChangeListsPerBase` screens, or when the change list
/// would be more than `maxChangeRatio` of the full list.
public struct ScreenListMemory: Sendable {
    public static let maxChangeListsPerBase = 8
    public static let maxChangeRatio = 0.6

    /// Why a screen went out in full.
    public enum FullReason: String, Sendable, Equatable {
        case noBase, requested, otherScreen, baseNotVisible, refresh, tooManyChanges, noElementList
    }

    /// One written `<screen>` block.
    public struct Rendered: Sendable, Equatable {
        public var text: String
        /// nil when it is a change list.
        public var fullReason: FullReason?
        public var isChangeList: Bool { fullReason == nil }
    }

    public private(set) var base: ScreenListBase?

    public init() {}

    /// Forget the full list (a new conversation): the next screen goes out in full.
    public mutating func reset() { base = nil }

    /// Writes `obs` and remembers what the model now has.
    /// - Parameters:
    ///   - forceFull: Send the full list whatever the change list would look like.
    ///   - baseVisible: The full list sent earlier is still in what the model reads.
    public mutating func render(_ obs: ScreenObservation, feedback: [String] = [], forceFull: Bool = false,
                                baseVisible: Bool = true) -> Rendered {
        let parts = ScreenParts(obs)
        let reason = fullReason(obs, parts: parts, forceFull: forceFull, baseVisible: baseVisible)
        if reason == nil, let base, let diff = Self.changeBody(parts, base: base) {
            let fullLength = Double(parts.fullBody.joinedLength)
            if Double(diff.joinedLength) <= fullLength * Self.maxChangeRatio {
                self.base?.changeListsSent += 1
                return Rendered(text: parts.assemble(body: diff, feedback: feedback, includeAppNotes: false), fullReason: nil)
            }
            return renderFull(parts, obs, feedback: feedback, reason: .tooManyChanges)
        }
        return renderFull(parts, obs, feedback: feedback, reason: reason ?? .otherScreen)
    }

    private mutating func renderFull(_ parts: ScreenParts, _ obs: ScreenObservation, feedback: [String], reason: FullReason) -> Rendered {
        if let section = parts.section, !section.lines.isEmpty {
            var lines: [Int: String] = [:]
            for line in section.lines { lines[line.id] = line.text }
            base = ScreenListBase(time: parts.time, appName: obs.appName, pid: obs.pid, windowTitle: obs.windowTitle,
                                  canvas: obs.canvas, section: section, runningApps: parts.runningApps, lines: lines)
        } else {
            base = nil // Nothing to build on.
        }
        return Rendered(text: parts.assemble(body: parts.fullBody, feedback: feedback), fullReason: reason)
    }

    private func fullReason(_ obs: ScreenObservation, parts: ScreenParts, forceFull: Bool, baseVisible: Bool) -> FullReason? {
        guard let base else { return .noBase }
        if forceFull { return .requested }
        guard let section = parts.section, !section.lines.isEmpty else { return .noElementList }
        let sameApp: Bool = base.pid == obs.pid && base.appName == obs.appName
        let sameWindow: Bool = base.windowTitle == obs.windowTitle && base.canvas == obs.canvas
        if !sameApp || !sameWindow { return .otherScreen }
        if !baseVisible { return .baseNotVisible }
        if base.changeListsSent >= Self.maxChangeListsPerBase { return .refresh }
        return nil
    }

    /// The change-list body (element part and running apps), or nil without an element list.
    static func changeBody(_ parts: ScreenParts, base: ScreenListBase) -> [String]? {
        guard let section = parts.section else { return nil }
        var changed: [String] = []
        var added: [String] = []
        var present = Set<Int>()
        for line in section.lines {
            present.insert(line.id)
            if let old = base.lines[line.id] {
                if old != line.text { changed.append(line.text) }
            } else {
                added.append(line.text)
            }
        }
        let removed = base.section.lines.map(\.id).filter { !present.contains($0) }
        var out: [String] = []
        if section.menuLine != base.section.menuLine {
            out.append(section.menuLine ?? "menu: (none now)")
        }
        if section.layerHeaders != base.section.layerHeaders {
            out.append(contentsOf: section.layerHeaders.isEmpty ? ["no sheet, dialog or popover is open now"] : section.layerHeaders)
        }
        if changed.isEmpty, added.isEmpty, removed.isEmpty {
            out.append("elements: same as the full list at \(base.time) (no changes)")
        } else {
            out.append("elements: same window as the full list at \(base.time); only changes are listed (every other element there is unchanged)")
            if !changed.isEmpty { out.append("changed:"); out.append(contentsOf: changed) }
            if !added.isEmpty { out.append("added:"); out.append(contentsOf: added) }
            if !removed.isEmpty { out.append("removed: " + removed.map { "#\($0)" }.joined(separator: " ")) }
        }
        if section.truncated { out.append(ScreenParts.truncatedNote) }
        if parts.runningApps != base.runningApps, let runningApps = parts.runningApps { out.append(runningApps) }
        return out
    }

    /// The element lines (id → line) the model has after reading `base` and then the change list `text`:
    /// for tests and checks, the inverse of `changeBody`.
    public static func apply(changeList text: String, to base: ScreenListBase) -> [Int: String] {
        var lines = base.lines
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            if line.hasPrefix("removed: ") {
                for token in line.dropFirst("removed: ".count).split(separator: " ") {
                    if let id = Int(token.dropFirst()) { lines[id] = nil }
                }
            } else if line.hasPrefix("#"), let id = Int(line.dropFirst().prefix { $0.isNumber }) {
                lines[id] = line
            }
        }
        return lines
    }
}
