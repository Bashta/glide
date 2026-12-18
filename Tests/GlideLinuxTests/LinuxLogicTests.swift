import XCTest
import GlideCore
@testable import GlideLinux

/// The parts of the Linux backend that need no desktop: key names, role names and `.desktop` parsing.
final class LinuxLogicTests: XCTestCase {

    func testKeyNamesBecomeKeysyms() {
        XCTAssertEqual(Input.keysym(for: "return"), "Return")
        XCTAssertEqual(Input.keysym(for: "delete"), "BackSpace", "the Mac's delete key is Backspace")
        XCTAssertEqual(Input.keysym(for: "forwarddelete"), "Delete")
        XCTAssertEqual(Input.keysym(for: "pagedown"), "Page_Down")
        XCTAssertEqual(Input.keysym(for: "="), "equal")
        XCTAssertEqual(Input.keysym(for: "t"), "t")
        XCTAssertEqual(Input.keysym(for: "7"), "7")
        XCTAssertEqual(Input.keysym(for: "f5"), "F5")
        XCTAssertNil(Input.keysym(for: "f99"))
        XCTAssertNil(Input.keysym(for: "nosuchkey"))
    }

    func testEveryKeyTheParserAcceptsCanBePressed() {
        // A key the action language knows but this backend can't name would fail only when a model uses it.
        let missing = KeyCodes.codes.keys.filter { Input.keysym(for: $0) == nil }.sorted()
        XCTAssertEqual(missing, [], "add these to Input.keysyms")
    }

    func testCommandIsThePlatformShortcutKey() {
        XCTAssertEqual(Input.modifierName(.command), "ctrl")
        XCTAssertEqual(Input.modifierName(.control), "ctrl")
        XCTAssertEqual(Input.modifierName(.option), "alt")
        XCTAssertEqual(Input.modifierName(.shift), "shift")
        XCTAssertNil(Input.modifierName(.function))
    }

    func testRolesMapToTheNamesTheCoreKnows() {
        let plain = Accessible.States()
        var editable = Accessible.States()
        editable.editable = true
        var multiLine = editable
        multiLine.multiLine = true
        func role(_ name: String, _ states: Accessible.States = plain, parent: String = "") -> String {
            AtspiRoles.map(name, states: states, parent: parent).role
        }
        XCTAssertEqual(role("push button"), "AXButton")
        XCTAssertEqual(role("button"), "AXButton", "GTK 4 and Chromium say button")
        XCTAssertEqual(role("text"), "AXStaticText")
        XCTAssertEqual(role("text", editable), "AXTextField", "GTK 4 entries have the text role")
        XCTAssertEqual(role("text", multiLine), "AXTextArea")
        XCTAssertEqual(role("password text"), "AXSecureTextField")
        XCTAssertEqual(role("combo box"), "AXPopUpButton")
        XCTAssertEqual(role("combo box", editable), "AXComboBox")
        XCTAssertEqual(role("menu", parent: "menu bar"), "AXMenuBarItem")
        XCTAssertEqual(role("menu"), "AXMenuItem")
        XCTAssertEqual(role("info bar"), "AXInfoBar")
        XCTAssertEqual(ObservationFormatter.roleName(role("list item")), "row")
        XCTAssertEqual(ObservationFormatter.roleName(role("page tab")), "tab")
        XCTAssertEqual(ElementLayers.layer(role: role("dialog"), subrole: nil), .dialog)
        XCTAssertEqual(ElementLayers.layer(role: role("popup menu"), subrole: nil), .menu)
    }

    func testDesktopEntryParsing() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func entry(_ text: String) throws -> AppOpener.Entry? {
            let file = directory.appendingPathComponent("\(UUID().uuidString).desktop")
            try text.write(to: file, atomically: true, encoding: .utf8)
            return AppOpener.parse(path: file.path)
        }
        let app = try entry("[Desktop Entry]\nType=Application\nName=Text Editor\nName[de]=Texteditor\nExec=editor --new-window %U\n\n[Desktop Action new]\nName=New\nExec=editor --other\n")
        XCTAssertEqual(app?.name, "Text Editor")
        XCTAssertEqual(app?.command, "editor --new-window", "field codes are dropped; other groups are ignored")
        XCTAssertEqual(app?.windowClasses.last, "editor", "the program names a window class to look for")
        let classed = try entry("[Desktop Entry]\nName=Calculator\nExec=/usr/bin/omacalc\nStartupWMClass=org.example.Calc\n")
        XCTAssertTrue(classed?.windowClasses.contains("org.example.Calc") == true)
        XCTAssertTrue(classed?.windowClasses.contains("omacalc") == true)
        XCTAssertNil(try entry("[Desktop Entry]\nName=Hidden\nExec=hidden\nNoDisplay=true\n"))
        XCTAssertNil(try entry("[Desktop Entry]\nName=No command\n"))
    }
}
