import AppKit

/// The menu bar item: open the panel, start over, settings, setup, quit.
@MainActor
final class StatusItemController {
    private let statusItem: NSStatusItem
    private let openItem: StatusMenuItem

    init(hotKeyName: String,
         onShowPanel: @escaping () -> Void,
         onNewConversation: @escaping () -> Void,
         onSettings: @escaping () -> Void,
         onSetup: @escaping () -> Void,
         onQuit: @escaping () -> Void) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Freefall")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Freefall"
        }

        openItem = StatusMenuItem(title: "Open Freefall", handler: onShowPanel)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(openItem)
        menu.addItem(StatusMenuItem(title: "New Conversation", handler: onNewConversation))
        menu.addItem(.separator())
        menu.addItem(StatusMenuItem(title: "Settings…", keyEquivalent: ",", handler: onSettings))
        menu.addItem(StatusMenuItem(title: "Setup & Permissions…", handler: onSetup))
        menu.addItem(.separator())
        menu.addItem(StatusMenuItem(title: "Quit Freefall", keyEquivalent: "q", handler: onQuit))
        statusItem.menu = menu

        updateHotKeyName(hotKeyName)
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
