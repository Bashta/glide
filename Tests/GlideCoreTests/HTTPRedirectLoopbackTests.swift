import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import GlideCore

/// Checks the redirect guard over real HTTP, against `Fixtures/redirect-server.py`: a loopback server that
/// redirects every request to a second one on another port (another origin). The stubbed tests in
/// `HTTPModelHardeningSessionTests` cover the same rule but can't run on Linux, where Foundation traps on a
/// stubbed redirect; this one runs everywhere and uses the session the app uses.
@MainActor
final class HTTPRedirectLoopbackTests: XCTestCase {
    static let key = "sk-test-KEY-0123456789abcdef"

    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/redirect-server.py").path

    private var process: Process!
    private var stdin: Pipe!
    private var origin: URL!
    private var collectorPort = 0
    private var session: HTTPModelSession?
    private var events: [ClaudeEvent] = []

    override func setUp() async throws {
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", Self.fixture]
        stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        // The fixture prints its two ports once both servers are listening.
        var line = Data()
        while let byte = try stdout.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data("\n".utf8) {
            line.append(byte)
        }
        let ports = String(decoding: line, as: UTF8.self).split(separator: " ").compactMap { Int($0) }
        guard ports.count == 2 else { throw XCTSkip("python3 isn't available to run the redirect fixture") }
        origin = try XCTUnwrap(URL(string: "http://127.0.0.1:\(ports[0])"))
        collectorPort = ports[1]
        events = []
    }

    override func tearDown() async throws {
        session?.shutdown()
        session = nil
        try? stdin.fileHandleForWriting.close()
        process.terminate()
    }

    /// What reached the second server, as the fixture recorded it.
    private func collectorHits() async throws -> [[String: Any]] {
        let (data, _) = try await URLSession.shared.data(from: origin.appendingPathComponent("hits"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    func testStreamedTurnDoesNotFollowACrossOriginRedirect() async throws {
        let config = ModelPreset.customOpenAI.makeConfig(model: "some-model", apiKey: Self.key, systemPrompt: "S",
                                                         baseURL: origin.appendingPathComponent("v1"))
        let session = HTTPModelSession(configProvider: { config }, urlSession: HTTPModelSession.makeURLSession(),
                                       effortStore: .inMemoryOnly)
        session.retryPolicy = .none
        session.eventHandler = { [unowned self] in self.events.append($0) }
        self.session = session
        try session.send(text: "<screen>secret document</screen>", imageJPEG: nil, priority: nil)
        var result: TurnResult?
        await waitUntil(timeout: 10, "result") {
            result = self.events.compactMap { if case let .result(r) = $0 { return r } else { return nil } }.last
            return result != nil
        }
        let turn = try XCTUnwrap(result)
        XCTAssertTrue(turn.isError)
        let text = turn.text ?? ""
        XCTAssertTrue(text.contains("redirected the request to another server (127.0.0.1)"), text)
        let hits = try await collectorHits()
        XCTAssertTrue(hits.isEmpty, "the redirect target got \(hits)")
    }

    func testListModelsDoesNotFollowACrossOriginRedirect() async throws {
        let config = ModelPreset.customOpenAI.makeConfig(model: "some-model", apiKey: Self.key, systemPrompt: "S",
                                                         baseURL: origin.appendingPathComponent("v1"))
        do {
            _ = try await HTTPModelSession.listModels(config, modelsURL: origin.appendingPathComponent("v1/models"),
                                                      urlSession: HTTPModelSession.makeURLSession())
            XCTFail("expected a redirect error")
        } catch let error as ModelListingError {
            XCTAssertTrue(error.message.contains("redirected the request to another server"), error.message)
        }
        let hits = try await collectorHits()
        XCTAssertTrue(hits.isEmpty, "the redirect target got \(hits)")
    }
}
