import Foundation
import CoreGraphics
import Vision

enum ScreenAndInput {
    enum Err: Error {
        case screenCaptureNotAllowed, captureFailed, writeFailed
        case windowNotFound, windowPointOutside, windowChanged, capturePointUnavailable
        case displayNotFound, stopped
    }
    enum CoordinateSpace: String {
        case screenPoints
        case imagePixels

        static func parse(_ raw: Any?) -> CoordinateSpace {
            guard let s = raw as? String else { return .screenPoints }
            switch s.lowercased() {
            case "image", "image_px", "image-px", "image_pixels", "imagepixels", "screenshot":
                return .imagePixels
            case "screen", "screen_points", "screenpoints":
                return .screenPoints
            default:
                return .screenPoints
            }
        }
    }

    private struct DisplayInfo: Equatable {
        let id: CGDirectDisplayID
        let bounds: CGRect
        let pixelWidth: Int
        let pixelHeight: Int
        let rotation: Double
    }

    private struct Screenshot {
        let id: String
        let display: DisplayInfo
        let geometry: CaptureGeometry
    }

    // The click-through panel is visual feedback, never an automation target.
    private static let overlayLock = NSLock()
    private static var overlayID: CGWindowID?
    static var overlayWindowID: CGWindowID? {
        get { overlayLock.withLock { overlayID } }
        set { overlayLock.withLock { overlayID = newValue } }
    }

    private static let screenshotLock = NSLock()
    private static var screenshots: [Screenshot] = []

    /// A window ID alone can outlive the surface it identified. Bind reads to
    /// the observed owner and frame and discard stale results before disclosure.
    struct WindowStamp {
        let id: CGWindowID
        let pid: pid_t
        let bounds: CGRect
        let onScreen: Bool
        // Keep only a change signal in the short capture history.
        private let titleSignature: Int?

        init?(id: CGWindowID, pid expectedPID: pid_t?, info: [String: Any]) {
            guard id != kCGNullWindowID, info["id"] as? Int == Int(id),
                  let owner = info["pid"] as? Int, let pid = pid_t(exactly: owner), pid > 0,
                  expectedPID == nil || expectedPID == pid,
                  let bounds = ScreenAndInput.rect(from: info) else { return nil }
            self.id = id
            self.pid = pid
            self.bounds = bounds
            self.onScreen = info["on_screen"] as? Bool == true
            self.titleSignature = (info["title"] as? String)?.hashValue
        }

        func matches(_ current: [String: Any]?, allowMove: Bool = false) -> Bool {
            guard let current, let next = WindowStamp(id: id, pid: pid, info: current) else { return false }
            return onScreen == next.onScreen && titleSignature == next.titleSignature &&
                bounds.size == next.bounds.size && (allowMove || bounds.origin == next.bounds.origin)
        }

        @discardableResult
        func validate() throws -> [String: Any] {
            guard let info = ScreenAndInput.getWindowInfo(windowID: id), matches(info) else { throw Err.windowChanged }
            return info
        }
    }

    private struct WindowCapture {
        let id: String
        let stamp: WindowStamp
        let geometry: CaptureGeometry
    }

    private static let windowCaptureLock = NSLock()
    private static var windowCaptures: [WindowCapture] = []

    enum CaptureCursor {
        case hidden
        case physical
        case agent(AgentPointer.Position?)
    }

    private static func checkCapture(_ shouldContinue: () -> Bool) throws {
        try Task.checkCancellation()
        guard shouldContinue() else { throw CancellationError() }
    }

    static func takeScreenshot(
        path: String? = "/tmp/anemll_last.png",
        displayID: CGDirectDisplayID? = nil,
        cursor: CaptureCursor = .physical,
        maxDimension: Int = 0,
        resizeMode: ResizeMode = .scale,
        returnBase64: Bool = false,
        shouldContinue: () -> Bool = { true }
    ) async throws -> [String: Any] {
        try checkCapture(shouldContinue)
        guard CGPreflightScreenCaptureAccess() else { throw Err.screenCaptureNotAllowed }
        guard let display = displayInfo(id: displayID ?? CGMainDisplayID()) else { throw Err.displayNotFound }
        let frameSource = try await ScreenCaptureBackend.frameSource(for: .display(display.id))
        try checkCapture(shouldContinue)
        let image = try await frameSource()
        try checkCapture(shouldContinue)

        let pointer: CGPoint?
        var markerBounds: CGRect?
        switch cursor {
        case .hidden:
            pointer = nil
        case .physical:
            pointer = mouseLocation()
        case .agent(let position):
            let feedback = position.flatMap(AgentPointer.feedback(for:))
            pointer = feedback?.point
            markerBounds = feedback?.bounds
        }
        let nativePixel = cursorPixel(pointer, in: display.bounds, image: image)
        let capture = CaptureImage(image, maxDimension: maxDimension, mode: resizeMode, cursor: nativePixel)
        let geometry = capture.geometry(in: display.bounds)
        var info = capture.resizeInfo
        info["ok"] = true
        info["w"] = capture.image.width
        info["h"] = capture.image.height
        info["ts"] = Int(Date().timeIntervalSince1970)
        info["display_id"] = Int(display.id)
        info["screen_w"] = display.bounds.width
        info["screen_h"] = display.bounds.height
        info["screen_x"] = display.bounds.minX
        info["screen_y"] = display.bounds.minY
        info["screen_scale"] = CGFloat(image.width) / display.bounds.width
        info["screen_pixel_w"] = image.width
        info["screen_pixel_h"] = image.height
        let png: Data?
        if path != nil || returnBase64 {
            try checkCapture(shouldContinue)
            let marked = imageWithCursor(capture.image, point: pointer, geometry: geometry, cursor: cursor,
                                         markerBounds: markerBounds)
            png = try CaptureImage.pngData(marked)
        } else {
            png = nil
        }
        if returnBase64, let png { info["image_base64"] = png.base64EncodedString() }
        try checkCapture(shouldContinue)
        guard displayInfo(id: display.id) == display else { throw Err.displayNotFound }
        let screenshot = Screenshot(id: UUID().uuidString, display: display, geometry: geometry)
        try screenshotLock.withLock {
            // Publish the file and its coordinate mapping in the same order.
            try checkCapture(shouldContinue)
            if let path, let png {
                try png.write(to: URL(fileURLWithPath: path), options: .atomic)
                info["path"] = path
            }
            screenshots.append(screenshot)
            if screenshots.count > 16 { screenshots.removeFirst() }
        }
        info["screenshot_id"] = screenshot.id
        return info
    }

    private static func postModifiers(_ flags: CGEventFlags, down: Bool) {
        if flags.contains(.maskShift),
           let ev = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: down) {
            ev.flags = down ? flags : []
            ev.post(tap: .cghidEventTap)
        }
        if flags.contains(.maskAlternate),
           let ev = CGEvent(keyboardEventSource: nil, virtualKey: 58, keyDown: down) {
            ev.flags = down ? flags : []
            ev.post(tap: .cghidEventTap)
        }
    }

    static func click(at point: CGPoint, button: CGMouseButton = .left, flags: CGEventFlags = []) -> Bool {
        let (downType, upType): (CGEventType, CGEventType) = switch button {
        case .left: (.leftMouseDown, .leftMouseUp)
        case .right: (.rightMouseDown, .rightMouseUp)
        default: (.otherMouseDown, .otherMouseUp)
        }

        guard let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: point, mouseButton: button),
              let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: point, mouseButton: button)
        else { return false }

        down.setIntegerValueField(.mouseEventClickState, value: 1)
        up.setIntegerValueField(.mouseEventClickState, value: 1)
        let holdMods = flags.contains(.maskShift) || flags.contains(.maskAlternate)
        if !flags.isEmpty {
            down.flags = flags
            up.flags = flags
        }
        if holdMods {
            postModifiers(flags, down: true)
            usleep(20_000)
        }
        defer {
            if holdMods {
                usleep(20_000)
                postModifiers(flags, down: false)
            }
        }

        down.post(tap: .cghidEventTap)
        usleep(10_000)
        up.post(tap: .cghidEventTap)
        return true
    }

    /// Double-click at coordinates
    static func doubleClick(at point: CGPoint) -> Bool {
        // First click
        guard let down1 = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up1 = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left),
              let down2 = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up2 = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        else { return false }

        down1.setIntegerValueField(.mouseEventClickState, value: 1)
        up1.setIntegerValueField(.mouseEventClickState, value: 1)
        down2.setIntegerValueField(.mouseEventClickState, value: 2)
        up2.setIntegerValueField(.mouseEventClickState, value: 2)

        down1.post(tap: .cghidEventTap)
        usleep(10_000)
        up1.post(tap: .cghidEventTap)
        usleep(50_000) // Brief pause between clicks
        down2.post(tap: .cghidEventTap)
        usleep(10_000)
        up2.post(tap: .cghidEventTap)
        return true
    }

    static func move(to point: CGPoint) -> Bool {
        guard let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
            return false
        }
        move.post(tap: .cghidEventTap)
        return true
    }

    /// Smooth Quartz left-button drag from `start` to `end` with proper macOS drag-session
    /// initiation and target-acquisition hover dwell before release so Finder folders,
    /// sidebar destinations, sliders, and split dividers reliably acquire and highlight the drop target.
    static func drag(from start: CGPoint, to end: CGPoint, steps: Int = 24, hoverMs: Int = 340, flags: CGEventFlags = []) -> Bool {
        guard let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: .left),
              let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left)
        else { return false }
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        up.setIntegerValueField(.mouseEventClickState, value: 1)
        let holdMods = flags.contains(.maskShift) || flags.contains(.maskAlternate)
        if !flags.isEmpty {
            move.flags = flags
            down.flags = flags
            up.flags = flags
        }

        // 1. Move to source and dwell briefly before pressing down.
        move.post(tap: .cghidEventTap)
        usleep(50_000)

        if holdMods {
            postModifiers(flags, down: true)
            usleep(25_000)
        }
        defer {
            if holdMods {
                usleep(25_000)
                postModifiers(flags, down: false)
            }
        }

        // 2. Press down and hold so Finder/AppKit selects the source item cleanly.
        down.post(tap: .cghidEventTap)
        usleep(90_000)

        // 3. Initial 5 pt drag nudge along the trajectory to cross macOS's drag-session threshold.
        let dx = end.x - start.x
        let dy = end.y - start.y
        let dist = hypot(dx, dy)
        if dist > 6.0 {
            let nudge = CGPoint(x: start.x + (dx / dist) * 5.0, y: start.y + (dy / dist) * 5.0)
            if let nudgeEv = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: nudge, mouseButton: .left) {
                if !flags.isEmpty { nudgeEv.flags = flags }
                nudgeEv.post(tap: .cghidEventTap)
            }
            usleep(55_000)
        }

        // 4. Smooth eased glide across the path so macOS tracks the active drag session cleanly.
        let n = max(4, min(40, steps))
        for i in 1...n {
            let linear = CGFloat(i) / CGFloat(n)
            // Smoothstep ease-in-out slows gently on approach to the drop target.
            let t = linear * linear * (3.0 - 2.0 * linear)
            let pt = CGPoint(x: start.x + dx * t, y: start.y + dy * t)
            if let dragEv = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
                if !flags.isEmpty { dragEv.flags = flags }
                dragEv.post(tap: .cghidEventTap)
            }
            usleep(14_000)
        }

        // 5. Target-acquisition hover dwell at destination: emit periodic leftMouseDragged updates
        //    with a 1 pt micro-nudge ending squarely on `end` so NSDraggingDestination.draggingUpdated:
        //    fires and visibly highlights the destination folder/control before release.
        let clampedHover = max(0, min(1200, hoverMs))
        if clampedHover > 0 {
            let hoverTicks = 4
            let tickUs = UInt32((clampedHover / hoverTicks) * 1000)
            let offsets: [CGPoint] = [
                CGPoint(x: 0, y: 0),
                CGPoint(x: 1, y: 0),
                CGPoint(x: -1, y: 0),
                CGPoint(x: 0, y: 0)
            ]
            for off in offsets {
                let hp = CGPoint(x: end.x + off.x, y: end.y + off.y)
                if let hoverEv = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: hp, mouseButton: .left) {
                    hoverEv.post(tap: .cghidEventTap)
                }
                usleep(tickUs)
            }
        }

        // 6. Release cleanly at the acquired target and let macOS settle the drop.
        up.post(tap: .cghidEventTap)
        usleep(60_000)
        return true
    }

    // Scroll by dx/dy in pixels. Positive dy scrolls up, negative dy scrolls down.
    static func scroll(dx: Int32, dy: Int32) -> Bool {
        guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else {
            return false
        }
        ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        ev.post(tap: .cghidEventTap)
        return true
    }

    static func mouseLocation() -> CGPoint? {
        return CGEvent(source: nil)?.location
    }

    static func imageLocation(fromScreen point: CGPoint, screenshotID: String? = nil) -> CGPoint? {
        guard let geometry = screenshotGeometry(id: screenshotID) else { return nil }
        let pixel = geometry.pixel(fromPoint: point)
        return geometry.contains(pixel: pixel) ? pixel : nil
    }

    static func type(text: String, shouldContinue: () -> Bool) -> Bool {
        // Type by Unicode injection
        for scalar in text.unicodeScalars {
            guard shouldContinue() else { return false }
            let value = scalar.value
            let utf16: [UniChar]
            if value <= 0xFFFF {
                utf16 = [UniChar(value)]
            } else {
                // surrogate pair
                let v = value - 0x10000
                let high = UniChar(0xD800 + (v >> 10))
                let low  = UniChar(0xDC00 + (v & 0x3FF))
                utf16 = [high, low]
            }

            guard let evDown = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let evUp   = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
            else { return false }

            evDown.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            evUp.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)

            evDown.post(tap: .cghidEventTap)
            usleep(3_000)
            evUp.post(tap: .cghidEventTap)
            usleep(3_000)
        }
        return true
    }

    // MARK: - OCR using Vision framework

    /// OCR result for a detected text element
    struct OCRResult {
        let text: String
        let x: Int
        let y: Int
        let w: Int
        let h: Int
        let confidence: Float
    }

    /// Performs OCR on a CGImage and returns detected text with bounding boxes
    /// Vision returns normalized boxes. Convert directly to the caller's
    /// top-left pixel grid, rounding only once even when we skipped a resize.
    static func performOCR(on image: CGImage, reportingSize: CGSize? = nil, accurate: Bool = false) throws -> [OCRResult] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        let width = reportingSize?.width ?? CGFloat(image.width)
        let height = reportingSize?.height ?? CGFloat(image.height)
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let box = observation.boundingBox
            return OCRResult(
                text: candidate.string,
                x: Int(box.minX * width),
                y: Int((1 - box.maxY) * height),
                w: Int(box.width * width),
                h: Int(box.height * height),
                confidence: candidate.confidence
            )
        }
    }

    private static func cursorPixel(_ point: CGPoint?, in bounds: CGRect, image: CGImage) -> CGPoint? {
        guard let point, bounds.width > 0, bounds.height > 0 else { return nil }
        let geometry = CaptureGeometry(
            imageSize: CGSize(width: image.width, height: image.height),
            visibleBounds: bounds
        )
        let pixel = geometry.pixel(fromPoint: point)
        return geometry.contains(pixel: pixel) ? pixel : nil
    }

    private static func imageWithCursor(
        _ image: CGImage, point: CGPoint?, geometry: CaptureGeometry, cursor: CaptureCursor,
        markerBounds: CGRect? = nil
    ) -> CGImage {
        guard let point else { return image }
        let pixel = geometry.pixel(fromPoint: point)
        guard geometry.contains(pixel: pixel) else { return image }
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }

        context.draw(image, in: CGRect(origin: .zero, size: geometry.imageSize))
        if let markerBounds {
            let start = geometry.pixel(fromPoint: markerBounds.origin)
            let end = geometry.pixel(fromPoint: CGPoint(x: markerBounds.maxX, y: markerBounds.maxY))
            context.clip(to: CGRect(x: start.x, y: geometry.imageSize.height - end.y,
                                    width: end.x - start.x, height: end.y - start.y))
        }
        let center = CGPoint(x: pixel.x, y: geometry.imageSize.height - pixel.y)
        let color: CGColor
        if case .agent = cursor {
            color = CGColor(red: 0.06, green: 0.6, blue: 1, alpha: 1)
        } else {
            color = CGColor(red: 1, green: 0.1, blue: 0.1, alpha: 0.9)
        }
        context.setStrokeColor(color)
        context.setFillColor(color)
        context.setLineWidth(3)
        context.strokeEllipse(in: CGRect(x: center.x - 12, y: center.y - 12, width: 24, height: 24))
        context.fillEllipse(in: CGRect(x: center.x - 2, y: center.y - 2, width: 4, height: 4))
        return context.makeImage() ?? image
    }

    static func listDisplays() -> [[String: Any]] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        let mainID = CGMainDisplayID()
        return ids.prefix(Int(count)).compactMap { id in
            guard let display = displayInfo(id: id) else { return nil }
            return [
                "id": Int(id),
                "main": id == mainID,
                "bounds": [
                    "x": display.bounds.minX, "y": display.bounds.minY,
                    "w": display.bounds.width, "h": display.bounds.height
                ],
                "pixel_w": display.pixelWidth,
                "pixel_h": display.pixelHeight,
                "rotation": display.rotation
            ]
        }
    }

    private static func displayInfo(id: CGDirectDisplayID) -> DisplayInfo? {
        guard CGDisplayIsActive(id) != 0 else { return nil }
        let bounds = CGDisplayBounds(id)
        let width = CGDisplayPixelsWide(id)
        let height = CGDisplayPixelsHigh(id)
        guard bounds.width > 0, bounds.height > 0, width > 0, height > 0 else { return nil }
        return DisplayInfo(id: id, bounds: bounds, pixelWidth: width, pixelHeight: height, rotation: CGDisplayRotation(id))
    }

    private static func screenshotGeometry(id: String?) -> CaptureGeometry? {
        let screenshot = screenshotLock.withLock {
            if let id { return screenshots.first(where: { $0.id == id }) }
            return screenshots.last
        }
        if let screenshot {
            guard screenshot.display == displayInfo(id: screenshot.display.id) else { return nil }
            return screenshot.geometry
        }
        guard id == nil, let display = displayInfo(id: CGMainDisplayID()) else { return nil }
        return CaptureGeometry(
            imageSize: CGSize(width: display.pixelWidth, height: display.pixelHeight),
            visibleBounds: display.bounds
        )
    }

    static func screenPoint(from point: CGPoint, space: CoordinateSpace, screenshotID: String?) -> CGPoint? {
        switch space {
        case .screenPoints:
            return point
        case .imagePixels:
            guard let geometry = screenshotGeometry(id: screenshotID), geometry.contains(pixel: point) else { return nil }
            return geometry.point(fromImage: point)
        }
    }

    // MARK: - Window listing and capture

    /// Claude API image size limits
    /// - Playwright MCP targets 1.15 megapixels (~1124x1072) - most reliable
    /// - 2000 pixels: limit for many-image requests (>20 images)
    /// - 8000 pixels: hard limit for single image requests
    static let defaultMaxDimension: Int = 1120  // Playwright MCP target (~1.15MP)
    static let safeMaxDimension: Int = 2000     // Safe for many-image requests
    static let hardMaxDimension: Int = 8000     // Hard limit from Claude API

    /// Resize mode for large images
    enum ResizeMode: String {
        case crop   // Default: crop to size, cursor-aware, preserves pixel accuracy
        case scale  // Scale down proportionally (loses pixel accuracy for clicks)
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let delta = start.duration(to: .now).components
        return Double(delta.seconds) * 1_000 + Double(delta.attoseconds) / 1e15
    }

    /// Captures a specific window by ID, PID, app name, or title
    /// Priority: windowID > pid > app > title (uses first match)
    /// maxDimension: if > 0, resizes image to keep largest dimension under this limit
    /// resizeMode: .crop (default) preserves pixel accuracy; .scale resizes proportionally
    /// returnBase64: if true, includes base64-encoded PNG in response (skips file write if path is nil)
    /// performOCR: if true, runs text detection and includes results in response
    static func captureWindow(
        windowID: CGWindowID? = nil,
        pid: pid_t? = nil,
        app: String? = nil,
        title: String? = nil,
        path: String? = "/tmp/anemll_window.png",
        cursor: CaptureCursor = .physical,
        maxDimension: Int = 0,
        resizeMode: ResizeMode = .crop,
        returnBase64: Bool = false,
        runOCR: Bool = false,
        onRead: (CGWindowID, pid_t, CGSize) -> Void = { _, _, _ in },
        shouldContinue: () -> Bool = { true }
    ) async throws -> [String: Any] {
        let started = ContinuousClock.now
        try checkCapture(shouldContinue)
        guard CGPreflightScreenCaptureAccess() else { throw Err.screenCaptureNotAllowed }
        guard let id = findWindowID(windowID: windowID, pid: pid, app: app, title: title),
              let info = getWindowInfo(windowID: id),
              let stamp = WindowStamp(id: id, pid: pid, info: info)
        else { throw Err.windowNotFound }
        let frameSource = try await ScreenCaptureBackend.frameSource(for: .window(stamp))
        try checkCapture(shouldContinue)
        let image = try await frameSource()
        try checkCapture(shouldContinue)
        onRead(id, stamp.pid, stamp.bounds.size)
        return try processWindowFrame(image, stamp: stamp, started: started,
                                      cursor: cursor, maxDimension: maxDimension, resizeMode: resizeMode,
                                      path: path, returnBase64: returnBase64, runOCR: runOCR,
                                      shouldContinue: shouldContinue)
    }

    static func processWindowFrame(
        _ image: CGImage, stamp: WindowStamp, started: ContinuousClock.Instant,
        cursor: CaptureCursor, maxDimension: Int, resizeMode: ResizeMode,
        path: String?, returnBase64: Bool, runOCR: Bool, shouldContinue: () -> Bool = { true }
    ) throws -> [String: Any] {
        try checkCapture(shouldContinue)
        let captureMS = milliseconds(since: started)
        let resizeStart = ContinuousClock.now
        let bounds = stamp.bounds
        let needsPNG = path != nil || returnBase64
        let point: CGPoint?
        switch cursor {
        case .hidden:
            point = nil
        case .physical:
            point = mouseLocation()
        case .agent(let position):
            point = position?.point(in: stamp.id, owner: stamp.pid, bounds: bounds)
        }
        let nativePixel = cursorPixel(point, in: bounds, image: image)
        let capture = CaptureImage(image, maxDimension: maxDimension, mode: resizeMode,
                                   cursor: nativePixel, ocrOnly: runOCR && !needsPNG)
        let windowGeometry = capture.geometry(in: CGRect(origin: .zero, size: bounds.size))
        var result = capture.resizeInfo
        result["capture_ms"] = captureMS
        result["resize_ms"] = milliseconds(since: resizeStart)
        result["ok"] = true
        result["w"] = Int(windowGeometry.imageSize.width)
        result["h"] = Int(windowGeometry.imageSize.height)
        result["window_id"] = Int(stamp.id)
        result["ts"] = Int(Date().timeIntervalSince1970)
        if runOCR {
            try checkCapture(shouldContinue)
            let ocrStart = ContinuousClock.now
            let results: [OCRResult]
            do {
                results = try performOCR(on: capture.image, reportingSize: windowGeometry.imageSize)
            } catch {
                results = []
                result["ocr_error"] = error.localizedDescription
            }
            result["ocr_ms"] = milliseconds(since: ocrStart)
            result["ocr_input_w"] = capture.image.width
            result["ocr_input_h"] = capture.image.height
            result["ocr"] = results.map { observation -> [String: Any] in
                let center = CGPoint(
                    x: CGFloat(observation.x) + CGFloat(observation.w) / 2,
                    y: CGFloat(observation.y) + CGFloat(observation.h) / 2
                )
                let click = windowGeometry.point(fromImage: center)
                return [
                    "text": observation.text,
                    "x": observation.x,
                    "y": observation.y,
                    "w": observation.w,
                    "h": observation.h,
                    "confidence": Double(observation.confidence),
                    "click_x": Int(click.x),
                    "click_y": Int(click.y)
                ]
            }
            result["ocr_count"] = results.count
            result["ocr_scale"] = windowGeometry.imageSize.width / windowGeometry.visibleBounds.width
        }
        let png: Data?
        if needsPNG {
            try checkCapture(shouldContinue)
            let encodeStart = ContinuousClock.now
            let marked = imageWithCursor(capture.image, point: point, geometry: capture.geometry(in: bounds), cursor: cursor)
            png = try CaptureImage.pngData(marked)
            if returnBase64 { result["image_base64"] = png?.base64EncodedString() }
            result["encode_ms"] = milliseconds(since: encodeStart)
        } else {
            png = nil
            result["encode_ms"] = 0.0
        }
        // A tab switch or resize during Vision or PNG encoding invalidates the
        // image and its offsets. Do not publish that frame to disk or the client.
        try checkCapture(shouldContinue)
        let info = try stamp.validate()
        for key in ["app", "title", "pid", "bounds"] { result[key] = info[key] }
        try checkCapture(shouldContinue)
        if let png, let path {
            try png.write(to: URL(fileURLWithPath: path), options: .atomic)
            result["path"] = path
        }
        let observation = WindowCapture(
            id: UUID().uuidString, stamp: stamp, geometry: windowGeometry
        )
        windowCaptureLock.withLock {
            windowCaptures.append(observation)
            if windowCaptures.count > 16 { windowCaptures.removeFirst() }
        }
        result["capture_id"] = observation.id
        result["total_ms"] = milliseconds(since: started)
        return result
    }

    static func offsetFromCapture(
        _ captureID: String, windowID: CGWindowID, pid: pid_t?, pixel: CGPoint
    ) throws -> (offset: CGPoint, pid: pid_t, size: CGSize) {
        let capture = windowCaptureLock.withLock { windowCaptures.first(where: { $0.id == captureID }) }
        guard let capture, capture.stamp.id == windowID,
              pid == nil || pid == capture.stamp.pid,
              capture.geometry.contains(pixel: pixel),
              capture.stamp.matches(getWindowInfo(windowID: windowID), allowMove: true)
        else { throw Err.capturePointUnavailable }
        return (capture.geometry.point(fromImage: pixel), capture.stamp.pid, capture.stamp.bounds.size)
    }

    private static func rect(from info: [String: Any]) -> CGRect? {
        guard let bounds = info["bounds"] as? [String: Double],
              let x = bounds["x"], let y = bounds["y"],
              let width = bounds["w"], let height = bounds["h"],
              x.isFinite, y.isFinite, width.isFinite, height.isFinite, width > 0, height > 0
        else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    // MARK: - Burst capture

    /// A requested interval may be a full minute. Check revocation during
    /// longer waits so a stopped burst can promptly discard its partial files.
    static func waitForFrame(
        until deadline: ContinuousClock.Instant, shouldContinue: () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        while true {
            try Task.checkCancellation()
            guard shouldContinue() else { throw Err.stopped }
            let now = clock.now
            guard now < deadline else { return }
            try await clock.sleep(until: min(deadline, now.advanced(by: .milliseconds(100))))
        }
    }

    /// Captures multiple frames rapidly for animation/video analysis
    /// - count: number of frames to capture (default 10)
    /// - intervalMs: milliseconds between captures (default 100 = 10 fps)
    /// - Returns the paths of the frames written for this request.
    static func burstCapture(
        windowID: CGWindowID? = nil,
        pid: pid_t? = nil,
        app: String? = nil,
        title: String? = nil,
        count: Int = 10,
        intervalMs: Int = 100,
        maxDimension: Int = 0,
        resizeMode: ResizeMode = .crop,
        basePath: String = "/tmp/anemll_burst_\(UUID().uuidString)",
        onRead: (CGWindowID, pid_t, CGSize) -> Void = { _, _, _ in },
        shouldContinue: () -> Bool = { true }
    ) async throws -> [String: Any] {
        guard shouldContinue() else { throw Err.stopped }
        guard CGPreflightScreenCaptureAccess() else {
            throw Err.screenCaptureNotAllowed
        }

        let target: ScreenCaptureBackend.Target
        if windowID != nil || pid != nil || app != nil || title != nil {
            guard let winID = findWindowID(windowID: windowID, pid: pid, app: app, title: title),
                  let info = getWindowInfo(windowID: winID),
                  let stamp = WindowStamp(id: winID, pid: pid, info: info)
            else {
                throw Err.windowNotFound
            }
            target = .window(stamp)
        } else {
            target = .display(CGMainDisplayID())
        }
        let frameSource = try await ScreenCaptureBackend.frameSource(for: target)

        var frames: [[String: Any]] = []
        var complete = false
        defer {
            if !complete {
                for frame in frames {
                    if let path = frame["path"] as? String { try? FileManager.default.removeItem(atPath: path) }
                }
            }
        }
        let startTime = ContinuousClock.now

        let frameCount = max(1, min(count, 100))
        let interval = max(10, min(intervalMs, 60_000))
        let clock = ContinuousClock()
        var nextFrame = clock.now
        for i in 0..<frameCount {
            try await waitForFrame(until: nextFrame, shouldContinue: shouldContinue)
            nextFrame = clock.now.advanced(by: .milliseconds(interval))
            let image: CGImage
            do {
                image = try await frameSource()
            } catch Err.windowChanged {
                throw Err.windowChanged
            } catch {
                try Task.checkCancellation()
                continue
            }
            guard shouldContinue() else { throw Err.stopped }
            if case .window(let stamp) = target { onRead(stamp.id, stamp.pid, stamp.bounds.size) }

            let capture = CaptureImage(image, maxDimension: maxDimension, mode: resizeMode)
            var frameInfo = capture.resizeInfo
            guard let data = try? CaptureImage.pngData(capture.image) else { continue }
            guard shouldContinue() else { throw Err.stopped }
            if case .window(let stamp) = target { try stamp.validate() }
            let path = "\(basePath)_\(i).png"
            do {
                try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            } catch {
                continue
            }

            frameInfo["path"] = path
            frameInfo["frame"] = i
            frameInfo["w"] = capture.image.width
            frameInfo["h"] = capture.image.height
            frameInfo["ts"] = Int(Date().timeIntervalSince1970 * 1000)
            frames.append(frameInfo)
        }

        try Task.checkCancellation()
        guard shouldContinue() else { throw Err.stopped }
        guard !frames.isEmpty else { throw Err.captureFailed }
        complete = true
        let elapsed = startTime.duration(to: .now).components
        let duration = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1_000_000_000_000_000_000

        return [
            "ok": true,
            "count": frames.count,
            "requested": frameCount,
            "interval_ms": interval,
            "duration_ms": Int(duration * 1000),
            "fps": frames.count > 1 ? Double(frames.count - 1) / duration : 0,
            "frames": frames
        ]
    }

    static func windowPoint(
        windowID: CGWindowID?, pid: pid_t?, app: String?, title: String?,
        offset: CGPoint?, expectedSize: CGSize? = nil
    ) throws -> (CGPoint, [String: Any]) {
        guard let id = findWindowID(windowID: windowID, pid: pid, app: app, title: title),
              var info = getWindowInfo(windowID: id),
              info["on_screen"] as? Bool == true,
              pid.map({ Int($0) == info["pid"] as? Int }) ?? true,
              let bounds = rect(from: info)
        else { throw Err.windowNotFound }
        if let expectedSize, expectedSize != bounds.size { throw Err.windowChanged }

        let point = offset.map { CGPoint(x: bounds.minX + $0.x, y: bounds.minY + $0.y) }
            ?? CGPoint(x: bounds.midX, y: bounds.midY)
        guard point.x >= bounds.minX, point.x < bounds.maxX,
              point.y >= bounds.minY, point.y < bounds.maxY
        else { throw Err.windowPointOutside }

        info.removeValue(forKey: "id")
        info.removeValue(forKey: "on_screen")
        info["window_id"] = Int(id)
        return (point, info)
    }

    /// Find a window ID based on various criteria
    private static func findWindowID(
        windowID: CGWindowID?,
        pid: pid_t?,
        app: String?,
        title: String?
    ) -> CGWindowID? {
        // Callers fetch the live window metadata next, which also verifies an explicit ID.
        if let windowID { return windowID == overlayWindowID ? nil : windowID }

        // Otherwise search through windows
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []

        let overlay = overlayWindowID.map(Int.init)
        for window in windows {
            guard let winID = window[kCGWindowNumber as String] as? Int, winID != overlay else { continue }

            // Match by PID
            if let targetPID = pid {
                if let winPID = window[kCGWindowOwnerPID as String] as? Int, winPID == Int(targetPID) {
                    // If app or title also specified, they must match too
                    if let targetApp = app {
                        guard let winApp = window[kCGWindowOwnerName as String] as? String,
                              winApp.localizedCaseInsensitiveContains(targetApp) else { continue }
                    }
                    if let targetTitle = title {
                        guard let winTitle = window[kCGWindowName as String] as? String,
                              winTitle.localizedCaseInsensitiveContains(targetTitle) else { continue }
                    }
                    return CGWindowID(winID)
                }
                continue
            }

            // Match by app name
            if let targetApp = app {
                guard let winApp = window[kCGWindowOwnerName as String] as? String,
                      winApp.localizedCaseInsensitiveContains(targetApp) else { continue }
                // If title also specified, it must match too
                if let targetTitle = title {
                    guard let winTitle = window[kCGWindowName as String] as? String,
                          winTitle.localizedCaseInsensitiveContains(targetTitle) else { continue }
                }
                return CGWindowID(winID)
            }

            // Match by title only
            if let targetTitle = title {
                guard let winTitle = window[kCGWindowName as String] as? String,
                      winTitle.localizedCaseInsensitiveContains(targetTitle) else { continue }
                return CGWindowID(winID)
            }
        }

        return nil
    }

    /// Get info for a specific window by ID
    static func getWindowInfo(windowID: CGWindowID) -> [String: Any]? {
        let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]] ?? []

        for window in windows {
            guard let winID = window[kCGWindowNumber as String] as? Int, winID == Int(windowID) else { continue }

            var info: [String: Any] = ["id": winID]

            if let ownerName = window[kCGWindowOwnerName as String] as? String {
                info["app"] = ownerName
            }
            if let ownerPID = window[kCGWindowOwnerPID as String] as? Int {
                info["pid"] = ownerPID
            }
            if let windowName = window[kCGWindowName as String] as? String, !windowName.isEmpty {
                info["title"] = windowName
            }
            if let onScreen = window[kCGWindowIsOnscreen as String] as? Bool {
                info["on_screen"] = onScreen
            }
            if let bounds = window[kCGWindowBounds as String] as? [String: Any] {
                if let x = bounds["X"] as? Double,
                   let y = bounds["Y"] as? Double,
                   let w = bounds["Width"] as? Double,
                   let h = bounds["Height"] as? Double {
                    info["bounds"] = ["x": x, "y": y, "w": w, "h": h]
                }
            }

            return info
        }

        return nil
    }

    static func listWindows(onScreenOnly: Bool = true, includeOverlay: Bool = false) -> [[String: Any]] {
        let options: CGWindowListOption = onScreenOnly
            ? [.optionOnScreenOnly, .excludeDesktopElements]
            : [.optionAll]

        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let overlay = includeOverlay ? nil : overlayWindowID.map(Int.init)
        var results: [[String: Any]] = []
        for window in windowList {
            if let overlay, window[kCGWindowNumber as String] as? Int == overlay { continue }
            var info: [String: Any] = [:]

            if let windowID = window[kCGWindowNumber as String] as? Int {
                info["id"] = windowID
            }
            if let ownerName = window[kCGWindowOwnerName as String] as? String {
                info["app"] = ownerName
            }
            if let ownerPID = window[kCGWindowOwnerPID as String] as? Int {
                info["pid"] = ownerPID
            }
            if let windowName = window[kCGWindowName as String] as? String, !windowName.isEmpty {
                info["title"] = windowName
            }
            if let layer = window[kCGWindowLayer as String] as? Int {
                info["layer"] = layer
            }
            if let alpha = window[kCGWindowAlpha as String] as? Double {
                info["alpha"] = alpha
            }
            if let bounds = window[kCGWindowBounds as String] as? [String: Any] {
                if let x = bounds["X"] as? Double,
                   let y = bounds["Y"] as? Double,
                   let w = bounds["Width"] as? Double,
                   let h = bounds["Height"] as? Double {
                    info["bounds"] = ["x": x, "y": y, "w": w, "h": h]
                }
            }
            if let isOnScreen = window[kCGWindowIsOnscreen as String] as? Bool {
                info["on_screen"] = isOnScreen
            }

            // Only include windows with bounds (skip system UI elements without size)
            if info["bounds"] != nil {
                results.append(info)
            }
        }

        return results
    }
}
