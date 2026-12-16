import AppKit

if CommandLine.arguments.contains("--version") {
    print("Glide 0.1.0")
    exit(0)
}

// Carry settings, API keys and app files over from the old name (Freefall) before anything reads them.
// `--panel-snapshot` must never touch the Keychain.
LegacyDataMigration.runIfNeeded(touchKeychain: !CommandLine.arguments.contains("--panel-snapshot"))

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
