#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Smaller screenshots for a task inside one window: the canvas is cropped to the front window.
///
/// The cropped canvas keeps the display canvas's scale and sits on whole pixels of it, so its picture is
/// exactly a rectangle cut out of the display picture (no resampling), and `toScreen` maps every canvas
/// point back to the same screen point the display canvas would. The element list and the screenshot share
/// the cropped canvas's coordinates (0,0 = the window's top-left corner), so the model still works in one
/// coordinate space per screen.
///
/// The crop is used only when it saves a real share of the picture, and only when every listed element
/// (menu bar aside) lies inside the window: an open menu or popover that hangs over the window's edge, or
/// a panel beside it, would be cut off, so such a screen keeps the whole display.
public enum WindowCrop {
    /// The crop must leave out at least this share of the display canvas's pixels.
    public static let minSavedFraction: CGFloat = 0.25
    /// Smaller windows (in canvas pixels) are not cropped to: too little context around a tiny panel.
    public static let minimumSize = CGSize(width: 320, height: 200)

    /// The canvas for `window` (Quartz points) inside `display` (a whole-display canvas), or nil when there
    /// is no window, it is off the display, too small, or covers so much that cropping saves little.
    public static func canvas(window: CGRect?, display: Canvas) -> Canvas? {
        guard display.region == .display, let window, let pixels = pixelRect(of: window, in: display) else { return nil }
        guard pixels.width >= minimumSize.width, pixels.height >= minimumSize.height else { return nil }
        let displayPixels = display.size.width * display.size.height
        guard displayPixels > 0, pixels.width * pixels.height <= displayPixels * (1 - minSavedFraction) else { return nil }
        let scale = display.scale
        let frame = CGRect(x: display.displayFrame.minX + pixels.minX / scale,
                           y: display.displayFrame.minY + pixels.minY / scale,
                           width: pixels.width / scale, height: pixels.height / scale)
        return Canvas(displayFrame: frame, size: pixels.size, region: .frontWindow)
    }

    /// The whole-pixel rectangle of the display canvas that covers `window` (clipped to the display), or nil
    /// when the window is not on it. Edges round outward, so the window is never cut.
    public static func pixelRect(of window: CGRect, in display: Canvas) -> CGRect? {
        let visible = window.standardized.intersection(display.displayFrame)
        guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { return nil }
        let scale = display.scale
        let minX = max(0, ((visible.minX - display.displayFrame.minX) * scale).rounded(.down))
        let minY = max(0, ((visible.minY - display.displayFrame.minY) * scale).rounded(.down))
        let maxX = min(display.size.width, ((visible.maxX - display.displayFrame.minX) * scale).rounded(.up))
        let maxY = min(display.size.height, ((visible.maxY - display.displayFrame.minY) * scale).rounded(.up))
        guard maxX > minX, maxY > minY else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Where a cropped canvas lies in the display canvas's picture, in that picture's pixels (top-left
    /// origin): the rectangle to cut out of a frame captured at `display.size`.
    public static func cropRect(of window: Canvas, in display: Canvas) -> CGRect {
        let origin = display.toCanvas(window.displayFrame.origin)
        return CGRect(x: origin.x.rounded(), y: origin.y.rounded(), width: window.size.width, height: window.size.height)
    }

    /// True when every element but the menu bar's has its center inside `canvas` (1 pt of slack), so the
    /// cropped picture shows everything the list names.
    public static func covers(_ elements: [UIElementInfo], canvas: Canvas) -> Bool {
        let region = canvas.displayFrame.insetBy(dx: -1, dy: -1)
        return elements.allSatisfy { $0.isMenuBarItem || region.contains($0.frame.center) }
    }

    /// The canvas to use for one look: the window crop when `window` allows one and it shows every element,
    /// else the display canvas.
    public static func choose(display: Canvas, window: Canvas?, elements: [UIElementInfo]) -> Canvas {
        guard let window, covers(elements, canvas: window) else { return display }
        return window
    }
}
