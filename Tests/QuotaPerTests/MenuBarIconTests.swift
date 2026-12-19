import XCTest
import AppKit
@testable import QuotaPer

final class MenuBarIconTests: XCTestCase {
    /// RGBA bytes of `image` drawn at `scale`x into a clear bitmap.
    private func pixels(_ image: NSImage, scale: Int = 2) -> [UInt8] {
        let w = Int(image.size.width) * scale, h = Int(image.size.height) * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()
        return Array(UnsafeBufferPointer(start: rep.bitmapData!, count: rep.bytesPerRow * h))
    }

    /// Count of pixels that are not fully transparent.
    private func inked(_ bytes: [UInt8]) -> Int { stride(from: 3, to: bytes.count, by: 4).filter { bytes[$0] > 0 }.count }

    /// Total opacity (sum of alpha) of the bitmap.
    private func opacity(_ bytes: [UInt8]) -> Int { stride(from: 3, to: bytes.count, by: 4).reduce(0) { $0 + Int(bytes[$1]) } }

    func testSizeAndTemplate() {
        let image = ringIcon(size: 19, progresses: [0.5, 0.24, 0.12])
        XCTAssertEqual(image.size, NSSize(width: 19, height: 19))
        XCTAssertTrue(image.isTemplate)
        XCTAssertGreaterThan(inked(pixels(image)), 0)
    }

    func testUsageChangesTheDrawing() {
        let none = pixels(ringIcon(size: 19, progresses: [nil, nil, nil]))
        let high = pixels(ringIcon(size: 19, progresses: [0.8, nil, nil]))
        XCTAssertNotEqual(none, high)
        // The solid fill over the faint track makes the gauge darker overall.
        XCTAssertGreaterThan(opacity(high), opacity(none))
    }

    func testGaugeShowsThePeakUsage() {
        let a = pixels(ringIcon(size: 19, progresses: [0.8, nil, 0.1]))
        let b = pixels(ringIcon(size: 19, progresses: [nil, 0.8]))
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, pixels(ringIcon(size: 19, progresses: [0.3])))
    }

    func testNoUsageStillGivesAValidTemplate() {
        for progresses in [[nil, nil, nil], []] as [[Double?]] {
            let image = ringIcon(size: 19, progresses: progresses)
            XCTAssertEqual(image.size, NSSize(width: 19, height: 19))
            XCTAssertTrue(image.isTemplate)
            XCTAssertGreaterThan(inked(pixels(image)), 0, "the empty dial is still drawn")
        }
    }

    func testOtherSizesRender() {
        for size: CGFloat in [16, 22, 32] {
            let image = ringIcon(size: size, progresses: [0.5])
            XCTAssertEqual(image.size, NSSize(width: size, height: size))
            XCTAssertGreaterThan(inked(pixels(image)), 0)
        }
    }
}
