import AppKit

if CommandLine.arguments.contains("--version") {
    print("Freefall 0.1.0")
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    // Menu-bar utility: no Dock icon, and the panel never steals focus from the app you're using.
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) {
        app.run()
    }
}
