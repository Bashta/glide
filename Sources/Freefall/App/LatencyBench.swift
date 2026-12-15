import AppKit
import FreefallCore

/// `Freefall --bench [haiku,sonnet,opus]`: measures real model latency with the exact CLI
/// setup Freefall uses, on a canned screen. Prints a small table and exits.
///
/// Uses a few hundred tokens per model from your Claude plan.
@MainActor
enum LatencyBench {
    static func run(arguments: [String], settings: AppSettings) async -> Int32 {
        var models = [settings.model]
        if let i = arguments.firstIndex(of: "--bench"), i + 1 < arguments.count, !arguments[i + 1].hasPrefix("-") {
            models = arguments[i + 1].split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        }
        guard let base = ClaudeCLI.makeLaunchConfig(settings: settings.agentSettings) else {
            print("Claude Code CLI not found. Install Claude Code, then run claude in Terminal once to sign in.")
            return 1
        }
        print("Freefall latency bench: \(base.executablePath)")
        print("model     spawn→ready  first token  first command  turn total  commands")
        var failed = false
        for model in models {
            var config = base
            config.model = model
            let result = await measure(config: config)
            switch result {
            case let .success(rows):
                for (i, row) in rows.enumerated() {
                    let name = i == 0 ? model.padding(toLength: 9, withPad: " ", startingAt: 0) : "         "
                    let spawn = i == 0 ? fmt(row.spawnMs) : "     "
                    print("\(name) \(spawn.leftPad(11))  \(fmt(row.firstTokenMs).leftPad(11))  \(fmt(row.firstCommandMs).leftPad(13))  \(fmt(row.turnMs).leftPad(10))  \(row.commands.joined(separator: " | "))")
                }
            case let .failure(message):
                failed = true
                print("\(model): \(message)")
            }
        }
        return failed ? 1 : 0
    }

    private struct Row {
        var spawnMs: Int?
        var firstTokenMs: Int?
        var firstCommandMs: Int?
        var turnMs: Int?
        var commands: [String]
    }

    private enum Outcome {
        case success([Row])
        case failure(String)
    }

    private static let screen = """
    <screen time="12:00:00">
    app: Safari  window: "Start Page"
    canvas: 1280x800  cursor: 640,400
    menu: #1 Safari  #2 File  #3 Edit  #4 View  #5 History  #6 Bookmarks  #7 Window  #8 Help
    elements:
    #9 button "Back" @22,60 (disabled)
    #10 button "Forward" @50,60 (disabled)
    #11 field "Smart Search Field" @640,60 520x28 (focused)
    #12 button "New Tab" @1250,60
    #13 heading "Favorites" @200,180
    #14 link "Apple" @180,240
    #15 link "Wikipedia" @300,240
    running apps: Safari, Finder, Notes, Mail
    </screen>
    """

    private static let tasks = [
        "search the web for the weather in Paris",
        "open Wikipedia",
        "open a new tab",
    ]

    private static func measure(config: ClaudeLaunchConfig) async -> Outcome {
        let session = ClaudeSession(configProvider: { config }, prewarmStandby: false)
        defer { session.shutdown() }

        var rows: [Row] = []
        var ready = false
        var spawnMs: Int?
        let spawnStart = DispatchTime.now()
        var current: Row?
        var sentAt = DispatchTime.now()
        var parser = StreamingActionParser()
        var resultContinuation: CheckedContinuation<TurnResult?, Never>?
        var readyContinuation: CheckedContinuation<Void, Never>?

        func ms(since t: DispatchTime) -> Int { Int((DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1_000_000) }

        func take(_ results: [ParseResult]) {
            for r in results {
                if case let .action(a) = r {
                    if current?.firstCommandMs == nil { current?.firstCommandMs = ms(since: sentAt) }
                    current?.commands.append(a.shortDescription)
                }
            }
        }

        session.eventHandler = { event in
            switch event {
            case .initialized:
                if !ready {
                    ready = true
                    spawnMs = ms(since: spawnStart)
                    readyContinuation?.resume()
                    readyContinuation = nil
                }
            case .messageStart:
                parser.reset()
            case let .textDelta(t):
                if current?.firstTokenMs == nil { current?.firstTokenMs = ms(since: sentAt) }
                take(parser.feed(t))
            case .messageStop:
                take(parser.finish())
            case let .result(r):
                take(parser.finish())
                current?.turnMs = ms(since: sentAt)
                resultContinuation?.resume(returning: r)
                resultContinuation = nil
            default:
                break
            }
        }
        session.terminationHandler = { message in
            readyContinuation?.resume()
            readyContinuation = nil
            resultContinuation?.resume(returning: TurnResult(isError: true, subtype: "exited", text: message ?? "Claude Code exited"))
            resultContinuation = nil
        }

        do {
            try session.start()
        } catch {
            return .failure("could not launch Claude Code: \(error.localizedDescription)")
        }
        if !ready {
            await withCheckedContinuation { readyContinuation = $0 }
        }
        for (i, task) in tasks.enumerated() {
            current = Row(spawnMs: i == 0 ? spawnMs : nil, commands: [])
            sentAt = DispatchTime.now()
            do {
                try session.send(text: TurnMessage.task(task, observation: screen), imageJPEG: nil, priority: nil)
            } catch {
                return .failure("send failed: \(error.localizedDescription)")
            }
            let result = await withCheckedContinuation { resultContinuation = $0 }
            if let result, result.isError {
                let hint = result.looksLikeAuthError ? " (Claude rejected the sign-in: run claude in Terminal and sign in again)" : ""
                return .failure((result.text ?? "error") + hint)
            }
            if let row = current { rows.append(row) }
        }
        return .success(rows)
    }

    private static func fmt(_ ms: Int?) -> String {
        guard let ms else { return "—" }
        return ms >= 1000 ? String(format: "%.2f s", Double(ms) / 1000) : "\(ms) ms"
    }
}

private extension String {
    func leftPad(_ width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
}
