#if os(iOS) && canImport(MetalKit)
import MetalKit
import Testing
import UIKit

@testable import SwiftTerm

@MainActor
@Suite(.serialized)
struct IOSMetalScrollPinTests {
    @Test func repeatedScrollKeepsTheMetalSurfaceAndBackingStoreIntact() async throws {
        let frame = CGRect(x: 0, y: 0, width: 390, height: 360)
        let view = MetalBackingStoreProbe(frame: frame, font: nil,
                                           options: TerminalOptions(cols: 40, rows: 16, scrollback: 200))
        view.showsVerticalScrollIndicator = false
        view.showsHorizontalScrollIndicator = false
        // A host scene can apply a safe-area inset. The scroll path does not
        // rest at that inset, so keep it from moving the offset under the test.
        view.contentInsetAdjustmentBehavior = .never
        let window = makeWindow(frame: frame)
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(view)
        view.frame = window.rootViewController?.view.bounds ?? frame
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.makeKeyAndVisible()
        view.layoutIfNeeded()

        try view.setUseMetal(true)
        let metal = try #require(view.metalView)
        #expect(metal.action(for: metal.layer, forKey: "position") is NSNull)
        #expect(metal.action(for: metal.layer, forKey: "bounds") is NSNull)

        for index in 0..<80 {
            view.feed(text: String(format: "ROW%03d HELLO-SCROLL\r\n", index))
        }
        view.layoutIfNeeded()
        let rowHeight = view.cellDimension.height
        #expect(rowHeight > 2)
        let bottomRow = view.withTerminal {
            max(0, $0.displayBuffer.lines.count - $0.displayBuffer.rows)
        }
        #expect(bottomRow > 24)

        // The scroll view commits contentOffset inside an animation transaction.
        // A normal subview would start a position animation here. `scrollTo` is
        // the one-finger path: it moves yDisp, then the content offset. Setting
        // the offset again covers the two-finger path once user scrolling is on.
        // A bare contentOffset change while still following the bottom is ignored.
        for step in 0..<8 {
            let row = step.isMultiple(of: 2) ? step * 4 : 2
            CATransaction.begin()
            CATransaction.setDisableActions(false)
            CATransaction.setAnimationDuration(0.4)
            view.scrollTo(row: row)
            view.setContentOffset(CGPoint(x: 15, y: rowHeight * CGFloat(row)), animated: false)
            CATransaction.commit()
            CATransaction.flush()
            view.layoutIfNeeded()

            expectSame(metal.frame, view.bounds)
            #expect(metal.layer.animation(forKey: "position") == nil)
            #expect(metal.layer.animation(forKey: "bounds") == nil)
            if let presented = metal.layer.presentation() {
                #expect(abs(presented.position.x - metal.layer.position.x) < 0.75)
                #expect(abs(presented.position.y - metal.layer.position.y) < 0.75)
            }
            let displayedRow = view.withTerminal { $0.displayBuffer.yDisp }
            #expect(displayedRow == row)
            // `updateScroller` pins y to the cell row and clamps it to the
            // scroll view's maximum. Row 0 is 0, not `-adjustedContentInset.top`.
            // The content-offset observer clears x when the grid is no wider
            // than the view, which is what the `x: 15` assignment above hits.
            let requestedY = rowHeight * CGFloat(row)
            let maxOffsetY = max(0, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
            let expectedY = min(requestedY, maxOffsetY)
            #expect(abs(view.contentOffset.y - expectedY) < 0.75,
                    "row \(row) offset \(view.contentOffset.y) expected \(expectedY) inset \(view.adjustedContentInset)")
            if view.contentSize.width <= view.bounds.width + 1 {
                #expect(abs(view.contentOffset.x) < 0.75)
            }
        }

        // Distinct from black, so an uncleared store cannot pass as the theme fill.
        let first = UIColor(red: 0.12, green: 0.34, blue: 0.56, alpha: 1)
        let second = UIColor(red: 0.62, green: 0.18, blue: 0.22, alpha: 1)
        view.drawnRects.removeAll()
        view.nativeBackgroundColor = first
        view.layer.displayIfNeeded()
        expectFullRedraw(view)
        try expectFlatFill(drawBackingStore(view), matches: first.cgColor)

        // A later color change has to mark the store dirty. Calling `draw`
        // directly would hide a missing `setNeedsDisplay`.
        view.drawnRects.removeAll()
        view.nativeBackgroundColor = second
        view.layer.displayIfNeeded()
        expectFullRedraw(view)
        try expectFlatFill(drawBackingStore(view), matches: second.cgColor)

        // The override expands a partial invalidation. A 4×4 draw that only
        // filled that rect would leave the rest of this bitmap empty.
        let partial = CGRect(x: view.bounds.minX + 1, y: view.bounds.minY + 1, width: 4, height: 4)
        view.drawnRects.removeAll()
        view.layer.backgroundColor = first.cgColor
        view.setNeedsDisplay(partial)
        view.layer.displayIfNeeded()
        expectFullRedraw(view)
        try expectFlatFill(drawBackingStore(view, dirtyRect: partial), matches: first.cgColor)

        // Reverse video writes `layer.backgroundColor` off the native-color
        // setter. The hop is the same main-queue callback as OSC 11.
        view.drawnRects.removeAll()
        view.feed(text: "\u{1b}[?5h")
        await drainMain()
        let reversed = try #require(view.layer.backgroundColor)
        #expect(reversed.alpha >= 1)
        view.layer.displayIfNeeded()
        expectFullRedraw(view)
        try expectFlatFill(drawBackingStore(view), matches: reversed)

        // Below 1 the store stays clear. Painting the layer color into it
        // would composite the opacity twice.
        view.drawnRects.removeAll()
        view.backgroundOpacity = 0.35
        view.layer.displayIfNeeded()
        expectFullRedraw(view)
        try expectCleared(drawBackingStore(view))
    }

    private func drainMain() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    private func expectFullRedraw(_ view: MetalBackingStoreProbe,
                                  sourceLocation: SourceLocation = #_sourceLocation) {
        let bounds = view.bounds
        let covered = view.drawnRects.contains { rect in
            rect.width >= bounds.width - 0.75 && rect.height >= bounds.height - 0.75
        }
        #expect(covered, "draw rects \(view.drawnRects) did not cover \(bounds)",
                sourceLocation: sourceLocation)
    }

    private func makeWindow(frame: CGRect) -> UIWindow {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: frame)
        window.frame = frame
        return window
    }

    private func expectSame(_ actual: CGRect, _ expected: CGRect,
                            sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(abs(actual.origin.x - expected.origin.x) < 0.75, sourceLocation: sourceLocation)
        #expect(abs(actual.origin.y - expected.origin.y) < 0.75, sourceLocation: sourceLocation)
        #expect(abs(actual.width - expected.width) < 0.75, sourceLocation: sourceLocation)
        #expect(abs(actual.height - expected.height) < 0.75, sourceLocation: sourceLocation)
    }

    /// Draws this view's own store. `drawHierarchy` asks the simulator render
    /// server, which returns an empty image for this host and hides the fill.
    private func drawBackingStore(_ view: UIView, dirtyRect: CGRect? = nil) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let size = view.bounds.size
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            // The scroll view's bounds origin is the content offset. UIKit's
            // draw context is aligned to that origin; this bitmap is not.
            renderer.cgContext.translateBy(x: -view.bounds.origin.x, y: -view.bounds.origin.y)
            view.draw(dirtyRect ?? view.bounds)
        }
    }

    /// The scroll blit copies this bitmap. It has to be one flat background,
    /// otherwise the shifted copy shows old glyphs or black strips.
    private func expectFlatFill(_ image: UIImage, matches background: CGColor) throws {
        guard let cgImage = image.cgImage else {
            Issue.record("backing store snapshot has no image")
            return
        }
        let width = cgImage.width
        let height = cgImage.height
        #expect(width > 0)
        #expect(height > 0)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &bytes,
                                width: width,
                                height: height,
                                bitsPerComponent: 8,
                                bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        let drawingContext = try #require(context)
        drawingContext.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let expected = solidColor(background, size: CGSize(width: width, height: height))
        let sample = bytes[0..<4]
        var mismatches = 0
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                let pixel = bytes[index..<(index + 4)]
                if pixel.elementsEqual(sample) == false {
                    let delta = zip(pixel, sample).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                    if delta > 12 {
                        mismatches += 1
                    }
                }
            }
        }
        #expect(mismatches == 0, "backing store has \(mismatches) pixels that are not the flat background")
        let expectedSample = try pixelSample(expected)
        let delta = zip(sample, expectedSample).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        #expect(delta < 24, "fill \(Array(sample)) does not match background \(expectedSample)")
    }

    private func expectCleared(_ image: UIImage) throws {
        guard let cgImage = image.cgImage else {
            Issue.record("backing store snapshot has no image")
            return
        }
        let width = cgImage.width
        let height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(data: &bytes,
                                             width: width,
                                             height: height,
                                             bitsPerComponent: 8,
                                             bytesPerRow: width * 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        let painted = bytes.reduce(0) { $0 + ($1 > 8 ? 1 : 0) }
        #expect(painted == 0, "translucent background painted \(painted) backing-store bytes")
    }

    private func solidColor(_ color: CGColor, size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            renderer.cgContext.setFillColor(color)
            renderer.cgContext.fill(CGRect(origin: .zero, size: size))
        }
    }

    private func pixelSample(_ image: UIImage) throws -> [UInt8] {
        let cgImage = try #require(image.cgImage)
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(data: &bytes,
                                             width: 1,
                                             height: 1,
                                             bitsPerComponent: 8,
                                             bytesPerRow: 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .none
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return bytes
    }
}

/// Records the rect UIKit actually passes to `draw(_:)`. `layer.displayIfNeeded`
/// goes through that path; a direct `draw(_:)` call does not.
@MainActor
private final class MetalBackingStoreProbe: TerminalView {
    var drawnRects: [CGRect] = []

    override func draw(_ rect: CGRect) {
        drawnRects.append(rect)
        super.draw(rect)
    }
}
#endif
