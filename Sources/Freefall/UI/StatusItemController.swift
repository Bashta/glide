import AppKit

/// The menu bar item: open the panel, stop the task, start over, settings, setup, quit.
@MainActor
final class StatusItemController {
    private let statusItem: NSStatusItem
    private let openItem: StatusMenuItem
    private let stopItem: StatusMenuItem
    private var isBusy = false

    init(hotKeyName: String,
         onShowPanel: @escaping () -> Void,
         onStopTask: @escaping () -> Void,
         onNewConversation: @escaping () -> Void,
         onSettings: @escaping () -> Void,
         onSetup: @escaping () -> Void,
         onQuit: @escaping () -> Void) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        openItem = StatusMenuItem(title: "Open Freefall", handler: onShowPanel)
        stopItem = StatusMenuItem(title: "Stop Task", handler: onStopTask)
        stopItem.isEnabled = false
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(openItem)
        menu.addItem(stopItem)
        menu.addItem(StatusMenuItem(title: "New Conversation", handler: onNewConversation))
        menu.addItem(.separator())
        menu.addItem(StatusMenuItem(title: "Settings…", keyEquivalent: ",", handler: onSettings))
        menu.addItem(StatusMenuItem(title: "Setup & Permissions…", handler: onSetup))
        menu.addItem(.separator())
        menu.addItem(StatusMenuItem(title: "Quit Freefall", keyEquivalent: "q", handler: onQuit))
        statusItem.menu = menu

        updateHotKeyName(hotKeyName)
        applySymbol()
    }

    /// While a task runs (even with the bar minimized) the icon shows motion and Stop Task is enabled.
    func setBusy(_ busy: Bool) {
        guard busy != isBusy else { return }
        isBusy = busy
        stopItem.isEnabled = busy
        applySymbol()
    }

    private func applySymbol() {
        guard let button = statusItem.button else { return }
        let name = isBusy ? "cursorarrow.motionlines" : "cursorarrow.rays"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: isBusy ? "Freefall is working" : "Freefall")
            ?? NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Freefall")
        image?.isTemplate = true
        button.image = image
        button.toolTip = isBusy ? "Freefall is working" : "Freefall"
    }

    /// Shows the current global shortcut next to "Open Freefall".
    func updateHotKeyName(_ name: String) {
        let title = "Open Freefall"
        guard !name.isEmpty else {
            openItem.attributedTitle = nil
            openItem.title = title
            return
        }
        let font = NSFont.menuFont(ofSize: 0)
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .right, location: 200)]
        let attributed = NSMutableAttributedString(string: title, attributes: [.font: font, .paragraphStyle: paragraph])
        attributed.append(NSAttributedString(string: "\t\(name)", attributes: [
            .font: font,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]))
        openItem.title = title
        openItem.attributedTitle = attributed
    }
}

/// A menu item that runs a closure.
private final class StatusMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String = "", handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: keyEquivalent)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func run() {
        handler()
    }
}
