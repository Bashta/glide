import Foundation
import GlideCore

/// Builds `<screen>` observations on a wlroots desktop: Hyprland says which window is in front and where
/// it is, AT-SPI lists its controls, and `grim` takes the picture.
@MainActor
final class LinuxPerception: Perceiving {
    /// The longer edge of the canvas (and of screenshots), in pixels.
    var maxLongEdge = 1280
    /// How long one look may spend reading the accessibility tree.
    var treeBudget: TimeInterval = 0.6
    /// For debugging: look at the first window of this class instead of the active one.
    var windowClassOverride: String?

    /// The elements of the most recent look, by id, for the executor to act on.
    private(set) var lastElements: [Int: PerceivedElement] = [:]
    /// The canvas and window of the most recent look: what the model's coordinates and keys refer to.
    private(set) var lastCanvas: Canvas?
    private(set) var lastWindow: HyprWindow?

    private var numbering = ElementNumbering()
    /// Keep element ids in a file between runs of the command-line modes (see `ElementNumbering.sharedFile`).
    var sharesNumbering = false {
        didSet { if sharesNumbering { numbering = .load(from: ElementNumbering.sharedFile) } }
    }
    private let queue = DispatchQueue(label: "app.glide.perception")

    func observe(includeScreenshot: Bool) async -> ScreenObservation {
        await observe(includeScreenshot: includeScreenshot, wholeDisplay: false)
    }

    func observe(includeScreenshot: Bool, wholeDisplay: Bool) async -> ScreenObservation {
        await look(wholeDisplay: wholeDisplay) { _ in includeScreenshot }
    }

    func observe(screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool) async -> ScreenObservation {
        await look(wholeDisplay: false, screenshotIf: needsScreenshot)
    }

    func observe(screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool,
                 wholeDisplay: Bool) async -> ScreenObservation {
        await look(wholeDisplay: wholeDisplay, screenshotIf: needsScreenshot)
    }

    private func look(wholeDisplay: Bool,
                      screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool) async -> ScreenObservation {
        let maxLongEdge = maxLongEdge
        let budget = treeBudget
        let override = windowClassOverride
        var (observation, elements, window): (ScreenObservation, [PerceivedElement], HyprWindow?) = await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Self.capture(wholeDisplay: wholeDisplay, maxLongEdge: maxLongEdge,
                                                            budget: budget, windowClass: override,
                                                            screenshotIf: needsScreenshot))
            }
        }
        numbering.number(&elements, window: window?.address ?? "")
        if sharesNumbering { numbering.save(to: ElementNumbering.sharedFile) }
        observation.elements = elements.map(\.info)
        lastCanvas = observation.canvas
        lastWindow = window
        lastElements = Dictionary(elements.map { ($0.info.id, $0) }, uniquingKeysWith: { first, _ in first })
        return observation
    }

    private nonisolated static func capture(wholeDisplay: Bool, maxLongEdge: Int, budget: TimeInterval, windowClass: String?,
                                            screenshotIf needsScreenshot: (ScreenObservation) -> Bool)
        -> (ScreenObservation, [PerceivedElement], HyprWindow?) {
        let started = Date()
        let windows = Hyprland.windows()
        let monitors = Hyprland.monitors()
        // A window asked for by class is that window or nothing: falling back to the front window would send
        // the keys that follow to whatever the user is working in.
        let window = windowClass.map { wanted in windows.first { $0.appClass.caseInsensitiveCompare(wanted) == .orderedSame } }
            ?? Hyprland.activeWindow()
        let monitor = monitors.first { $0.id == window?.monitor } ?? monitors.first { $0.isFocused } ?? monitors.first
        let display = monitor?.frame ?? CGRect(x: 0, y: 0, width: 1920, height: 1080)

        let reading = window.map { AtspiReader.read(window: $0, budget: budget) } ?? TreeReading()
        var canvas = Canvas.fitting(display: display, maxLongEdge: maxLongEdge)
        // A window is shown at its own scale rather than cut out of the display picture: on a wide monitor
        // the display picture is too small to read.
        if !wholeDisplay, let window {
            let visible = window.frame.intersection(display)
            if !visible.isNull, visible.width >= 1, visible.height >= 1 {
                // A very wide window gets a larger picture, up to the size vision models take without
                // shrinking it again, so its text stays readable.
                let longEdge = min(1568, max(maxLongEdge, Int(max(visible.width, visible.height) / 2)))
                canvas = Canvas.fitting(display: visible, maxLongEdge: longEdge)
                canvas.region = .frontWindow
            }
        }
        var seen = Set<String>()
        let running = windows.map { displayName(forClass: $0.appClass) }.filter { !$0.isEmpty && seen.insert($0).inserted }
        var observation = ScreenObservation(
            appName: window.map { displayName(forClass: $0.appClass) } ?? "Desktop",
            bundleID: window?.appClass, pid: window?.pid ?? 0, windowTitle: window?.title, canvas: canvas,
            elements: reading.elements.map(\.info), cursor: Hyprland.cursor() ?? .zero, runningApps: running,
            truncated: reading.truncated, accessibilityAvailable: Accessible.desktop() != nil,
            screenRecordingAvailable: Screenshot.isAvailable)
        if observation.screenRecordingAvailable, needsScreenshot(observation) {
            observation.screenshotJPEG = Screenshot.capture(canvas)
        }
        observation.captureMilliseconds = Int(Date().timeIntervalSince(started) * 1000)
        return (observation, reading.elements, window)
    }

    /// A window class as a name to show the model: "org.gnome.Nautilus" becomes "Nautilus".
    nonisolated static func displayName(forClass appClass: String) -> String {
        let last = appClass.split(separator: ".").last.map(String.init) ?? appClass
        return last.prefix(1).uppercased() + last.dropFirst()
    }
}

/// Screenshots through `grim`, which captures a region of a wlroots compositor's output.
enum Screenshot {
    static let isAvailable = Subprocess.exists("grim")

    /// A JPEG of the canvas's region, scaled to the canvas's size.
    static func capture(_ canvas: Canvas) -> Data? {
        let r = canvas.displayFrame
        let geometry = "\(Int(r.minX.rounded())),\(Int(r.minY.rounded())) \(Int(r.width.rounded()))x\(Int(r.height.rounded()))"
        let scale = String(format: "%.6f", Double(canvas.scale))
        guard let result = Subprocess.run("grim", ["-g", geometry, "-s", scale, "-t", "jpeg", "-q", "80", "-"]),
              result.succeeded, !result.output.isEmpty else { return nil }
        return result.output
    }
}
