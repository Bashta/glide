import AppKit
import CoreVideo
import XCTest
import GlideCore
@testable import Glide

/// The screenshot crop cuts the right part of the frame: Core Image counts from the bottom, the canvas from the top.
final class WindowCropEncodingTests: XCTestCase {
    /// 200x100 BGRA frame: red top-left quarter (100x50), blue elsewhere.
    private func frame() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 200, 100, kCVPixelFormatType_32BGRA, attributes, &buffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixels)
        for y in 0..<100 {
            for x in 0..<200 {
                let p = base + y * rowBytes + x * 4
                let red = x < 100 && y < 50
                p[0] = red ? 0 : 255   // B
                p[1] = 0               // G
                p[2] = red ? 255 : 0   // R
                p[3] = 255             // A
            }
        }
        return pixels
    }

    /// The color at the center of a JPEG: (red, blue), 0…255.
    private func centerColor(_ jpeg: Data?) throws -> (red: Int, blue: Int, size: CGSize) {
        let data = try XCTUnwrap(jpeg)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: data))
        let color = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        return (Int(color.redComponent * 255), Int(color.blueComponent * 255), CGSize(width: rep.pixelsWide, height: rep.pixelsHigh))
    }

    func testTheCropIsCountedFromTheTop() throws {
        let encoder = PerceptionJPEGEncoder()
        let size = CGSize(width: 200, height: 100)
        let topLeft = try centerColor(encoder.jpeg(from: frame(), size: size, crop: CGRect(x: 0, y: 0, width: 100, height: 50)))
        XCTAssertEqual(topLeft.size, CGSize(width: 100, height: 50))
        XCTAssertGreaterThan(topLeft.red, 200)
        XCTAssertLessThan(topLeft.blue, 60)
        let bottomRight = try centerColor(encoder.jpeg(from: frame(), size: size, crop: CGRect(x: 100, y: 50, width: 100, height: 50)))
        XCTAssertLessThan(bottomRight.red, 60)
        XCTAssertGreaterThan(bottomRight.blue, 200)
        let whole = try centerColor(encoder.jpeg(from: frame(), size: size))
        XCTAssertEqual(whole.size, size)
    }

    func testACGImageCropMatches() throws {
        let encoder = PerceptionJPEGEncoder()
        let image = try XCTUnwrap(CIContext().createCGImage(CIImage(cvPixelBuffer: frame()), from: CGRect(x: 0, y: 0, width: 200, height: 100)))
        let topLeft = try centerColor(encoder.jpeg(from: image, crop: CGRect(x: 0, y: 0, width: 100, height: 50)))
        XCTAssertEqual(topLeft.size, CGSize(width: 100, height: 50))
        XCTAssertGreaterThan(topLeft.red, 200)
    }

    func testACropOutsideThePictureGivesNoScreenshot() throws {
        let encoder = PerceptionJPEGEncoder()
        XCTAssertNil(encoder.jpeg(from: try frame(), size: CGSize(width: 200, height: 100), crop: CGRect(x: 150, y: 0, width: 100, height: 50)),
                     "a picture that doesn't match the canvas would put every coordinate off")
    }
}
