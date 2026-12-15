import CoreGraphics
import XCTest
@testable import FreefallCore

final class RiskGateTests: XCTestCase {

    /// 1:1 canvas so points are easy to read.
    private let canvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))

    private func screen(app: String = "Mail", bundleID: String? = "com.apple.mail", _ elements: [UIElementInfo] = []) -> ScreenObservation {
        ScreenObservation(appName: app, bundleID: bundleID, canvas: canvas, elements: elements)
    }

    private func element(_ id: Int, _ label: String, role: String = "AXButton",
                         frame: CGRect = CGRect(x: 0, y: 0, width: 60, height: 20)) -> UIElementInfo {
        UIElementInfo(id: id, role: role, label: label, frame: frame)
    }

    private func click(_ target: Target, _ button: MouseButton = .left) -> Action {
        .click(target, button: button, count: 1, modifiers: [])
    }

    func testRiskyButtons() {
        let s = screen([
            element(1, "Send"), element(2, "Delete…"), element(3, "Buy Now – $9.99"), element(4, "Sender"),
            element(5, "How to delete files on your Mac", role: "AXLink"), element(6, "Send a message", role: "AXTextArea"),
            element(7, "Place your order", role: "AXLink"), element(8, "Archive"), element(9, "Send", role: "AXStaticText"),
        ])
        func question(_ id: Int) -> String? { RiskGate.question(for: click(.element(id)), screen: s, openedApp: nil) }
        XCTAssertEqual(question(1), "Click “Send” in Mail?")
        XCTAssertEqual(question(2), "Click “Delete…” in Mail?")
        XCTAssertEqual(question(3), "Click “Buy Now – $9.99” in Mail?")
        XCTAssertNil(question(4), "whole words only")
        XCTAssertNil(question(5), "a long link text is not a button label")
        XCTAssertNil(question(6), "a chat field's placeholder is not a send button")
        XCTAssertEqual(question(7), "Click “Place your order” in Mail?")
        XCTAssertNil(question(8))
        XCTAssertNil(question(9))
        XCTAssertNil(RiskGate.question(for: click(.element(1), .right), screen: s, openedApp: nil), "a right-click opens a menu")
        XCTAssertNil(RiskGate.question(for: click(.element(42)), screen: s, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: click(.element(1)), screen: nil, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: .move(.element(1)), screen: s, openedApp: nil))
    }

    func testPointClickOnARiskyButton() {
        let send = element(1, "Send", frame: CGRect(x: 1000, y: 700, width: 80, height: 30))
        let pane = element(2, "Compose area", frame: CGRect(x: 0, y: 0, width: 1280, height: 800))
        let s = screen([pane, send])
        XCTAssertEqual(RiskGate.question(for: click(.point(CGPoint(x: 1040, y: 715))), screen: s, openedApp: nil),
                       "Click “Send” in Mail?")
        XCTAssertNil(RiskGate.question(for: click(.point(CGPoint(x: 200, y: 200))), screen: s, openedApp: nil))
    }

    func testReturnSendsInMessagingApps() {
        let slack = screen(app: "Slack", bundleID: "com.tinyspeck.slackmacgap")
        let notes = screen(app: "Notes", bundleID: "com.apple.Notes")
        let enter = Action.key([KeyCombo(key: "return")])
        let lineBreak = Action.key([KeyCombo(modifiers: [.shift], key: "return")])
        XCTAssertEqual(RiskGate.question(for: enter, screen: slack, openedApp: nil), "Press Return in Slack? It sends the message.")
        XCTAssertNil(RiskGate.question(for: lineBreak, screen: slack, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: enter, screen: notes, openedApp: nil))
        XCTAssertEqual(RiskGate.question(for: .type("Hi Sam,\nRunning late"), screen: slack, openedApp: nil),
                       "Type “Hi Sam, ⏎ Running late” in Slack? Return sends the message.")
        XCTAssertNotNil(RiskGate.question(for: .set(.element(3), "a\nb"), screen: slack, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: .type("Hi Sam"), screen: slack, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: .type("line one\nline two"), screen: notes, openedApp: nil))
        // An `open` earlier in the batch decides where keys and text go.
        XCTAssertEqual(RiskGate.question(for: .type("hi\n"), screen: notes, openedApp: "Messages"),
                       "Type “hi ⏎ ” in Messages? Return sends the message.")
        XCTAssertNil(RiskGate.question(for: .type("hi\n"), screen: slack, openedApp: "Safari"))
    }

    func testSendShortcuts() {
        let notes = screen(app: "Notes", bundleID: "com.apple.Notes")
        XCTAssertEqual(RiskGate.question(for: .key([KeyCombo(modifiers: [.command], key: "return")]), screen: notes, openedApp: nil),
                       "Press ⌘Return in Notes? It usually sends or submits.")
        let sendMail = Action.key([KeyCombo(modifiers: [.command, .shift], key: "d")])
        XCTAssertEqual(RiskGate.question(for: sendMail, screen: screen(), openedApp: nil), "Send the message (⇧⌘D)?")
        XCTAssertNil(RiskGate.question(for: sendMail, screen: notes, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: .key([KeyCombo(modifiers: [.command], key: "t")]), screen: notes, openedApp: nil))
    }
}
