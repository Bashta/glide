#if canImport(CoreGraphics)
import CoreGraphics
#endif
import XCTest
@testable import GlideCore

// MARK: - Stable ids

final class ElementIDTrackerTests: XCTestCase {
    private typealias Tracker = ElementIDTracker<String>

    private func el(_ label: String, role: String = "AXButton", x: CGFloat, y: CGFloat = 10, value: String? = nil,
                    menu: Bool = false) -> UIElementInfo {
        UIElementInfo(id: 0, role: role, label: label, value: value, frame: CGRect(x: x, y: y, width: 40, height: 20),
                      isMenuBarItem: menu)
    }

    func testFirstLookIsNumberedFromOne() {
        var tracker = Tracker()
        let ids = tracker.assign([el("A", x: 0), el("B", x: 50), el("C", x: 100)], identities: [], pid: 1).map(\.id)
        XCTAssertEqual(ids, [1, 2, 3])
        XCTAssertEqual(tracker.nextID, 4)
    }

    func testUnchangedElementsKeepTheirIdsEvenInAnotherOrder() {
        var tracker = Tracker()
        _ = tracker.assign([el("A", x: 0), el("B", x: 50), el("C", x: 100)], identities: [], pid: 1)
        let again = tracker.assign([el("C", x: 100), el("A", x: 0), el("B", x: 50)], identities: [], pid: 1)
        XCTAssertEqual(again.map(\.id), [3, 1, 2])
    }

    func testANewElementGetsAnUnusedIdAndARemovedIdIsNeverReused() {
        var tracker = Tracker()
        _ = tracker.assign([el("A", x: 0), el("B", x: 50), el("C", x: 100)], identities: [], pid: 1)
        // B is gone, D is new: D must not become #2 (the model may still remember #2 as B).
        let second = tracker.assign([el("A", x: 0), el("C", x: 100), el("D", x: 150)], identities: [], pid: 1)
        XCTAssertEqual(second.map(\.id), [1, 3, 4])
        // B comes back: a new element as far as anyone knows, so a new id.
        let third = tracker.assign([el("A", x: 0), el("B", x: 50), el("C", x: 100), el("D", x: 150)], identities: [], pid: 1)
        XCTAssertEqual(third.map(\.id), [1, 5, 3, 4])
    }

    func testValueChangesKeepTheId() {
        var tracker = Tracker()
        _ = tracker.assign([el("To", role: "AXTextField", x: 0), el("Send", x: 100)], identities: [], pid: 1)
        let typed = tracker.assign([el("To", role: "AXTextField", x: 0, value: "sam@example.com"), el("Send", x: 100)],
                                   identities: [], pid: 1)
        XCTAssertEqual(typed.map(\.id), [1, 2])
        XCTAssertEqual(typed[0].value, "sam@example.com")
    }

    func testTheSameAccessibilityObjectKeepsItsIdWhenItsLabelChanges() {
        var tracker = Tracker()
        _ = tracker.assign([el("Play", x: 0), el("Next", x: 50)], identities: ["ax-play", "ax-next"], pid: 1)
        let again = tracker.assign([el("Pause", x: 0), el("Next", x: 50)], identities: ["ax-play", "ax-next"], pid: 1)
        XCTAssertEqual(again.map(\.id), [1, 2])
    }

    func testTheSameAccessibilityObjectAsAnotherKindOfElementGetsANewId() {
        var tracker = Tracker()
        _ = tracker.assign([el("Name", x: 0), el("OK", x: 50)], identities: ["ax-1", "ax-2"], pid: 1)
        let again = tracker.assign([el("Name", role: "AXTextField", x: 0), el("OK", x: 50)], identities: ["ax-1", "ax-2"], pid: 1)
        XCTAssertEqual(again.map(\.id), [3, 2])
    }

    func testAMovedElementKeepsItsIdWhenItIsTheOnlyOneWithItsLabel() {
        var tracker = Tracker()
        _ = tracker.assign([el("Inbox", x: 0, y: 100), el("Sent", x: 0, y: 130)], identities: [], pid: 1)
        // Scrolled by 300 points, no AX identity to go by.
        let scrolled = tracker.assign([el("Inbox", x: 0, y: 400), el("Sent", x: 0, y: 430)], identities: [], pid: 1)
        XCTAssertEqual(scrolled.map(\.id), [1, 2])
    }

    func testSameLabelledElementsMatchTheNearestAndFarOnesAreNew() {
        var tracker = Tracker()
        _ = tracker.assign([el("Reply", x: 0, y: 100), el("Reply", x: 0, y: 200)], identities: [], pid: 1)
        // The first moved a little, the second is far away now: ambiguous, so only the near one keeps its id.
        let next = tracker.assign([el("Reply", x: 0, y: 205), el("Reply", x: 0, y: 600), el("Reply", x: 0, y: 105)],
                                  identities: [], pid: 1)
        XCTAssertEqual(next.map(\.id), [2, 3, 1])
    }

    func testAnotherAppStartsOverFromOne() {
        var tracker = Tracker()
        _ = tracker.assign([el("A", x: 0), el("B", x: 50)], identities: [], pid: 1)
        _ = tracker.assign([el("A", x: 0), el("B", x: 50), el("C", x: 100)], identities: [], pid: 1)
        let other = tracker.assign([el("A", x: 0), el("X", x: 50)], identities: [], pid: 2)
        XCTAssertEqual(other.map(\.id), [1, 2])
    }

    func testAScreenWithNothingInCommonStartsOverFromOne() {
        var tracker = Tracker()
        _ = tracker.assign((0..<30).map { el("Old \($0)", x: CGFloat($0) * 10) }, identities: [], pid: 1)
        let fresh = tracker.assign([el("New", x: 0), el("Other", x: 50)], identities: [], pid: 1)
        XCTAssertEqual(fresh.map(\.id), [1, 2])
    }

    func testAssigningWithoutKeepingLeavesTheTrackerAlone() {
        var tracker = Tracker()
        _ = tracker.assign([el("A", x: 0)], identities: [], pid: 1)
        let preview = tracker.assigning([el("A", x: 0), el("B", x: 50)], identities: [], pid: 1)
        XCTAssertEqual(preview.elements.map(\.id), [1, 2])
        XCTAssertEqual(tracker.nextID, 2, "unchanged until kept")
        XCTAssertEqual(preview.tracker.nextID, 3)
    }

    func testIdsStayUniqueThroughManyChangingLooks() {
        var tracker = Tracker()
        var rng = SystemRandomNumberGenerator()
        var labels = (0..<25).map { "L\($0 % 7)" } // plenty of duplicates
        var everSeen = Set<Int>()
        for _ in 0..<60 {
            if Bool.random(using: &rng) { labels.removeFirst() }
            labels.append("L\(Int.random(in: 0..<9, using: &rng))")
            let elements = labels.enumerated().map { index, label in
                el(label, x: CGFloat(Int.random(in: 0..<3, using: &rng)), y: CGFloat(index * 25))
            }
            let ids = tracker.assign(elements, identities: [], pid: 1).map(\.id)
            XCTAssertEqual(Set(ids).count, ids.count, "ids are unique within a look")
            everSeen.formUnion(ids)
            XCTAssertTrue(ids.allSatisfy { $0 >= 1 && $0 < tracker.nextID })
        }
    }

    func testMenuBarItemsAreMatchedApartFromTheWindow() {
        var tracker = Tracker()
        let first = tracker.assign([el("File", role: "AXMenuBarItem", x: 0, menu: true), el("File", x: 0)], identities: [], pid: 1)
        let again = tracker.assign([el("File", x: 0), el("File", role: "AXMenuBarItem", x: 0, menu: true)], identities: [], pid: 1)
        XCTAssertEqual(first.map(\.id), [1, 2])
        XCTAssertEqual(again.map(\.id), [2, 1])
    }
}

// MARK: - Change lists

final class ScreenListMemoryTests: XCTestCase {
    private let canvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))

    private func button(_ id: Int, _ label: String, y: CGFloat? = nil, enabled: Bool = true) -> UIElementInfo {
        UIElementInfo(id: id, role: "AXButton", label: label, frame: CGRect(x: 20, y: y ?? CGFloat(id * 30), width: 80, height: 20),
                      enabled: enabled)
    }

    /// A window with `count` buttons #1…#count.
    private func screen(_ elements: [UIElementInfo]? = nil, count: Int = 30, window: String = "Inbox", pid: Int32 = 7,
                        canvas: Canvas? = nil, apps: [String] = ["Mail", "Safari"], bundleID: String? = nil) -> ScreenObservation {
        let list = elements ?? (1...count).map { button($0, "Button \($0)") }
        return ScreenObservation(appName: "Mail", bundleID: bundleID, pid: pid, windowTitle: window,
                                 canvas: canvas ?? self.canvas, elements: list, runningApps: apps,
                                 timestamp: Date(timeIntervalSince1970: 1_000))
    }

    private func fullLines(_ obs: ScreenObservation) -> [Int: String] {
        var lines: [Int: String] = [:]
        for line in ScreenParts(obs).section?.lines ?? [] { lines[line.id] = line.text }
        return lines
    }

    func testTheFirstScreenGoesOutInFull() {
        var memory = ScreenListMemory()
        let obs = screen()
        let rendered = memory.render(obs)
        XCTAssertEqual(rendered.fullReason, .noBase)
        XCTAssertEqual(rendered.text, ObservationFormatter.format(obs), "the full form is unchanged")
        XCTAssertNotNil(memory.base)
    }

    func testAnUnchangedScreenSaysSo() {
        var memory = ScreenListMemory()
        _ = memory.render(screen())
        let rendered = memory.render(screen(), feedback: ["clicked #3"])
        XCTAssertTrue(rendered.isChangeList)
        XCTAssertTrue(rendered.text.contains("elements: same as the full list at"))
        XCTAssertTrue(rendered.text.contains("(no changes)"))
        XCTAssertFalse(rendered.text.contains("#3 button"))
        XCTAssertFalse(rendered.text.contains("running apps:"), "unchanged running apps are left out")
        XCTAssertTrue(rendered.text.contains("results of your last commands:\n- clicked #3"))
        XCTAssertTrue(rendered.text.hasPrefix("<screen time="))
        XCTAssertTrue(rendered.text.hasSuffix("</screen>"))
    }

    func testChangedAddedAndRemovedElementsAreListedAndRebuildTheScreen() {
        var memory = ScreenListMemory()
        _ = memory.render(screen())
        var elements = (1...30).map { button($0, "Button \($0)") }
        elements[4] = button(5, "Button 5", enabled: false)        // changed
        elements.remove(at: 9)                                    // #10 removed
        elements.append(button(31, "New", y: 700))                // added
        let current = screen(elements)
        let rendered = memory.render(current)
        XCTAssertTrue(rendered.isChangeList, rendered.text)
        XCTAssertTrue(rendered.text.contains("changed:\n#5 button \"Button 5\" @60,160 (disabled)"))
        XCTAssertTrue(rendered.text.contains("added:\n#31 button \"New\" @60,710"))
        XCTAssertTrue(rendered.text.contains("removed: #10"))
        XCTAssertFalse(rendered.text.contains("#6 button"), "unchanged lines are not repeated")
        // What the model reconstructs equals the full list of the current screen.
        let rebuilt = ScreenListMemory.apply(changeList: rendered.text, to: memory.base!)
        XCTAssertEqual(rebuilt, fullLines(current))
    }

    func testChangeListsAreAgainstTheFullListNotThePreviousChangeList() {
        var memory = ScreenListMemory()
        _ = memory.render(screen())
        var elements = (1...30).map { button($0, "Button \($0)") }
        elements[0] = button(1, "First", y: 30)
        _ = memory.render(screen(elements))
        elements[1] = button(2, "Second", y: 60)
        let second = memory.render(screen(elements))
        XCTAssertTrue(second.text.contains("#1 button \"First\""), "earlier changes are repeated")
        XCTAssertTrue(second.text.contains("#2 button \"Second\""))
        XCTAssertEqual(ScreenListMemory.apply(changeList: second.text, to: memory.base!), fullLines(screen(elements)))
        XCTAssertEqual(memory.base?.changeListsSent, 2)
    }

    func testAnotherWindowAppOrCanvasGoesOutInFull() {
        var memory = ScreenListMemory()
        _ = memory.render(screen())
        XCTAssertEqual(memory.render(screen(window: "Drafts")).fullReason, .otherScreen)
        XCTAssertEqual(memory.render(screen(window: "Drafts", pid: 8)).fullReason, .otherScreen)
        let other = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1024, height: 640))
        XCTAssertEqual(memory.render(screen(window: "Drafts", pid: 8, canvas: other)).fullReason, .otherScreen)
        XCTAssertTrue(memory.render(screen(window: "Drafts", pid: 8, canvas: other)).isChangeList)
    }

    func testRequestedFullListsBecomeTheNewBase() {
        var memory = ScreenListMemory()
        _ = memory.render(screen())
        var elements = (1...30).map { button($0, "Button \($0)") }
        elements[0] = button(1, "First", y: 30)
        let forced = memory.render(screen(elements), forceFull: true)
        XCTAssertEqual(forced.fullReason, .requested)
        let next = memory.render(screen(elements))
        XCTAssertTrue(next.text.contains("(no changes)"), "measured against the forced full list")
    }

    func testAFullListNoLongerVisibleIsSentAgain() {
        var memory = ScreenListMemory()
        _ = memory.render(screen())
        XCTAssertEqual(memory.render(screen(), baseVisible: false).fullReason, .baseNotVisible)
        XCTAssertTrue(memory.render(screen()).isChangeList)
    }

    func testTheFullListIsRefreshedAfterSoManyChangeLists() {
        var memory = ScreenListMemory()
        _ = memory.render(screen())
        for _ in 0..<ScreenListMemory.maxChangeListsPerBase {
            XCTAssertTrue(memory.render(screen()).isChangeList)
        }
        XCTAssertEqual(memory.render(screen()).fullReason, .refresh)
        XCTAssertTrue(memory.render(screen()).isChangeList)
    }

    func testBigChangesGoOutInFull() {
        var memory = ScreenListMemory()
        _ = memory.render(screen())
        // Two thirds of the buttons relabelled: the change list would be most of the full list.
        let elements = (1...30).map { button($0, $0 <= 20 ? "Renamed \($0)" : "Button \($0)") }
        XCTAssertEqual(memory.render(screen(elements)).fullReason, .tooManyChanges)
        // Small changes against that new base are a change list again.
        XCTAssertTrue(memory.render(screen(elements)).isChangeList)
    }

    func testNoElementListMeansFullScreensAndNoBase() {
        var memory = ScreenListMemory()
        _ = memory.render(screen())
        var noAX = screen()
        noAX.accessibilityAvailable = false
        XCTAssertEqual(memory.render(noAX).fullReason, .noElementList)
        XCTAssertNil(memory.base)
        XCTAssertEqual(memory.render(screen()).fullReason, .noBase)
        XCTAssertEqual(memory.render(screen([])).fullReason, .noElementList)
        XCTAssertNil(memory.base, "an empty list is nothing to build on")
    }

    func testMenuLayersAndRunningAppsAreRepeatedOnlyWhenTheyChange() {
        var memory = ScreenListMemory()
        var elements = (1...30).map { button($0, "Button \($0)") }
        elements.insert(UIElementInfo(id: 40, role: "AXMenuBarItem", label: "File", frame: .zero, isMenuBarItem: true), at: 0)
        _ = memory.render(screen(elements))
        var sheet = elements
        sheet.append(UIElementInfo(id: 41, role: "AXButton", label: "Delete", frame: CGRect(x: 500, y: 400, width: 80, height: 20),
                                   layer: .sheet, dialog: "Delete 3 items?"))
        sheet[0].label = "Fichier"
        let opened = memory.render(screen(sheet, apps: ["Mail", "Safari", "Notes"]))
        XCTAssertTrue(opened.isChangeList, opened.text)
        XCTAssertTrue(opened.text.contains("menu: #40 Fichier"))
        XCTAssertTrue(opened.text.contains("open sheet: \"Delete 3 items?\""))
        XCTAssertTrue(opened.text.contains("running apps: Mail, Safari, Notes"))
        let closed = memory.render(screen(elements))
        XCTAssertTrue(closed.text.contains("(no changes)") || closed.text.contains("removed: #41"), closed.text)
        XCTAssertFalse(closed.text.contains("no sheet, dialog or popover"), "the full list had no sheet either")
        let menuGone = memory.render(screen(Array(elements.dropFirst())))
        XCTAssertTrue(menuGone.text.contains("menu: (none now)"))
    }

    func testAClosedSheetIsReported() {
        var memory = ScreenListMemory()
        var elements = (1...30).map { button($0, "Button \($0)") }
        elements.append(UIElementInfo(id: 41, role: "AXButton", label: "Delete", frame: CGRect(x: 500, y: 400, width: 80, height: 20),
                                      layer: .sheet, dialog: "Delete 3 items?"))
        _ = memory.render(screen(elements))
        let closed = memory.render(screen(Array(elements.dropLast())))
        XCTAssertTrue(closed.text.contains("no sheet, dialog or popover is open now"))
        XCTAssertTrue(closed.text.contains("removed: #41"))
    }

    func testAppNotesAreLeftOutOfChangeLists() {
        var memory = ScreenListMemory()
        let bundle = "com.apple.mail"
        XCTAssertNotNil(AppNotes.note(forBundleID: bundle))
        XCTAssertTrue(memory.render(screen(bundleID: bundle)).text.contains("app notes:"))
        XCTAssertFalse(memory.render(screen(bundleID: bundle)).text.contains("app notes:"))
    }

    func testResetStartsOver() {
        var memory = ScreenListMemory()
        _ = memory.render(screen())
        memory.reset()
        XCTAssertEqual(memory.render(screen()).fullReason, .noBase)
    }

    func testATruncatedListSaysSoInTheChangeList() {
        var memory = ScreenListMemory()
        _ = memory.render(screen())
        var truncated = screen()
        truncated.truncated = true
        XCTAssertTrue(memory.render(truncated).text.contains("list truncated"))
    }

    func testAChangeListIsMuchSmallerThanTheFullList() {
        var memory = ScreenListMemory()
        let full = memory.render(screen(count: 120)).text
        var elements = (1...120).map { button($0, "Button \($0)") }
        elements[3].value = "typed"
        let change = memory.render(screen(elements)).text
        XCTAssertLessThan(change.count * 5, full.count, "\(change.count) vs \(full.count)")
    }
}

// MARK: - Window crop

final class WindowCropTests: XCTestCase {
    /// A 1512x982 pt display shown at 1280 px wide (scale ~0.847), like a 14" MacBook.
    private let display = Canvas.fitting(display: CGRect(x: 0, y: 0, width: 1512, height: 982), maxLongEdge: 1280)

    func testLongEdgeCap() {
        XCTAssertEqual(display.size, CGSize(width: 1280, height: 831))
        let portrait = Canvas.fitting(display: CGRect(x: 0, y: 0, width: 1080, height: 1920), maxLongEdge: 1280)
        XCTAssertEqual(portrait.size.height, 1280)
        XCTAssertEqual(portrait.size.width, 720)
        let small = Canvas.fitting(display: CGRect(x: 0, y: 0, width: 800, height: 600), maxLongEdge: 1280)
        XCTAssertEqual(small.size, CGSize(width: 800, height: 600), "never upscaled")
    }

    func testAWindowCanvasKeepsTheScaleAndMapsBackExactly() throws {
        let window = CGRect(x: 301.3, y: 120.7, width: 800, height: 600)
        let cropped = try XCTUnwrap(WindowCrop.canvas(window: window, display: display))
        XCTAssertEqual(cropped.region, .frontWindow)
        XCTAssertEqual(cropped.scale, display.scale, accuracy: 1e-9)
        XCTAssertEqual(cropped.size.width, cropped.size.width.rounded())
        XCTAssertEqual(cropped.size.height, cropped.size.height.rounded())
        XCTAssertTrue(cropped.displayFrame.insetBy(dx: -0.01, dy: -0.01).contains(window), "the whole window is in it")
        let crop = WindowCrop.cropRect(of: cropped, in: display)
        XCTAssertEqual(crop.size, cropped.size)
        XCTAssertEqual(crop.origin.x, crop.origin.x.rounded())
        // A point in the cropped picture is the same screen point as that pixel of the display picture.
        for point in [CGPoint(x: 0, y: 0), CGPoint(x: 123.5, y: 77), CGPoint(x: cropped.size.width, y: cropped.size.height)] {
            let viaCrop = cropped.toScreen(point)
            let viaDisplay = display.toScreen(CGPoint(x: point.x + crop.minX, y: point.y + crop.minY))
            XCTAssertEqual(viaCrop.x, viaDisplay.x, accuracy: 1e-6)
            XCTAssertEqual(viaCrop.y, viaDisplay.y, accuracy: 1e-6)
            let back = cropped.toCanvas(viaCrop)
            XCTAssertEqual(back.x, point.x, accuracy: 1e-6)
            XCTAssertEqual(back.y, point.y, accuracy: 1e-6)
        }
    }

    func testAWindowOnASecondDisplay() throws {
        let second = Canvas.fitting(display: CGRect(x: 1512, y: -200, width: 2560, height: 1440), maxLongEdge: 1280)
        let cropped = try XCTUnwrap(WindowCrop.canvas(window: CGRect(x: 1600, y: -100, width: 1000, height: 700), display: second))
        let corner = cropped.toScreen(CGPoint.zero)
        XCTAssertEqual(corner.x, 1600, accuracy: 1)
        XCTAssertEqual(corner.y, -100, accuracy: 1)
        XCTAssertLessThanOrEqual(corner.x, 1600)
    }

    func testNoCropWhenItWouldNotHelp() {
        XCTAssertNil(WindowCrop.canvas(window: nil, display: display))
        XCTAssertNil(WindowCrop.canvas(window: CGRect(x: 0, y: 25, width: 1512, height: 957), display: display), "a full-screen window")
        XCTAssertNil(WindowCrop.canvas(window: CGRect(x: 100, y: 100, width: 200, height: 150), display: display), "too small")
        XCTAssertNil(WindowCrop.canvas(window: CGRect(x: 3000, y: 100, width: 800, height: 600), display: display), "off this display")
        let cropped = WindowCrop.canvas(window: CGRect(x: 100, y: 100, width: 800, height: 600), display: display)!
        XCTAssertNil(WindowCrop.canvas(window: CGRect(x: 100, y: 100, width: 600, height: 400), display: cropped), "only from a display canvas")
    }

    func testAWindowPartlyOffTheDisplayIsClipped() throws {
        let cropped = try XCTUnwrap(WindowCrop.canvas(window: CGRect(x: -300, y: 200, width: 900, height: 600), display: display))
        XCTAssertEqual(cropped.toScreen(CGPoint.zero).x, 0, accuracy: 1e-6)
        XCTAssertLessThanOrEqual(cropped.size.width, (600 * display.scale).rounded(.up))
    }

    func testElementsOutsideTheWindowKeepTheWholeDisplay() throws {
        let window = CGRect(x: 100, y: 100, width: 800, height: 600)
        let cropped = try XCTUnwrap(WindowCrop.canvas(window: window, display: display))
        let inside = UIElementInfo(id: 1, role: "AXButton", label: "OK", frame: CGRect(x: 120, y: 120, width: 40, height: 20))
        let menuBar = UIElementInfo(id: 2, role: "AXMenuBarItem", label: "File", frame: CGRect(x: 40, y: 0, width: 30, height: 24),
                                    isMenuBarItem: true)
        let menuOverTheEdge = UIElementInfo(id: 3, role: "AXMenuItem", label: "Copy", frame: CGRect(x: 880, y: 300, width: 120, height: 20),
                                            layer: .menu)
        XCTAssertEqual(WindowCrop.choose(display: display, window: cropped, elements: [inside, menuBar]), cropped)
        XCTAssertEqual(WindowCrop.choose(display: display, window: cropped, elements: [inside, menuOverTheEdge]), display)
        XCTAssertEqual(WindowCrop.choose(display: display, window: nil, elements: [inside]), display)
    }

    func testTheCanvasLineNamesTheWindowCrop() throws {
        let cropped = try XCTUnwrap(WindowCrop.canvas(window: CGRect(x: 100, y: 100, width: 800, height: 600), display: display))
        let obs = ScreenObservation(appName: "Notes", canvas: cropped, cursor: CGPoint(x: 100, y: 100))
        let text = ObservationFormatter.format(obs)
        XCTAssertTrue(text.contains("canvas: \(Int(cropped.size.width))x\(Int(cropped.size.height)) (the front window; 0,0 is its top-left corner)  cursor: "), text)
        let plain = ObservationFormatter.format(ScreenObservation(appName: "Notes", canvas: display))
        XCTAssertTrue(plain.contains("canvas: 1280x831  cursor:"))
    }

    func testElementCoordinatesFollowTheCrop() throws {
        let cropped = try XCTUnwrap(WindowCrop.canvas(window: CGRect(x: 100, y: 100, width: 800, height: 600), display: display))
        let button = UIElementInfo(id: 1, role: "AXButton", label: "OK", frame: CGRect(x: 480, y: 380, width: 40, height: 40))
        let onDisplay = display.toCanvas(button.frame.center)
        let inWindow = cropped.toCanvas(button.frame.center)
        let crop = WindowCrop.cropRect(of: cropped, in: display)
        XCTAssertEqual(inWindow.x + crop.minX, onDisplay.x, accuracy: 1e-6)
        XCTAssertEqual(inWindow.y + crop.minY, onDisplay.y, accuracy: 1e-6)
        XCTAssertTrue(ObservationFormatter.line(for: button, canvas: cropped)
            .contains("@\(Int(inWindow.x.rounded())),\(Int(inWindow.y.rounded()))"))
    }
}

// MARK: - History of an API model

final class ScreenHistoryCompactionTests: XCTestCase {
    private let canvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))

    private func screens() -> (full: String, change: String) {
        var elements = (1...30).map {
            UIElementInfo(id: $0, role: "AXButton", label: "Button \($0)", frame: CGRect(x: 10, y: 20 * $0, width: 40, height: 16))
        }
        var memory = ScreenListMemory()
        let full = memory.render(ScreenObservation(appName: "Mail", pid: 1, windowTitle: "W", canvas: canvas, elements: elements))
        elements[0].label = "Changed"
        let change = memory.render(ScreenObservation(appName: "Mail", pid: 1, windowTitle: "W", canvas: canvas, elements: elements))
        return (full.text, change.text)
    }

    func testCompactionRemovesChangeLists() {
        let compact = HTTPModelHistory.compactScreens(in: screens().change)
        XCTAssertFalse(compact.contains("changed:"))
        XCTAssertFalse(compact.contains("#1 button"))
        XCTAssertFalse(compact.contains("elements: same window"))
        XCTAssertTrue(compact.contains(HTTPModelHistory.omittedElementsNote))
        XCTAssertTrue(compact.hasPrefix("<screen time="))
        XCTAssertEqual(HTTPModelHistory.compactScreens(in: compact), compact, "idempotent")
    }

    func testCompactionRemovesAnUnchangedChangeListAndKeepsNotesAboutTheScreen() {
        var memory = ScreenListMemory()
        let canvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))
        let elements = (1...5).map {
            UIElementInfo(id: $0, role: "AXButton", label: "B\($0)", frame: CGRect(x: 10, y: 30 * $0, width: 40, height: 20))
        }
        let obs = ScreenObservation(appName: "Mail", pid: 1, windowTitle: "W", canvas: canvas, elements: elements)
        _ = memory.render(obs)
        let same = memory.render(obs)
        XCTAssertTrue(same.text.contains("elements: same as the full list"))
        XCTAssertFalse(HTTPModelHistory.compactScreens(in: same.text).contains("elements: same"))

        let blind = ObservationFormatter.format(ScreenObservation(appName: "Mail", canvas: canvas, accessibilityAvailable: false))
        XCTAssertTrue(HTTPModelHistory.compactScreens(in: blind).contains("elements: unavailable"), "kept as before")
        let empty = ObservationFormatter.format(ScreenObservation(appName: "Mail", canvas: canvas))
        XCTAssertTrue(HTTPModelHistory.compactScreens(in: empty).contains("elements: none found"), "kept as before")
    }

    func testTheFullListAChangeListBuildsOnIsSpared() {
        let (full, change) = screens()
        XCTAssertTrue(HTTPModelHistory.hasFullElementList(full))
        XCTAssertFalse(HTTPModelHistory.hasFullElementList(change))
        var history = HTTPModelHistory.appendingUser([.text(full)], to: [], compactOlderScreens: true)
        history.append(.assistant("click #1\nlook"))
        history = HTTPModelHistory.appendingUser([.text(change)], to: history, compactOlderScreens: true)
        XCTAssertEqual(history[0], .user([.text(full)]), "kept whole")
        history.append(.assistant("click #2\nlook"))
        history = HTTPModelHistory.appendingUser([.text(change)], to: history, compactOlderScreens: true)
        XCTAssertEqual(history[0], .user([.text(full)]), "still the base")
        XCTAssertEqual(history[2], .user([.text(HTTPModelHistory.compactScreens(in: change))]), "the older change list is compacted")
        history.append(.assistant("click #3\nlook"))
        history = HTTPModelHistory.appendingUser([.text(full)], to: history, compactOlderScreens: true)
        XCTAssertEqual(history[0], .user([.text(HTTPModelHistory.compactScreens(in: full))]), "a newer full list replaces it")
    }

    func testBudgetCompactionSparesTheBase() {
        let (full, change) = screens()
        var history: [HTTPChatMessage] = [.user([.text(full)]), .assistant("click #1"), .user([.text(full)]),
                                          .assistant("click #2"), .user([.text(change)])]
        history = HTTPModelHistory.budgeted(history, budgetTokens: HTTPModelHistory.estimatedTokens(history) - 10)
        XCTAssertEqual(history[0], .user([.text(HTTPModelHistory.compactScreens(in: full))]))
        XCTAssertEqual(history[2], .user([.text(full)]), "the change list's base")
        XCTAssertEqual(history[4], .user([.text(change)]))
    }
}
