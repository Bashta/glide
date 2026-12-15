import XCTest
@testable import FreefallCore

final class InstantCommandsTests: XCTestCase {

    func testOpenSimpleNames() {
        XCTAssertEqual(InstantCommands.actions(for: "Open Safari."), [.open("Safari")])
        XCTAssertEqual(InstantCommands.actions(for: "please launch Visual Studio Code"), [.open("Visual Studio Code")])
        XCTAssertEqual(InstantCommands.actions(for: "switch to Slack"), [.open("Slack")])
        XCTAssertEqual(InstantCommands.actions(for: "go to github.com"), [.open("github.com")])
        XCTAssertEqual(InstantCommands.actions(for: "open https://example.com/a?b=1"), [.open("https://example.com/a?b=1")])
    }

    func testRequestsThatNeedTheModel() {
        for text in ["open the settings", "open Safari and search for cats", "open my last email", "go to settings",
                     "open a new folder in Finder", "send an email to Sam", "open", "scroll to the bottom", "open file.txt in Notes",
                     "delete this", "open Notes then write a list"] {
            XCTAssertNil(InstantCommands.actions(for: text), text)
        }
    }

    func testShortcutsAndScrolling() {
        XCTAssertEqual(InstantCommands.actions(for: "New tab"), [.key([KeyCombo(modifiers: [.command], key: "t")])])
        XCTAssertEqual(InstantCommands.actions(for: "undo please"), [.key([KeyCombo(modifiers: [.command], key: "z")])])
        XCTAssertEqual(InstantCommands.actions(for: "scroll down"), [.scroll(nil, dx: 0, dy: 5)])
        XCTAssertEqual(InstantCommands.actions(for: "Scroll up a lot!"), [.scroll(nil, dx: 0, dy: -15)])
    }

    func testAppNotesInTheScreenBlock() {
        let safari = ScreenObservation(appName: "Safari", bundleID: "com.apple.Safari", canvas: .unknown, elements: [])
        XCTAssertTrue(ObservationFormatter.format(safari).contains("app notes: ⌘L focuses the address bar"))
        AppNotes.custom = ["com.apple.Safari": "", "com.example.App": "Use the sidebar <b>"]
        defer { AppNotes.custom = [:] }
        XCTAssertFalse(ObservationFormatter.format(safari).contains("app notes:"), "an empty custom note hides the built-in one")
        let custom = ScreenObservation(appName: "App", bundleID: "com.example.App", canvas: .unknown, elements: [])
        XCTAssertTrue(ObservationFormatter.format(custom).contains("app notes: Use the sidebar ‹b>"), "cleaned like screen text")
        XCTAssertEqual(AppNotes.parse(Data(#"{"a": "b"}"#.utf8)), ["a": "b"])
        XCTAssertEqual(AppNotes.parse(Data("not json".utf8)), [:])
    }
}
