import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Describes the pixels actually returned to a caller in the captured screen or window.
struct CaptureGeometry {
    let imageSize: CGSize
    let visibleBounds: CGRect

    func point(fromImage pixel: CGPoint) -> CGPoint {
        CGPoint(
            x: visibleBounds.minX + pixel.x / imageSize.width * visibleBounds.width,
            y: visibleBounds.minY + pixel.y / imageSize.height * visibleBounds.height
        )
    }

    func pixel(fromPoint point: CGPoint) -> CGPoint {
        CGPoint(
            x: (point.x - visibleBounds.minX) / visibleBounds.width * imageSize.width,
            y: (point.y - visibleBounds.minY) / visibleBounds.height * imageSize.height
        )
    }

    func contains(pixel: CGPoint) -> Bool {
        pixel.x >= 0 && pixel.x < imageSize.width && pixel.y >= 0 && pixel.y < imageSize.height
    }
}

struct CaptureImage {
    // Text-only reads may keep the native buffer for Vision. Report coordinates
    // using geometry(in:) so OCR and PNG clients share the same pixel grid.
    let image: CGImage
    private let sourceSize: CGSize
    private let sourceRect: CGRect
    private var textGrid: CGSize?
    let resizeInfo: [String: Any]

    init(_ source: CGImage, maxDimension: Int, mode: ScreenAndInput.ResizeMode,
         cursor: CGPoint? = nil, ocrOnly: Bool = false) {
        let size = CGSize(width: source.width, height: source.height)
        let fullRect = CGRect(origin: .zero, size: size)
        sourceSize = size

        if maxDimension > 0 && max(source.width, source.height) > maxDimension {
            let limit = CGFloat(maxDimension)
            let dimensions: [String: Any] = [
                "resized": true,
                "original_w": source.width,
                "original_h": source.height
            ]
            switch mode {
            case .crop:
                let width = min(limit, size.width)
                let height = min(limit, size.height)
                let x = max(0, min(size.width - width, (cursor?.x ?? 0) - width / 2)).rounded(.down)
                let y = max(0, min(size.height - height, (cursor?.y ?? 0) - height / 2)).rounded(.down)
                let crop = CGRect(x: x, y: y, width: width, height: height)
                if let cropped = source.cropping(to: crop) {
                    image = cropped
                    sourceRect = crop
                    resizeInfo = dimensions.merging([
                        "resize_mode": "crop", "trim_x": Int(x), "trim_y": Int(y)
                    ]) { _, new in new }
                    return
                }
            case .scale:
                let scale = limit / max(size.width, size.height)
                let width = max(1, Int(size.width * scale))
                let height = max(1, Int(size.height * scale))
                // At modest reductions Vision can read the original faster than
                // redrawing into another bitmap first. Bound its working set and
                // retain the requested downsample for large or tiny captures.
                let useNative = ocrOnly && maxDimension >= ScreenAndInput.defaultMaxDimension &&
                    scale >= 2.0 / 3.0 && size.width * size.height <= 4_000_000
                if let scaled = useNative ? source : Self.scale(source, width: width, height: height) {
                    image = scaled
                    if useNative { textGrid = CGSize(width: width, height: height) }
                    sourceRect = fullRect
                    resizeInfo = dimensions.merging(["resize_mode": "scale", "scale": scale]) { _, new in new }
                    return
                }
            }
        }

        image = source
        sourceRect = fullRect
        resizeInfo = [:]
    }

    func geometry(in bounds: CGRect) -> CaptureGeometry {
        let xScale = bounds.width / sourceSize.width
        let yScale = bounds.height / sourceSize.height
        return CaptureGeometry(
            imageSize: textGrid ?? CGSize(width: image.width, height: image.height),
            visibleBounds: CGRect(
                x: bounds.minX + sourceRect.minX * xScale,
                y: bounds.minY + sourceRect.minY * yScale,
                width: sourceRect.width * xScale,
                height: sourceRect.height * yScale
            )
        )
    }

    static func pngData(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw ScreenAndInput.Err.writeFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ScreenAndInput.Err.writeFailed }
        return data as Data
    }

    static func jpegData(_ image: CGImage, quality: CGFloat = 0.72) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ScreenAndInput.Err.writeFailed
        }
        let options = [kCGImageDestinationLossyCompressionQuality: max(0.2, min(1.0, quality))] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { throw ScreenAndInput.Err.writeFailed }
        return data as Data
    }

    /// Crops a Quartz top-left image and its screen bounds to a named region of interest
    /// so dense sidebars/toolbars get 3x resolution for Vision grounding.
    static func cropRegion(_ source: CGImage, bounds: CGRect, region: String) -> (image: CGImage, bounds: CGRect) {
        let frac: CGRect
        switch region.lowercased() {
        case "left":   frac = CGRect(x: 0.0, y: 0.0, width: 0.30, height: 1.0)
        case "right":  frac = CGRect(x: 0.65, y: 0.0, width: 0.35, height: 1.0)
        case "top":    frac = CGRect(x: 0.0, y: 0.0, width: 1.0, height: 0.30)
        case "bottom": frac = CGRect(x: 0.0, y: 0.70, width: 1.0, height: 0.30)
        case "center": frac = CGRect(x: 0.20, y: 0.20, width: 0.60, height: 0.60)
        default:       return (source, bounds)
        }
        let pixelRect = CGRect(
            x: (frac.minX * CGFloat(source.width)).rounded(.down),
            y: (frac.minY * CGFloat(source.height)).rounded(.down),
            width: max(1, (frac.width * CGFloat(source.width)).rounded(.up)),
            height: max(1, (frac.height * CGFloat(source.height)).rounded(.up))
        )
        guard let cropped = source.cropping(to: pixelRect) else { return (source, bounds) }
        let subBounds = CGRect(
            x: bounds.minX + frac.minX * bounds.width,
            y: bounds.minY + frac.minY * bounds.height,
            width: frac.width * bounds.width,
            height: frac.height * bounds.height
        )
        return (cropped, subBounds)
    }

    /// Draws a subtle cyan 10% coordinate ruler grid (x20..x80, y10..y90, top-left origin)
    /// directly onto a resized frame in pure CoreGraphics (<3 ms) to anchor VLM coordinates.
    static func annotatedWithGrid(_ source: CGImage) -> CGImage? {
        let w = source.width, h = source.height
        guard w > 32, h > 32,
              let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
              ),
              let graphics = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        let ctx = graphics.cgContext
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setStrokeColor(NSColor.cyan.withAlphaComponent(0.32).cgColor)
        ctx.setLineWidth(1)
        let fontSize: CGFloat = max(11, min(15, CGFloat(min(w, h)) * 0.025))
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: NSColor.cyan,
            .backgroundColor: NSColor.black.withAlphaComponent(0.75)
        ]
        for pct in stride(from: 10, through: 90, by: 10) {
            // NSGraphicsContext is bottom-left origin; pct=10 is 10% from the TOP.
            let yLine = CGFloat(h) * (1.0 - CGFloat(pct) / 100.0)
            ctx.move(to: CGPoint(x: 0, y: yLine))
            ctx.addLine(to: CGPoint(x: CGFloat(w), y: yLine))
            ctx.strokePath()
            let yLabel = NSString(string: "y\(pct)")
            let ySize = yLabel.size(withAttributes: attrs)
            yLabel.draw(at: CGPoint(x: max(2, CGFloat(w) - ySize.width - 3), y: yLine - ySize.height / 2), withAttributes: attrs)

            let xLine = CGFloat(w) * (CGFloat(pct) / 100.0)
            ctx.move(to: CGPoint(x: xLine, y: 0))
            ctx.addLine(to: CGPoint(x: xLine, y: CGFloat(h)))
            ctx.strokePath()
            if pct % 20 == 0 {
                let xLabel = NSString(string: "x\(pct)")
                let xSize = xLabel.size(withAttributes: attrs)
                xLabel.draw(at: CGPoint(x: xLine - xSize.width / 2, y: max(2, CGFloat(h) - xSize.height - 2)), withAttributes: attrs)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }

    private static func scale(_ source: CGImage, width: Int, height: Int) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
