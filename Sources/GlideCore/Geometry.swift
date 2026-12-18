#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// The coordinate space the model works in.
///
/// Glide shows the model one display at a time, scaled to a fixed-width "canvas"
/// (e.g. 1280 px wide). Screenshots are rendered at exactly the canvas size, and every
/// coordinate in the element list is expressed in canvas pixels, so the model only ever
/// deals with one coordinate system.
///
/// Screen coordinates throughout Glide are **Quartz global display coordinates**:
/// origin at the top-left of the primary display, y grows downward, units are points.
/// This is the space used by `CGEvent` and the Accessibility API.
public struct Canvas: Sendable, Equatable {
    /// The region the canvas shows, in Quartz global points: the whole display, or for a canvas cropped to
    /// the front window (`region == .frontWindow`, see `WindowCrop`) that window's part of it.
    public var displayFrame: CGRect
    /// The canvas size in pixels (what the model sees).
    public var size: CGSize
    /// What the canvas covers.
    public var region: CanvasRegion

    public init(displayFrame: CGRect, size: CGSize, region: CanvasRegion = .display) {
        self.displayFrame = displayFrame
        self.size = size
        self.region = region
    }

    /// A canvas `maxWidth` pixels wide (never upscaled) with the display's aspect ratio.
    public static func fitting(display: CGRect, maxWidth: Int) -> Canvas {
        let width = max(1, min(CGFloat(maxWidth), display.width.rounded()))
        let scale = display.width > 0 ? width / display.width : 1
        let height = max(1, (display.height * scale).rounded())
        return Canvas(displayFrame: display, size: CGSize(width: width, height: height))
    }

    /// A canvas whose longer edge is at most `maxLongEdge` pixels (never upscaled), with the display's aspect
    /// ratio. The same as `fitting(display:maxWidth:)` for a landscape display; a portrait display gets the
    /// cap on its height instead of a picture taller than it is wide.
    public static func fitting(display: CGRect, maxLongEdge: Int) -> Canvas {
        guard display.height > display.width, display.height > 0 else {
            return fitting(display: display, maxWidth: maxLongEdge)
        }
        let height = max(1, min(CGFloat(maxLongEdge), display.height.rounded()))
        let width = max(1, (display.width * height / display.height).rounded())
        return fitting(display: display, maxWidth: Int(width))
    }

    /// Canvas pixels per screen point.
    public var scale: CGFloat {
        displayFrame.width > 0 ? size.width / displayFrame.width : 1
    }

    public func toCanvas(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - displayFrame.minX) * scale, y: (p.y - displayFrame.minY) * scale)
    }

    public func toScreen(_ p: CGPoint) -> CGPoint {
        let s = scale
        return CGPoint(x: displayFrame.minX + p.x / s, y: displayFrame.minY + p.y / s)
    }

    public func toCanvas(_ r: CGRect) -> CGRect {
        let o = toCanvas(r.origin)
        return CGRect(x: o.x, y: o.y, width: r.width * scale, height: r.height * scale)
    }

    public func toScreen(_ r: CGRect) -> CGRect {
        let o = toScreen(r.origin)
        let s = scale
        return CGRect(x: o.x, y: o.y, width: r.width / s, height: r.height / s)
    }

    /// True if a canvas point lies inside the canvas (inclusive edges, small tolerance).
    public func contains(canvasPoint p: CGPoint) -> Bool {
        p.x >= -1 && p.y >= -1 && p.x <= size.width + 1 && p.y <= size.height + 1
    }

    /// A placeholder used before the first observation.
    public static let unknown = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                       size: CGSize(width: 1280, height: 800))
}

/// What a `Canvas` covers.
public enum CanvasRegion: Sendable, Equatable {
    /// The whole display.
    case display
    /// Only the front window (see `WindowCrop`); points outside it have coordinates outside the canvas.
    case frontWindow
}

public extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
