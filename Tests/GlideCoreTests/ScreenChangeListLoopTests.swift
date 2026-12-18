#if canImport(CoreGraphics)
import CoreGraphics
#endif
import XCTest
@testable import GlideCore

/// The agent loop writing screens as change lists (`ScreenListMemory`) and checking targets against the whole screen.
@MainActor
final class ScreenChangeListLoopTests: XCTestCase {
    private var session: MockSession!
    private var perception: MockPerception!
    private var executor: MockExecutor!
    private var ui: MockUI!
    private var settings = AgentSettings(screenshotPolicy: .auto, settleDelayMs: 0, sparseElementThreshold: 5, instantCommands: false)
    private var controller: AgentController!

    override func setUp() async throws {
        session = MockSession()
        perception = MockPerception()
        perception.fixedWindowTitle = "Same"
        executor = MockExecutor()
        ui = MockUI()
        controller = AgentController(session: session, perception: perception, executor: executor, ui: ui,
                                     settings: { [unowned self] in self.settings })
        controller.settleRechecks = [.milliseconds(5), .milliseconds(10)]
        controller.settleQuiet = .milliseconds(5)
        controller.settleCap = .milliseconds(40)
        controller.settleCapAfterOpen = .milliseconds(40)
    }

    override func tearDown() async throws {
        controller = nil
    }

    private func click(_ id: Int) -> Action { .click(.element(id), button: .left, count: 1, modifiers: []) }

    private func isFull(_ text: String) -> Bool { text.contains("\nelements:\n") }

    private func startTask(_ text: String = "tidy the inbox") async {
        controller.submit(text, source: .typed)
        await waitUntil("first message") { session.sent.count == 1 }
    }

    func testTheTaskGoesOutInFullAndTheSameWindowAfterwardsAsAChangeList() async {
        await startTask()
        XCTAssertTrue(isFull(session.sentTexts[0]))
        perception.labels[4] = "Archive"
        session.reply("click #3\n")
        await waitUntil("second message") { session.sent.count == 2 }
        let second = session.sentTexts[1]
        XCTAssertFalse(isFull(second), second)
        XCTAssertTrue(second.contains("elements: same window as the full list at"), second)
        XCTAssertTrue(second.contains("changed:\n#4 button \"Archive\""), second)
        XCTAssertFalse(second.contains("#5 button"), "unchanged elements are not repeated")
        XCTAssertTrue(second.hasSuffix("Continue the task. Reply with commands only."))
    }

    func testAnotherWindowGoesOutInFull() async {
        perception.fixedWindowTitle = nil // "Window 1", "Window 2", …
        await startTask()
        session.reply("click #3\n")
        await waitUntil("second message") { session.sent.count == 2 }
        XCTAssertTrue(isFull(session.sentTexts[1]))
    }

    func testIdsListedOnlyInTheFullListStillWorkAndRemovedOnesAreRefused() async {
        await startTask()
        perception.elementCount = 18 // #19 and #20 disappear
        session.reply("click #3\n")
        await waitUntil("second message") { session.sent.count == 2 }
        let second = session.sentTexts[1]
        XCTAssertTrue(second.contains("removed: #19 #20"), second)
        XCTAssertFalse(second.contains("#5 button"))
        // #5 is only in the full list, unchanged: it is on the latest screen and runs.
        session.reply("click #5\n")
        await waitUntil("third message") { session.sent.count == 3 }
        XCTAssertEqual(executor.enqueued, [click(3), click(5)])
        // #20 was removed: refused before it runs, like any id not on the screen.
        session.reply("click #20\n")
        await waitUntil("fourth message") { session.sent.count == 4 }
        XCTAssertEqual(executor.enqueued, [click(3), click(5)])
        let fourth = session.sentTexts[3]
        XCTAssertTrue(fourth.contains("no #20 in the latest screen"), fourth)
        XCTAssertTrue(isFull(fourth), "after a refused step the model gets the whole list again")
    }

    func testAFailedStepSendsTheFullList() async {
        await startTask()
        executor.failNext = "#1 is no longer on screen"
        session.reply("click #1\n")
        await waitUntil("second message") { session.sent.count == 2 }
        XCTAssertTrue(isFull(session.sentTexts[1]))
        session.reply("click #2\n")
        await waitUntil("third message") { session.sent.count == 3 }
        XCTAssertFalse(isFull(session.sentTexts[2]), "back to change lists once a step worked")
    }

    func testASessionThatMayHaveDroppedOldScreensGetsFullLists() async {
        session.keepsEarlierScreens = false
        await startTask()
        session.reply("click #3\n")
        await waitUntil("second message") { session.sent.count == 2 }
        XCTAssertTrue(isFull(session.sentTexts[1]))
    }

    func testALargeConversationGetsFullLists() async {
        await startTask()
        session.reply("click #3\n", result: TurnResult(isError: false, subtype: "success", text: "", inputTokens: 120_000))
        await waitUntil("second message") { session.sent.count == 2 }
        XCTAssertTrue(isFull(session.sentTexts[1]))
    }

    func testAFormatReminderCarriesTheFullList() async {
        await startTask()
        session.reply("click #3\n")
        await waitUntil("second message") { session.sent.count == 2 }
        session.reply("key cmd+bogus\n")
        await waitUntil("reminder") { session.sent.count == 3 }
        XCTAssertTrue(session.sentTexts[2].contains("Your last reply could not be run"), session.sentTexts[2])
        XCTAssertTrue(isFull(session.sentTexts[2]))
    }

    func testANewTaskAndASteerGoOutInFull() async {
        await startTask()
        session.reply("click #3\n")
        await waitUntil("second message") { session.sent.count == 2 }
        controller.submit("actually archive it", source: .typed)
        session.push(.result(.interrupted)) // the turn the steer interrupted
        await waitUntil("steer") { session.sent.count == 3 }
        XCTAssertTrue(session.sentTexts[2].contains("New instruction while you were working"))
        XCTAssertTrue(isFull(session.sentTexts[2]))
        session.reply("done")
        await waitUntil { controller.phase == .idle }
        await startTaskAgain()
        XCTAssertTrue(isFull(session.sentTexts[3]))
    }

    private func startTaskAgain() async {
        controller.submit("next task", source: .typed)
        await waitUntil("task message") { session.sent.count == 4 }
    }

    func testTheScreenAfterATakeoverGoesOutInFull() async {
        await startTask()
        session.push(.messageStart, .textDelta("click #1\n"))
        controller.userTookOver()
        session.push(.messageStop, .result(.interrupted))
        controller.userResumed()
        await waitUntil("continuation after resume") { session.sent.count == 2 }
        XCTAssertTrue(isFull(session.sentTexts[1]))
    }

    func testANewConversationStartsWithAFullList() async {
        await startTask()
        session.reply("done")
        await waitUntil { controller.phase == .idle }
        controller.newConversation()
        controller.submit("again", source: .typed)
        await waitUntil("task") { session.sent.count == 2 }
        XCTAssertTrue(isFull(session.sentTexts[1]))
    }
}
