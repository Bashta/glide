import Foundation

/// Maps AT-SPI role names to the macOS accessibility role names `GlideCore` already understands, so the
/// element list, the layer rules and the prompt read the same on both platforms.
enum AtspiRoles {
    struct Mapped {
        var role: String
        var subrole: String?
    }

    static func map(_ name: String, states: Accessible.States, parent: String) -> Mapped {
        switch name {
        case "push button", "button", "toggle button", "push button menu": return Mapped(role: "AXButton")
        case "check box": return Mapped(role: "AXCheckBox")
        case "switch": return Mapped(role: "AXSwitch")
        case "radio button": return Mapped(role: "AXRadioButton")
        case "password text": return Mapped(role: "AXSecureTextField")
        case "entry", "spin button": return Mapped(role: "AXTextField")
        case "text": return Mapped(role: states.editable ? (states.multiLine ? "AXTextArea" : "AXTextField") : "AXStaticText")
        case "terminal": return Mapped(role: "AXTextArea")
        case "combo box": return Mapped(role: states.editable ? "AXComboBox" : "AXPopUpButton")
        case "link": return Mapped(role: "AXLink")
        case "menu item", "check menu item", "radio menu item", "tearoff menu item": return Mapped(role: "AXMenuItem")
        case "menu": return Mapped(role: parent == "menu bar" ? "AXMenuBarItem" : "AXMenuItem")
        case "popup menu": return Mapped(role: "AXMenu")
        case "menu bar": return Mapped(role: "AXMenuBar")
        case "label", "static", "paragraph", "caption": return Mapped(role: "AXStaticText")
        case "heading": return Mapped(role: "AXHeading")
        case "image", "icon": return Mapped(role: "AXImage")
        case "slider": return Mapped(role: "AXSlider")
        case "table cell", "column header", "row header", "table column header", "table row header": return Mapped(role: "AXCell")
        case "table row": return Mapped(role: "AXRow")
        case "tree item", "list item": return Mapped(role: "AXOutlineRow")
        case "page tab": return Mapped(role: "AXTab")
        case "page tab list": return Mapped(role: "AXTabGroup")
        case "tool bar": return Mapped(role: "AXToolbar")
        case "dialog", "alert", "file chooser", "color chooser", "font chooser": return Mapped(role: "AXDialog")
        case "frame", "window": return Mapped(role: "AXWindow")
        case "document web": return Mapped(role: "AXWebArea")
        case "scroll pane": return Mapped(role: "AXScrollArea")
        case "scroll bar": return Mapped(role: "AXScrollBar")
        case "list", "list box": return Mapped(role: "AXList")
        case "table", "tree table", "tree": return Mapped(role: "AXTable")
        case "progress bar": return Mapped(role: "AXProgressIndicator")
        case "separator": return Mapped(role: "AXSplitter")
        case "panel", "filler", "section", "grouping", "form", "landmark": return Mapped(role: "AXGroup")
        default:
            // "info bar" becomes "AXInfoBar", which the formatter prints as "infobar".
            let camel = name.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
            return Mapped(role: "AX" + camel)
        }
    }

    /// Controls the model can act on.
    static let interactive: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSecureTextField", "AXCheckBox", "AXRadioButton",
        "AXPopUpButton", "AXComboBox", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXSlider", "AXTab", "AXSwitch",
    ]

    /// Rows and cells: listed when they have a name, because lists and file views are made of them.
    static let structure: Set<String> = ["AXOutlineRow", "AXRow", "AXCell"]

    /// Text shown to the model for context (a limited number of them).
    static let text: Set<String> = ["AXStaticText", "AXHeading"]

    /// Unlabeled controls of these roles borrow the text of their first named descendant.
    static let childLabel: Set<String> = ["AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXTab", "AXOutlineRow", "AXRow", "AXCell", "AXMenuItem"]

    /// Roles whose subtree is never worth walking.
    static let leaf: Set<String> = [
        "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXTextField", "AXSecureTextField", "AXTextArea",
        "AXSlider", "AXSwitch", "AXTab", "AXStaticText", "AXHeading", "AXImage", "AXScrollBar", "AXSplitter",
        "AXProgressIndicator", "AXPopUpButton", "AXComboBox",
    ]

    static let toggles: Set<String> = ["AXCheckBox", "AXRadioButton", "AXSwitch"]
}
