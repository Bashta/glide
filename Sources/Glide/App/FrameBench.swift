import AppKit
import GlideCore

/// `Glide --bench [models] --frames [--offline] [--rounds N] [--verbose] [--frames-image <path>]`: what change lists and window crops save, on a
/// canned multi-step Mail task (no real screen is read or sent). Prints, per step, the size of the message
/// with full element lists versus change lists, then the size of a synthetic screenshot for the whole display
/// versus the front window. Unless `--offline`, each model then gets every step as a real turn, once with full
/// lists and once with change lists (alternating for `--rounds`), and the latency and reported input tokens
/// are printed. The model's replies are ignored: every run sends the same canned screens.
@MainActor
enum FrameBench {
    static func run(arguments: [String], models: [String], options: DebugOptions, settings: AppSettings) async -> Int32 {
        let steps = Scenario.steps()
        let fullMessages = messages(steps, changeLists: false)
        let changeMessages = messages(steps, changeLists: true)
        printSizes(steps: steps, full: fullMessages, change: changeMessages)
        printScreenshotSizes(savingTo: DebugOptions.value(after: "--frames-image", in: arguments))
        guard !arguments.contains("--offline") else { return 0 }

        let rounds = max(1, Int(DebugOptions.value(after: "--rounds", in: arguments) ?? "") ?? 1)
        var failed = false
        for model in models {
            let api = DebugOptions.apiConfig(for: model, baseURL: options.baseURL, settings: settings)
            guard let config = api.config else {
                print("\(model): \(api.problem ?? "--frames measures API models only (for example opencode/deepseek-v4.1-flash-free)")")
                failed = true
                continue
            }
            print("\n# \(model): \(config.providerName), \(steps.count) steps, \(rounds) round(s), text only")
            var results: [String: [[Turn]]] = ["full": [], "change lists": []]
            for round in 0..<rounds {
                // Alternate which mode goes first, so a provider warming up or slowing down favors neither.
                var order = [("full", fullMessages), ("change lists", changeMessages)]
                if round % 2 == 1 { order.reverse() }
                for (name, list) in order {
                    switch await measure(list, makeSession: { makeAPISession(config) }) {
                    case let .success(turns): results[name, default: []].append(turns)
                    case let .failure(message):
                        print("\(model) (\(name)): \(message)")
                        failed = true
                    }
                }
            }
            for name in ["full", "change lists"] {
                printLatency(name: name, runs: results[name] ?? [], steps: steps.count, verbose: arguments.contains("--verbose"))
            }
        }
        return failed ? 1 : 0
    }

    // MARK: Messages

    /// The user message of every step, as the agent loop would write it.
    static func messages(_ steps: [Scenario.Step], changeLists: Bool) -> [String] {
        var memory = ScreenListMemory()
        var out: [String] = []
        for (index, step) in steps.enumerated() {
            let screen: String
            if changeLists {
                screen = memory.render(step.observation, forceFull: index == 0).text
            } else {
                screen = ObservationFormatter.format(step.observation)
            }
            out.append(index == 0 ? TurnMessage.task(Scenario.task, observation: screen) : TurnMessage.continuation(observation: screen))
        }
        return out
    }

    private static func printSizes(steps: [Scenario.Step], full: [String], change: [String]) {
        print("Glide frame bench: canned Mail task, \(steps.count) steps (no real screen is read or sent)")
        print("step  screen                          elements  full chars  change-list chars  saved")
        var totalFull = 0
        var totalChange = 0
        for index in steps.indices {
            let f = full[index].count
            let c = change[index].count
            totalFull += f
            totalChange += c
            let saved = f > 0 ? Int((Double(f - c) / Double(f) * 100).rounded()) : 0
            let label = steps[index].label.padding(toLength: 30, withPad: " ", startingAt: 0)
            let count = steps[index].observation.elements.count
            let cells: [String] = [String(index + 1).leftPadded(4), label, String(count).leftPadded(7),
                                   String(f).leftPadded(10), String(c).leftPadded(17), String(saved).leftPadded(4) + "%"]
            print(cells.joined(separator: "  "))
        }
        let saved = Int((Double(totalFull - totalChange) / Double(max(1, totalFull)) * 100).rounded())
        let totals: [String] = ["total".padding(toLength: 45, withPad: " ", startingAt: 0), String(totalFull).leftPadded(10),
                                String(totalChange).leftPadded(17), String(saved).leftPadded(4) + "%"]
        print(totals.joined(separator: "  "))
        // Glide's history estimate (HTTPModelHistory): UTF-8 bytes / 3, deliberately pessimistic for screens.
        let estimate = { (chars: Int) in chars / 3 + 1 }
        let fullPerStep = totalFull / steps.count
        let changePerStep = totalChange / steps.count
        let fullTokens = estimate(fullPerStep)
        let changeTokens = estimate(changePerStep)
        print("per step: \(fullPerStep) vs \(changePerStep) characters (~\(fullTokens) vs ~\(changeTokens) tokens by Glide's pessimistic estimate)")
        print("(with prompt caching most earlier turns are cache reads either way; change lists shrink each new turn and the cache writes)")
    }

    // MARK: Screenshots

    /// A synthetic display picture (no real screen): a desktop with a Mail-like window, drawn at the display
    /// canvas size, then encoded whole and cut to the window the way PerceptionEngine does.
    /// - Parameter path: Also writes the cropped synthetic picture there (`--frames-image <path>`), to look at.
    private static func printScreenshotSizes(savingTo path: String?) {
        let display = Scenario.displayCanvas
        guard let window = WindowCrop.canvas(window: Scenario.windowFrame, display: display),
              let image = Scenario.renderSyntheticScreen() else {
            print("\nscreenshot: could not render the synthetic screen")
            return
        }
        let crop = WindowCrop.cropRect(of: window, in: display)
        if let path, let data = PerceptionJPEGEncoder().jpeg(from: image, crop: crop) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
        print("\nscreenshot (synthetic picture, \(Int(display.size.width))x\(Int(display.size.height)) display canvas, window \(Int(crop.width))x\(Int(crop.height)))")
        print("picture        quality  pixels     JPEG bytes  ~image tokens (w*h/750)")
        for quality in [0.45, 0.55, 0.65] {
            let encoder = PerceptionJPEGEncoder(quality: CGFloat(quality))
            let rows: [(String, CGRect?)] = [("whole display", nil), ("front window", crop)]
            for (name, rect) in rows {
                let bytes = encoder.jpeg(from: image, crop: rect)?.count ?? 0
                let size = rect?.size ?? display.size
                let pixels = Int(size.width * size.height)
                let marker = quality == Double(PerceptionJPEGEncoder.defaultQuality) ? " (used)" : ""
                let qualityText = String(format: "%.2f", quality) + marker.padding(toLength: 7, withPad: " ", startingAt: 0)
                let cells: [String] = [name.padding(toLength: 14, withPad: " ", startingAt: 0), qualityText,
                                       String(pixels).leftPadded(8), String(bytes).leftPadded(10), String(pixels / 750).leftPadded(6)]
                print(cells.joined(separator: " "))
            }
        }
    }

    // MARK: Latency

    struct Turn {
        var firstTokenMs: Int?
        var turnMs: Int?
        var inputTokens: Int?
        var cacheReadTokens: Int?
        var cacheCreationTokens: Int?
        var outputTokens: Int?
        var reply = ""

        /// Everything the model read this turn: fresh, cached and newly cached input.
        var promptTokens: Int? {
            let parts = [inputTokens, cacheReadTokens, cacheCreationTokens].compactMap { $0 }
            return parts.isEmpty ? nil : parts.reduce(0, +)
        }
    }

    private enum Outcome {
        case success([Turn])
        case failure(String)
    }

    private static func measure(_ messages: [String], makeSession: () -> ClaudeSessioning) async -> Outcome {
        let session = makeSession()
        defer { session.shutdown() }
        var turns: [Turn] = []
        var current = Turn()
        var sentAt = DispatchTime.now()
        var continuation: CheckedContinuation<TurnResult?, Never>?
        func ms() -> Int { Int((DispatchTime.now().uptimeNanoseconds - sentAt.uptimeNanoseconds) / 1_000_000) }
        session.eventHandler = { event in
            switch event {
            case let .textDelta(text):
                if current.firstTokenMs == nil { current.firstTokenMs = ms() }
                current.reply += text
            case let .result(result):
                current.turnMs = ms()
                continuation?.resume(returning: result)
                continuation = nil
            default:
                break
            }
        }
        session.terminationHandler = { message in
            continuation?.resume(returning: TurnResult(isError: true, subtype: "exited", text: message ?? "the session ended"))
            continuation = nil
        }
        do {
            try session.start()
        } catch {
            return .failure("could not start the session: \(error.localizedDescription)")
        }
        try? await Task.sleep(nanoseconds: 3_000_000_000) // pre-warmed, as in the app
        for message in messages {
            current = Turn()
            sentAt = DispatchTime.now()
            do {
                try session.send(text: message, imageJPEG: nil, priority: nil)
            } catch {
                return .failure("send failed: \(error.localizedDescription)")
            }
            let timeout = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 90_000_000_000)
                guard !Task.isCancelled else { return }
                continuation?.resume(returning: TurnResult(isError: true, subtype: "timeout", text: "no reply within 90 s"))
                continuation = nil
            }
            let result = await withCheckedContinuation { continuation = $0 }
            timeout.cancel()
            if let result, result.isError { return .failure(result.text ?? "error") }
            current.inputTokens = result?.inputTokens
            current.cacheReadTokens = result?.cacheReadTokens
            current.cacheCreationTokens = result?.cacheCreationTokens
            current.outputTokens = result?.outputTokens
            turns.append(current)
        }
        return .success(turns)
    }

    private static func printLatency(name: String, runs: [[Turn]], steps: Int, verbose: Bool) {
        guard !runs.isEmpty else { return }
        print("\(name):")
        print("  step  first token (median)  turn (median)  prompt tokens (median)  of which uncached (median)  reply tokens (median)")
        for step in 0..<steps {
            let turns = runs.compactMap { $0.indices.contains(step) ? $0[step] : nil }
            let first = median(turns.compactMap(\.firstTokenMs))
            let total = median(turns.compactMap(\.turnMs))
            let prompt = median(turns.compactMap(\.promptTokens)).map(String.init) ?? "—"
            let fresh = median(turns.compactMap(\.inputTokens)).map(String.init) ?? "—"
            let reply = median(turns.compactMap(\.outputTokens)).map(String.init) ?? "—"
            let cells: [String] = [String(step + 1).leftPadded(4), fmt(first).leftPadded(20), fmt(total).leftPadded(13),
                                   prompt.leftPadded(22), fresh.leftPadded(26), reply.leftPadded(21)]
            print("  " + cells.joined(separator: "  "))
        }
        for (index, run) in runs.enumerated() {
            let times: [String] = run.map { fmt($0.turnMs) }
            print("  run \(index + 1) turn times: " + times.joined(separator: ", "))
        }
        if verbose, let last = runs.last {
            for (step, turn) in last.enumerated() {
                let reply = turn.reply.replacingOccurrences(of: "\n", with: " | ")
                print("  reply \(step + 1): \(reply.prefix(120))")
            }
        }
        let all = runs.flatMap { $0 }
        let firstAll = median(all.compactMap(\.firstTokenMs))
        let totalAll = median(all.compactMap(\.turnMs))
        let promptSums = runs.map { run in run.compactMap(\.promptTokens).reduce(0, +) }
        let sums = promptSums.map(String.init).joined(separator: ", ")
        print("  all steps: first token \(fmt(firstAll)), turn \(fmt(totalAll)) (medians over every turn); prompt tokens per run: \(sums)")
    }

    private static func median(_ values: [Int]) -> Int? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    private static func fmt(_ ms: Int?) -> String {
        guard let ms else { return "—" }
        return ms >= 1000 ? String(format: "%.2f s", Double(ms) / 1000) : "\(ms) ms"
    }
}

// MARK: - The canned task

extension FrameBench {
    enum Scenario {
        static let task = "reply to Dana's lunch email and say I'll be there"
        static let displayFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        static let windowFrame = CGRect(x: 180, y: 70, width: 1100, height: 760)
        static var displayCanvas: Canvas { Canvas.fitting(display: displayFrame, maxLongEdge: 1280) }

        struct Step {
            var label: String
            var observation: ScreenObservation
        }

        /// One element of a canned screen, with a stable key standing in for its AX object.
        struct Item {
            var key: String
            var info: UIElementInfo
        }

        static func steps() -> [Step] {
            let inbox = "Inbox – 42 messages"
            let compose = "Re: Lunch on Friday"
            var tracker = ElementIDTracker<String>()
            var out: [Step] = []
            func add(_ label: String, _ title: String, _ items: [Item], second: Int) {
                let elements = tracker.assign(items.map(\.info), identities: items.map(\.key), pid: 501)
                let canvas = WindowCrop.choose(display: displayCanvas,
                                               window: WindowCrop.canvas(window: windowFrame, display: displayCanvas),
                                               elements: elements)
                let observation = ScreenObservation(
                    appName: "Mail", bundleID: "com.apple.mail", pid: 501, windowTitle: title, canvas: canvas,
                    elements: elements, cursor: CGPoint(x: 700, y: 400),
                    runningApps: ["Mail", "Safari", "Finder", "Notes", "Calendar", "Messages"],
                    timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(second)))
                out.append(Step(label: label, observation: observation))
            }
            add("inbox (task)", inbox, mailWindow(selected: 1, scroll: 0), second: 0)
            add("selected Dana's message", inbox, mailWindow(selected: 0, scroll: 0), second: 4)
            add("scrolled the list", inbox, mailWindow(selected: 0, scroll: 4), second: 8)
            add("reply window opened", compose, composeWindow(body: "", focusBody: false), second: 12)
            add("typed the reply", compose, composeWindow(body: "Hi Dana, I'll be there!", focusBody: true), second: 16)
            add("looked again (no change)", compose, composeWindow(body: "Hi Dana, I'll be there!", focusBody: true), second: 19)
            add("sent: back to the inbox", inbox, mailWindow(selected: 0, scroll: 4), second: 23)
            return out
        }

        private static func item(_ key: String, _ role: String, _ label: String, x: CGFloat, y: CGFloat, w: CGFloat = 60,
                                 h: CGFloat = 22, value: String? = nil, subrole: String? = nil, enabled: Bool = true,
                                 focused: Bool = false, selected: Bool = false, menu: Bool = false) -> Item {
            let info = UIElementInfo(id: 0, role: role, subrole: subrole, label: label, value: value,
                                     frame: CGRect(x: x, y: y, width: w, height: h), enabled: enabled, focused: focused,
                                     selected: selected, isMenuBarItem: menu)
            return Item(key: key, info: info)
        }

        private static func menuBar() -> [Item] {
            let names = ["Mail", "File", "Edit", "View", "Mailbox", "Message", "Format", "Window", "Help"]
            return names.enumerated().map { (index: Int, name: String) -> Item in
                let x: CGFloat = 40 + CGFloat(index) * 60
                return item("menu-\(name)", "AXMenuBarItem", name, x: x, y: 0, w: 50, h: 24, menu: true)
            }
        }

        private static let senders = ["Dana Whitfield", "GitHub", "Priya Raman", "Dana Whitfield", "Airline Updates", "Sam Ortiz",
                                      "Newsletter", "Lena Park", "Bank", "Calendar", "Marco Rossi", "Team Updates",
                                      "Jules Martin", "Photos", "Ana Lima", "Store", "Kai Chen", "School", "Noor Haddad",
                                      "Library", "Omar Aziz", "Gym", "Tess Moore", "Pharmacy", "Ivy Brooks", "Rent",
                                      "Leo Grant", "Clinic", "Mia Lopez", "Travel"]
        private static let subjects = ["Lunch on Friday?", "[glide] CI passed on main", "Slides for Thursday", "Re: Lunch",
                                       "Your flight is confirmed", "Weekend hike", "This week in design", "Book club",
                                       "Statement ready", "Invitation: planning", "Photos from the trip", "Quarterly notes",
                                       "Draft review", "Memories", "Recipe", "Order shipped", "Code review", "Field trip form",
                                       "Dinner plans", "Books due", "Contract", "Class schedule", "Housewarming",
                                       "Prescription ready", "Podcast recs", "Receipt", "Coffee next week?",
                                       "Appointment", "Birthday", "Itinerary"]

        /// The inbox: toolbar, mailboxes, 24 visible messages from `scroll`, the selected message's text.
        static func mailWindow(selected: Int, scroll: Int) -> [Item] {
            let left = windowFrame.minX
            let top = windowFrame.minY
            var items = menuBar()
            let toolbar = ["Get Mail", "New Message", "Archive", "Delete", "Junk", "Reply", "Reply All", "Forward", "Flag"]
            for (index, name) in toolbar.enumerated() {
                let x: CGFloat = left + 260 + CGFloat(index) * 52
                items.append(item("tb-\(name)", "AXButton", name, x: x, y: top + 14, w: 40, h: 28))
            }
            items.append(item("search", "AXTextField", "Search", x: left + 860, y: top + 16, w: 220, h: 24, subrole: "AXSearchField"))
            let mailboxes = ["Inbox", "VIPs", "Flagged", "Drafts", "Sent", "Junk", "Trash", "Archive", "Receipts", "Travel", "Work"]
            for (index, name) in mailboxes.enumerated() {
                let y: CGFloat = top + 70 + CGFloat(index) * 24
                items.append(item("mb-\(name)", "AXRow", name, x: left + 8, y: y, w: 180, h: 22, selected: index == 0))
            }
            for row in 0..<24 {
                let message = scroll + row
                guard message < senders.count else { break }
                let hour: Int = 9 + message % 12
                let minute: Int = 10 + message % 50
                let label = "\(senders[message]), \(subjects[message]), \(hour):\(minute)"
                let y: CGFloat = top + 60 + CGFloat(row) * 28
                items.append(item("msg-\(message)", "AXRow", label, x: left + 200, y: y, w: 340, h: 26, selected: message == selected))
            }
            let heading = subjects[selected]
            items.append(item("body-heading", "AXHeading", heading, x: left + 560, y: top + 70, w: 500, h: 26))
            items.append(item("body-from", "AXStaticText", "From: \(senders[selected])", x: left + 560, y: top + 100, w: 300, h: 18))
            for line in 0..<10 {
                let filler = String(repeating: "lorem ipsum ", count: 3 + line % 3)
                let text = "Message \(selected) paragraph \(line + 1): " + filler
                let y: CGFloat = top + 140 + CGFloat(line) * 22
                items.append(item("body-\(line)", "AXStaticText", text, x: left + 560, y: y, w: 500, h: 18))
            }
            items.append(item("body-link", "AXLink", "View in browser", x: left + 560, y: top + 380, w: 120, h: 18))
            return items
        }

        /// The reply window: header fields, the body, the send button and the formatting bar.
        static func composeWindow(body: String, focusBody: Bool) -> [Item] {
            let left = windowFrame.minX
            let top = windowFrame.minY
            var items = menuBar()
            let canSend = !body.isEmpty
            items.append(item("c-send", "AXButton", "Send", x: left + 20, y: top + 14, w: 40, h: 28, enabled: canSend))
            let tools = ["Attach", "Format", "Photo", "Emoji", "Header Fields", "Signature"]
            for (index, name) in tools.enumerated() {
                let x: CGFloat = left + 300 + CGFloat(index) * 56
                items.append(item("c-\(name)", "AXButton", name, x: x, y: top + 14, w: 44, h: 28))
            }
            items.append(item("c-to", "AXTextField", "To:", x: left + 60, y: top + 60, w: 900, h: 22, value: "Dana Whitfield"))
            items.append(item("c-cc", "AXTextField", "Cc:", x: left + 60, y: top + 88, w: 900, h: 22, value: ""))
            items.append(item("c-subject", "AXTextField", "Subject:", x: left + 60, y: top + 116, w: 900, h: 22,
                              value: "Re: Lunch on Friday?"))
            let fonts = ["Font", "Size", "Bold", "Italic", "Underline", "Color", "Align", "List", "Indent", "Outdent"]
            for (index, name) in fonts.enumerated() {
                let x: CGFloat = left + 20 + CGFloat(index) * 50
                items.append(item("c-f-\(name)", "AXButton", name, x: x, y: top + 150, w: 40, h: 22))
            }
            items.append(item("c-body", "AXTextArea", "Message body", x: left + 20, y: top + 190, w: 1060, h: 360,
                              value: body, focused: focusBody))
            for line in 0..<6 {
                let text = "On Mon, Dana Whitfield wrote: quoted line \(line + 1) " + String(repeating: "lorem ", count: 4)
                let y: CGFloat = top + 580 + CGFloat(line) * 22
                items.append(item("c-q-\(line)", "AXStaticText", text, x: left + 40, y: y, w: 700, h: 18))
            }
            return items
        }

        /// A Mail-like screen drawn at the display canvas size (no real screen): desktop, window chrome and the
        /// inbox's text at its element positions, so the JPEG has realistic text and flat areas.
        static func renderSyntheticScreen() -> CGImage? {
            let canvas = displayCanvas
            let width = Int(canvas.size.width)
            let height = Int(canvas.size.height)
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                             bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            let cg = context.cgContext
            cg.translateBy(x: 0, y: CGFloat(height))
            cg.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
            // Desktop: a soft gradient with some icons.
            let gradient = NSGradient(starting: NSColor(calibratedRed: 0.20, green: 0.35, blue: 0.55, alpha: 1),
                                      ending: NSColor(calibratedRed: 0.55, green: 0.40, blue: 0.60, alpha: 1))
            gradient?.draw(in: NSRect(x: 0, y: 0, width: width, height: height), angle: 70)
            NSColor(white: 0.96, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: CGFloat(width), height: 24 * canvas.scale).fill()
            let window = canvas.toCanvas(windowFrame)
            NSColor.white.setFill()
            NSBezierPath(roundedRect: window, xRadius: 10, yRadius: 10).fill()
            NSColor(white: 0.93, alpha: 1).setFill()
            NSRect(x: window.minX, y: window.minY, width: window.width, height: 50 * canvas.scale).fill()
            NSColor(white: 0.97, alpha: 1).setFill()
            let toolbarHeight: CGFloat = 50 * canvas.scale
            let sidebar = NSRect(x: window.minX, y: window.minY + toolbarHeight, width: 190 * canvas.scale,
                                 height: window.height - toolbarHeight)
            sidebar.fill()
            let font = NSFont.systemFont(ofSize: 11 * canvas.scale)
            for element in mailWindow(selected: 2, scroll: 0).map(\.info) {
                let frame = canvas.toCanvas(element.frame)
                if element.selected {
                    NSColor(calibratedRed: 0.2, green: 0.45, blue: 0.95, alpha: 1).setFill()
                    frame.fill()
                }
                let color: NSColor = element.selected ? .white : (element.role == "AXButton" ? .darkGray : .black)
                let text = NSAttributedString(string: element.label, attributes: [.font: font, .foregroundColor: color])
                text.draw(with: frame.insetBy(dx: 2, dy: 1), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
            NSGraphicsContext.restoreGraphicsState()
            return rep.cgImage
        }
    }
}

private extension String {
    func leftPadded(_ width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
}
