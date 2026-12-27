import AppKit
import CoreText
import ScreenCaptureKit

// No desktop pixels, input, files or external app windows. The optional
// --fixture benchmark uses one nonactivating panel owned by this process.
@main
struct CaptureChecks {
    private static let labels = [
        "Search", "Documents", "Calendar", "Projects", "Settings", "Privacy",
        "Export", "Preview", "Archive", "Favorites", "Download", "Cancel"
    ]
    private static let windowSize = CGSize(width: 1232, height: 811)
    private static let dimension = 1120

    private static func stampChecks() {
        func info(id: Int = 10, pid: Int = 22, title: String = "Test", x: Double = 0,
                  width: Double = 400, visible: Bool = true) -> [String: Any] {
            ["id": id, "pid": pid, "title": title, "on_screen": visible,
             "bounds": ["x": x, "y": 100, "w": width, "h": 200] as [String: Double]]
        }
        let stamp = ScreenAndInput.WindowStamp(id: 10, pid: 22, info: info())!
        precondition(stamp.matches(info()) && !stamp.matches(nil))
        precondition(!stamp.matches(info(x: -50)) && stamp.matches(info(x: -50), allowMove: true))
        for changed in [info(id: 5), info(pid: 23), info(title: "Other tab"), info(visible: false),
                        info(width: 0), info(width: 401), info(x: .nan), info(width: .infinity)] {
            precondition(!stamp.matches(changed, allowMove: true))
        }
        precondition(ScreenAndInput.WindowStamp(id: 10, pid: 21, info: info()) == nil)
        precondition(ScreenAndInput.WindowStamp(id: 10, pid: nil, info: info(pid: 0)) == nil)
    }

    private static func geometryChecks(_ image: CGImage) {
        let frame = CGRect(origin: CGPoint(x: -450, y: 56), size: windowSize)
        let text = CaptureImage(image, maxDimension: 1800, mode: .scale, ocrOnly: true)
        let png = CaptureImage(image, maxDimension: 1800, mode: .scale)
        precondition(text.image === image && png.image.width == 1800)
        precondition(NSDictionary(dictionary: text.resizeInfo).isEqual(to: png.resizeInfo))
        let original = png.geometry(in: frame)
        let grid = text.geometry(in: frame)
        precondition(original.imageSize == grid.imageSize && original.visibleBounds == grid.visibleBounds)
        for point in [CGPoint.zero, CGPoint(x: 57.25, y: 101.75),
                      CGPoint(x: grid.imageSize.width - 1, y: grid.imageSize.height - 1)] {
            precondition(grid.contains(pixel: point))
            precondition(grid.point(fromImage: point) == original.point(fromImage: point))
        }
        let bounded = CaptureImage(image, maxDimension: dimension, mode: .scale, ocrOnly: true)
        precondition(bounded.image.width == dimension)
        let crop = CaptureImage(image, maxDimension: 1800, mode: .crop, cursor: .init(x: 2400, y: 80), ocrOnly: true)
        precondition(crop.image.width == 1800 && crop.resizeInfo["trim_x"] as? Int == image.width - 1800)
        let big = CGContext(data: nil, width: 2100, height: 2100, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!.makeImage()!
        precondition(CaptureImage(big, maxDimension: 1900, mode: .scale, ocrOnly: true).image.width == 1900)
    }

    // Stop after encoding but before any metadata lookup or publication.
    private static func cancellationChecks(_ image: CGImage) async throws {
        let id = CGWindowID.max
        let info: [String: Any] = [
            "id": Int(id), "pid": Int(getpid()), "bounds": ["x": 0.0, "y": 0.0, "w": 400.0, "h": 300.0]
        ]
        let stamp = ScreenAndInput.WindowStamp(id: id, pid: getpid(), info: info)!
        for revokeAt in 1...3 {
            var checks = 0
            do {
                _ = try ScreenAndInput.processWindowFrame(
                    image, stamp: stamp, started: .now, cursor: .hidden, maxDimension: 100,
                    resizeMode: .crop, path: nil, returnBase64: true, runOCR: false,
                    shouldContinue: {
                        checks += 1
                        return checks < revokeAt
                    }
                )
                preconditionFailure("A revoked read returned a frame")
            } catch is CancellationError {
                precondition(checks == revokeAt)
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var active = true
        do {
            try await ScreenAndInput.waitForFrame(until: deadline) {
                defer { active = false }
                return active
            }
            preconditionFailure("A revoked burst resumed")
        } catch ScreenAndInput.Err.stopped {
            precondition(ContinuousClock.now < deadline, "Revocation waited for the full burst interval")
        }
    }

    private static func syntheticPage() -> CGImage {
        let context = CGContext(data: nil, width: Int(windowSize.width * 2), height: Int(windowSize.height * 2),
                                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.scaleBy(x: 2, y: 2)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(origin: .zero, size: windowSize))
        for (i, name) in labels.enumerated() {
            let rect = CGRect(x: 20 + i % 3 * 407, y: 20 + i / 3 * 202, width: 370, height: 165)
            let dark = i.isMultiple(of: 2)
            context.setFillColor(gray: dark ? 0.12 : 0.93, alpha: 1)
            context.fill(rect)
            let style: [NSAttributedString.Key: Any] = [
                .font: CTFontCreateWithName("Helvetica" as CFString, 14 + CGFloat(i / 3) * 4, nil),
                .foregroundColor: CGColor(gray: dark ? 1 : 0, alpha: 1)
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: name, attributes: style))
            context.textPosition = CGPoint(x: rect.minX + 10, y: rect.midY)
            CTLineDraw(line, context)
        }
        return context.makeImage()!
    }

    private struct Sample {
        let millis: Double
        let text: [ScreenAndInput.OCRResult]
        let bytes: Int
    }

    private static func elapsed(_ start: ContinuousClock.Instant) -> Double {
        let delta = start.duration(to: .now).components
        return Double(delta.seconds) * 1000 + Double(delta.attoseconds) / 1e15
    }

    private static func report(_ label: String, _ samples: [Sample]) {
        let times = samples.map(\.millis).sorted()
        let matches = samples.map { sample in
            let recognized = Set(sample.text.map(\.text))
            return recognized.intersection(labels).count
        }
        print("\(label) count=\(times.count) median_ms=\(String(format: "%.2f", times[times.count / 2])) " +
              "matched=\(matches.min()!)/\(labels.count) bytes=\(samples[0].bytes)")
    }

    private static func read(_ source: CGImage, start: ContinuousClock.Instant, png: Bool = false) throws -> Sample {
        let capture = CaptureImage(source, maxDimension: dimension, mode: .scale)
        let data = png ? try CaptureImage.pngData(capture.image) : nil
        let text = try ScreenAndInput.performOCR(on: capture.image)
        return Sample(millis: elapsed(start), text: text, bytes: data?.count ?? 0)
    }

    private static func memoryBenchmark(_ image: CGImage) throws {
        var ocr = [Sample](), encoded = [Sample]()
        _ = try read(image, start: .now, png: true)
        for n in 0..<13 {
            for png in [n.isMultiple(of: 2), !n.isMultiple(of: 2)] {
                let result = try autoreleasepool { try read(image, start: .now, png: png) }
                if png { encoded.append(result) } else { ocr.append(result) }
            }
        }
        precondition(ocr.allSatisfy { !$0.text.isEmpty && $0.bytes == 0 } && encoded.allSatisfy { $0.bytes > 0 })
        precondition(ocr[0].text.map(\.text) == encoded[0].text.map(\.text))
        report("memory OCR only", ocr)
        report("memory OCR plus PNG", encoded)
    }

    private static func nativeBenchmark(_ image: CGImage, limit: Int) throws {
        var full = [Sample](), scaled = [Sample]()
        for n in 0..<15 {
            for reduced in [n.isMultiple(of: 2), !n.isMultiple(of: 2)] {
                let sample = try autoreleasepool {
                    let start = ContinuousClock.now
                    let source = CaptureImage(image, maxDimension: limit, mode: .scale, ocrOnly: !reduced)
                    let grid = source.geometry(in: CGRect(origin: .zero, size: windowSize))
                    let text = try ScreenAndInput.performOCR(on: source.image, reportingSize: grid.imageSize)
                    return Sample(millis: elapsed(start), text: text, bytes: 0)
                }
                if reduced { scaled.append(sample) } else { full.append(sample) }
            }
        }
        report("OCR only \(image.width) to \(limit)", full)
        report("forced resize then OCR \(image.width) to \(limit)", scaled)
    }

    @MainActor private static func verifyWindowResult(_ image: CGImage, panel: NSPanel) async throws {
        let id = CGWindowID(panel.windowNumber)
        let info = ScreenAndInput.getWindowInfo(windowID: id)!
        let stamp = ScreenAndInput.WindowStamp(id: id, pid: getpid(), info: info)!
        try stamp.validate()
        func read(_ png: Bool) throws -> [String: Any] {
            try ScreenAndInput.processWindowFrame(image, stamp: stamp, started: .now, cursor: .hidden,
                                                  maxDimension: 1800, resizeMode: .scale, path: nil,
                                                  returnBase64: png, runOCR: true)
        }
        let ocr = try read(false)
        let combined = try read(true)
        let capture = ocr["capture_id"] as! String
        precondition(ocr["encode_ms"] as? Double == 0 && ocr["path"] == nil && ocr["image_base64"] == nil)
        precondition((combined["encode_ms"] as! Double) > 0 && combined["path"] == nil)
        precondition(ocr["ocr_input_w"] as? Int == image.width)
        precondition(combined["ocr_input_w"] as? Int == combined["w"] as? Int)
        let data = Data(base64Encoded: combined["image_base64"] as! String)!
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        precondition(ocr["w"] as? Int == decoded.width && ocr["h"] as? Int == decoded.height)
        for key in ["w", "h", "pid", "window_id", "original_w", "original_h", "ocr_scale", "scale"] {
            precondition(ocr[key] as? NSNumber == combined[key] as? NSNumber)
        }
        let rows = ocr["ocr"] as! [[String: Any]]
        precondition(!rows.isEmpty)
        for row in rows {
            let pixel = CGPoint(x: CGFloat(row["x"] as! Int) + CGFloat(row["w"] as! Int) / 2,
                                y: CGFloat(row["y"] as! Int) + CGFloat(row["h"] as! Int) / 2)
            let offset = try ScreenAndInput.offsetFromCapture(capture, windowID: id, pid: getpid(), pixel: pixel)
            precondition(Int(offset.offset.x) == row["click_x"] as? Int && Int(offset.offset.y) == row["click_y"] as? Int)
            if let label = labels.firstIndex(of: row["text"] as! String) {
                let cell = CGRect(x: 20 + label % 3 * 407, y: 20 + label / 3 * 202, width: 370, height: 165)
                precondition(cell.contains(CGPoint(x: offset.offset.x, y: windowSize.height - offset.offset.y)))
            }
        }
        panel.setFrameOrigin(CGPoint(x: 10, y: 20))
        try await Task.sleep(for: .milliseconds(50))
        _ = try ScreenAndInput.offsetFromCapture(capture, windowID: id, pid: getpid(), pixel: .zero)
        panel.setContentSize(CGSize(width: 1100, height: 770))
        try await Task.sleep(for: .milliseconds(50))
        do {
            _ = try ScreenAndInput.offsetFromCapture(capture, windowID: id, pid: getpid(), pixel: .zero)
            preconditionFailure("A resized window retained a stale offset")
        } catch ScreenAndInput.Err.capturePointUnavailable {}
        do {
            _ = try read(false)
            preconditionFailure("A stale frame was published")
        } catch ScreenAndInput.Err.windowChanged {}
    }

    @available(macOS 15, *)
    @MainActor private static func windowBenchmark(_ page: CGImage) async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: windowSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.level = .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.contentView?.wantsLayer = true
        panel.contentView?.layer?.contents = page
        panel.orderBack(nil)
        defer { panel.close() }
        try await Task.sleep(for: .milliseconds(150))
        let id = CGWindowID(panel.windowNumber)
        let local = try await SCShareableContent.currentProcess
        guard let own = local.windows.first(where: { $0.windowID == id && $0.owningApplication?.processID == getpid() })
        else { throw ScreenAndInput.Err.windowNotFound }
        let filter = SCContentFilter(desktopIndependentWindow: own)
        let scale = CGFloat(filter.pointPixelScale)
        let width = Int((filter.contentRect.width * scale).rounded())
        let height = Int((filter.contentRect.height * scale).rounded())
        let ratio = min(1, CGFloat(dimension) / CGFloat(max(width, height)))
        print("Owned panel native=\(width)x\(height) scaled=\(Int(CGFloat(width)*ratio))x\(Int(CGFloat(height)*ratio))")
        var first: CGImage?
        func capture(preScale: Bool) async throws -> Sample {
            let config = SCStreamConfiguration()
            config.width = preScale ? Int(CGFloat(width) * ratio) : width
            config.height = preScale ? Int(CGFloat(height) * ratio) : height
            config.showsCursor = false
            config.scalesToFit = false
            config.ignoreShadowsSingleWindow = true
            config.ignoreGlobalClipSingleWindow = true
            config.colorSpaceName = CGColorSpace.sRGB
            let start = ContinuousClock.now
            let frame = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            if first == nil { first = frame }
            precondition(frame.width == config.width && frame.height == config.height)
            return try read(frame, start: start)
        }
        var full = [Sample](), scaled = [Sample]()
        _ = try await capture(preScale: false)
        _ = try await capture(preScale: true)
        for n in 0..<13 {
            for reduced in [n.isMultiple(of: 2), !n.isMultiple(of: 2)] {
                let sample = try await capture(preScale: reduced)
                if reduced { scaled.append(sample) } else { full.append(sample) }
            }
        }
        report("native then scale + OCR", full)
        report("scaled at source + OCR", scaled)
        let distances = full[0].text.compactMap { a -> Double? in
            guard let b = scaled[0].text.first(where: { $0.text == a.text }) else { return nil }
            return hypot(Double(a.x - b.x) + Double(a.w - b.w) / 2, Double(a.y - b.y) + Double(a.h - b.h) / 2)
        }
        print("Center error across \(distances.count) matches, max pixels \(distances.max() ?? -1)")
        precondition(!distances.isEmpty)
        for (width, limit) in [(1600, 1120), (1920, 1600), (2080, 1600), (2400, 1600), (2464, 2000)] where width <= first!.width {
            let image = CaptureImage(first!, maxDimension: width, mode: .scale).image
            try nativeBenchmark(image, limit: limit)
        }
        try await verifyWindowResult(first!, panel: panel)
    }

    @MainActor static func main() async throws {
        let page = syntheticPage()
        stampChecks()
        geometryChecks(page)
        try await cancellationChecks(page)
        if CommandLine.arguments.contains("--fixture") {
            guard #available(macOS 15, *) else { throw ScreenAndInput.Err.captureFailed }
            try memoryBenchmark(page)
            try await windowBenchmark(page)
        } else if CommandLine.arguments.contains("--memory") {
            try memoryBenchmark(page)
        }
        print("Capture checks passed.")
    }
}
