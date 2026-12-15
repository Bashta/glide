#!/usr/bin/env swift
// Draws the Freefall app icon into an .iconset folder.
//
//   swift scripts/make_icon.swift <output.iconset>
//   iconutil -c icns <output.iconset> -o AppIcon.icns
//
// A dark rounded square with a warm-orange pointer falling through three motion streaks.
// Everything is drawn with CoreGraphics in a 1024-unit design space (y pointing down) and
// rendered separately at each size, so small sizes stay crisp.

import CoreGraphics
import Foundation
import ImageIO

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: swift make_icon.swift <output.iconset>\n".utf8))
    exit(2)
}
let outputDirectory = URL(fileURLWithPath: arguments[1], isDirectory: true)

guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
    FileHandle.standardError.write(Data("error: sRGB color space unavailable\n".utf8))
    exit(1)
}

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha)
}

func gradient(_ colors: [CGColor], locations: [CGFloat]) -> CGGradient? {
    CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: locations)
}

// MARK: - Shapes (design space: 1024 x 1024, origin top-left)

/// The rounded square of the macOS icon grid: 824 units with a 100-unit margin for the shadow.
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tileRadius: CGFloat = 185

/// The classic pointer outline in pointer units (tip at the origin).
let pointerOutline: [CGPoint] = [
    CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 16), CGPoint(x: 3.8, y: 12.4), CGPoint(x: 6.6, y: 18.6),
    CGPoint(x: 8.9, y: 17.6), CGPoint(x: 6.1, y: 11.5), CGPoint(x: 11.4, y: 11.5),
]
let pointerScale: CGFloat = 23
let pointerTip = CGPoint(x: 385, y: 395)

func pointerPoint(_ p: CGPoint) -> CGPoint {
    CGPoint(x: pointerTip.x + p.x * pointerScale, y: pointerTip.y + p.y * pointerScale)
}

func pointerPath() -> CGPath {
    let path = CGMutablePath()
    path.addLines(between: pointerOutline.map(pointerPoint))
    path.closeSubpath()
    return path
}

/// Motion streaks above the pointer's leading edge: (fraction along the edge, length).
let streaks: [(position: CGFloat, length: CGFloat)] = [(0.12, 190), (0.52, 250), (0.9, 150)]
let streakGap: CGFloat = 44
let streakWidth: CGFloat = 30

// MARK: - Drawing

func drawIcon(in context: CGContext, pixels: Int) {
    let scale = CGFloat(pixels) / 1024
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)
    context.setShouldAntialias(true)
    context.interpolationQuality = .high

    let tilePath = CGPath(roundedRect: tile, cornerWidth: tileRadius, cornerHeight: tileRadius, transform: nil)

    // Shadow offset and blur ignore the transform, so they are given in device pixels
    // (y up: a negative offset falls downward).
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 28 * scale, color: color(0x000000, alpha: 0.35))
    context.addPath(tilePath)
    context.setFillColor(color(0x17191E))
    context.fillPath()
    context.restoreGState()

    // Tile background: charcoal, slightly lighter at the top.
    context.saveGState()
    context.addPath(tilePath)
    context.clip()
    if let background = gradient([color(0x2C3039), color(0x121418)], locations: [0, 1]) {
        context.drawLinearGradient(background, start: CGPoint(x: 512, y: tile.minY),
                                   end: CGPoint(x: 512, y: tile.maxY), options: [])
    }
    // Faint warm glow behind the pointer.
    if let glow = gradient([color(0xFF6B29, alpha: 0.22), color(0xFF6B29, alpha: 0)], locations: [0, 1]) {
        let center = CGPoint(x: 505, y: 560)
        context.drawRadialGradient(glow, startCenter: center, startRadius: 0,
                                   endCenter: center, endRadius: 420, options: [])
    }
    context.restoreGState()

    // Hairline highlight along the tile's edge.
    context.saveGState()
    context.addPath(CGPath(roundedRect: tile.insetBy(dx: 2, dy: 2), cornerWidth: tileRadius - 2,
                           cornerHeight: tileRadius - 2, transform: nil))
    context.setStrokeColor(color(0xFFFFFF, alpha: 0.08))
    context.setLineWidth(4)
    context.strokePath()
    context.restoreGState()

    // Motion streaks, fading out upward.
    let edgeStart = pointerPoint(pointerOutline[0])
    let edgeEnd = pointerPoint(pointerOutline[6])
    for streak in streaks {
        let x = edgeStart.x + (edgeEnd.x - edgeStart.x) * streak.position
        let bottom = edgeStart.y + (edgeEnd.y - edgeStart.y) * streak.position - streakGap
        let top = bottom - streak.length
        let capsule = CGPath(roundedRect: CGRect(x: x - streakWidth / 2, y: top, width: streakWidth, height: streak.length),
                             cornerWidth: streakWidth / 2, cornerHeight: streakWidth / 2, transform: nil)
        context.saveGState()
        context.addPath(capsule)
        context.clip()
        if let fade = gradient([color(0xFF8A3D, alpha: 0.9), color(0xFF8A3D, alpha: 0)], locations: [0, 1]) {
            context.drawLinearGradient(fade, start: CGPoint(x: x, y: bottom), end: CGPoint(x: x, y: top), options: [])
        }
        context.restoreGState()
    }

    // Pointer: warm glow, orange gradient fill, light outline.
    let pointer = pointerPath()
    context.saveGState()
    context.setShadow(offset: .zero, blur: 46 * scale, color: color(0xFF5A1F, alpha: 0.55))
    context.addPath(pointer)
    context.setFillColor(color(0xFF6B29))
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(pointer)
    context.clip()
    let bounds = pointer.boundingBoxOfPath
    if let fill = gradient([color(0xFFA25A), color(0xFF6B29), color(0xF2481A)], locations: [0, 0.55, 1]) {
        context.drawLinearGradient(fill, start: CGPoint(x: bounds.minX, y: bounds.minY),
                                   end: CGPoint(x: bounds.maxX, y: bounds.maxY), options: [])
    }
    context.restoreGState()

    context.saveGState()
    context.addPath(pointer)
    context.setLineJoin(.round)
    context.setStrokeColor(color(0xFFF4EC, alpha: 0.95))
    context.setLineWidth(16)
    context.strokePath()
    context.restoreGState()
}

func writePNG(pixels: Int, to url: URL) throws {
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: colorSpace, bitmapInfo: bitmapInfo) else {
        throw IconError.message("could not create a \(pixels)x\(pixels) bitmap context")
    }
    drawIcon(in: context, pixels: pixels)
    guard let image = context.makeImage() else {
        throw IconError.message("could not render the \(pixels)x\(pixels) image")
    }
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        throw IconError.message("could not create \(url.path)")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw IconError.message("could not write \(url.path)")
    }
}

enum IconError: Error, CustomStringConvertible {
    case message(String)
    var description: String {
        switch self { case .message(let text): return text }
    }
}

// MARK: - Main

/// Every image an .iconset needs: (point size, scale).
let variants: [(points: Int, scale: Int)] = [
    (16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2),
]

do {
    try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    for variant in variants {
        let suffix = variant.scale == 2 ? "@2x" : ""
        let name = "icon_\(variant.points)x\(variant.points)\(suffix).png"
        try writePNG(pixels: variant.points * variant.scale, to: outputDirectory.appendingPathComponent(name))
    }
    print("Wrote \(variants.count) icon images to \(outputDirectory.path)")
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
