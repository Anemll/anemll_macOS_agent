import ApplicationServices
import AppKit
import Foundation

/// A screen or window-relative position owned by this server. It never posts a mouse event.
final class AgentPointer {
    // Feedback carries no field values, OCR text or window titles. A read is a
    // visual notification only and must never retarget a subsequent action.
    enum Activity: String {
        case read, move, press, edit, limit
        case down = "scroll_down", up = "scroll_up", left = "scroll_left", right = "scroll_right"
    }

    enum Action {
        case move
        case inspect(pageOnly: Bool, expected: URL?)
        case press(expectedRole: String?, expectedTitle: String?, link: URL? = nil)
        case scroll(ScrollAxis, fraction: Double)
        case setText(String, expectedValue: String?)
    }

    enum ScrollAxis: String {
        case horizontal
        case vertical

        var attribute: String {
            switch self {
            case .horizontal: return kAXHorizontalScrollBarAttribute
            case .vertical: return kAXVerticalScrollBarAttribute
            }
        }
    }

    enum Failure: Error {
        case invalidArguments(String)
        case windowNotFound
        case accessibilityRequired
        case actionUnavailable(String)
        case actionFailed(AXError)
        case stopped

        var response: (status: Int, error: String, detail: String) {
            switch self {
            case .invalidArguments(let detail):
                return (400, "bad_request", detail)
            case .windowNotFound:
                return (404, "window_not_found", "The target window is no longer on screen or its owner does not match.")
            case .accessibilityRequired:
                return (403, "accessibility_not_allowed", "Enable Accessibility for AnemllAgentHost.")
            case .actionUnavailable(let detail):
                return (409, "accessibility_action_unavailable", detail)
            case .actionFailed(let error):
                return (409, "accessibility_action_failed", "The application returned Accessibility error \(error.rawValue). Check the window before retrying.")
            case .stopped:
                return (503, "server_stopped", "The server stopped before the Accessibility action could run.")
            }
        }
    }

    struct WindowKey: Equatable {
        let id: CGWindowID
        let pid: pid_t
    }

    enum Position: Equatable {
        // A screen move keeps absolute coordinates, but its feedback belongs to the
        // surface that was under the point when the request arrived.
        case screen(CGPoint, surface: WindowKey?)
        case window(id: CGWindowID, pid: pid_t, offset: CGPoint)

        var surface: WindowKey? {
            switch self {
            case .screen(_, let surface): return surface
            case .window(let id, let pid, _): return WindowKey(id: id, pid: pid)
            }
        }

        func point(in id: CGWindowID, owner: pid_t, bounds: CGRect) -> CGPoint? {
            guard surface == WindowKey(id: id, pid: owner) else { return nil }
            switch self {
            case .screen(let point, _):
                return bounds.contains(point) ? point : nil
            case .window(_, _, let offset):
                let point = CGPoint(x: bounds.minX + offset.x, y: bounds.minY + offset.y)
                return bounds.contains(point) ? point : nil
            }
        }
    }

    private struct Window {
        let id: CGWindowID
        let pid: pid_t
        let bounds: CGRect
        let info: [String: Any]
        var key: WindowKey { WindowKey(id: id, pid: pid) }
        var layer: Int { info["layer"] as? Int ?? 0 }
        var surface: WindowBinding.Surface {
            .init(key: key, frame: .init(bounds: bounds, title: info["title"] as? String))
        }

        init?(_ info: [String: Any]) {
            guard let id = info["id"] as? Int, let windowID = CGWindowID(exactly: id),
                  let owner = info["pid"] as? Int, let pid = pid_t(exactly: owner), pid > 0,
                  let bounds = info["bounds"] as? [String: Double],
                  let x = bounds["x"], let y = bounds["y"],
                  let width = bounds["w"], let height = bounds["h"],
                  x.isFinite, y.isFinite, width.isFinite, height.isFinite, width > 0, height > 0
            else { return nil }
            self.id = windowID
            self.pid = pid
            self.bounds = CGRect(x: x, y: y, width: width, height: height)
            self.info = info
        }

        func point(at offset: CGPoint) -> CGPoint? {
            let point = CGPoint(x: bounds.minX + offset.x, y: bounds.minY + offset.y)
            guard bounds.contains(point) else { return nil }
            return point
        }

        func matches(_ other: CGRect, tolerance: CGFloat = 1) -> Bool {
            surface.frame.matches(other, tolerance: tolerance)
        }
    }

    /// A rectangle of exposed desktop pixels around the tip, in Quartz screen points.
    /// Keep the whole badge off foreground windows even if only its tail would cross one.
    struct Feedback {
        let point: CGPoint
        let bounds: CGRect
        let layer: Int
        let needsOrdering: Bool

        static func excluding(_ cover: CGRect, from area: CGRect, around point: CGPoint) -> CGRect? {
            let overlap = area.intersection(cover)
            guard !overlap.isEmpty else { return area }
            guard !overlap.contains(point) else { return nil }
            let candidates = [
                area.divided(atDistance: overlap.minX - area.minX, from: .minXEdge).slice,
                area.divided(atDistance: area.maxX - overlap.maxX, from: .maxXEdge).slice,
                area.divided(atDistance: overlap.minY - area.minY, from: .minYEdge).slice,
                area.divided(atDistance: area.maxY - overlap.maxY, from: .maxYEdge).slice
            ]
            return candidates.filter { $0.contains(point) }.max { $0.width * $0.height < $1.width * $1.height }
        }
    }

    private static func displayBounds(at point: CGPoint) -> CGRect? {
        var display = CGDirectDisplayID()
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count == 1 else { return nil }
        return CGDisplayBounds(display)
    }

    static func isRecordingSurface(layer: Int, bounds: CGRect, display: CGRect?,
                                   executable: @autoclosure () -> String?) -> Bool {
        // During a recording these two transparent windows can both report alpha 1.
        // Never exempt the recording toolbar, a normal window or a namesake app.
        guard bounds == display, layer >= Int(CGWindowLevelForKey(.mainMenuWindow)) else { return false }
        switch executable() {
        case "/usr/sbin/screencapture",
             "/System/Library/CoreServices/screencaptureui.app/Contents/MacOS/screencaptureui":
            return true
        default:
            return false
        }
    }

    private static func surfaces(includeOverlay: Bool = false) -> [Window] {
        ScreenAndInput.listWindows(includeOverlay: includeOverlay).compactMap(Window.init).filter { window in
            guard window.layer >= 0, (window.info["alpha"] as? Double ?? 1) > 0 else { return false }
            // The cursor is already excluded. Keep real windows, including
            // our own input panel, so we cannot press through an overlay.
            // Dock and Notification Center can each own a transparent, full-display
            // tracking surface. Keep their smaller panels and all application windows.
            if window.layer >= Int(CGWindowLevelForKey(.dockWindow)) {
                let display = displayBounds(at: window.bounds.origin)
                if ["Dock", "Notification Center"].contains(window.info["app"] as? String ?? ""),
                   display == window.bounds { return false }
                if isRecordingSurface(layer: window.layer, bounds: window.bounds, display: display,
                                      executable: NSRunningApplication(processIdentifier: window.pid)?.executableURL?.path) {
                    return false
                }
                // Full-display click-through HUD/cursor overlays (e.g. high-layer pointer HUDs at layer=102)
                // cover the entire display at high window levels while real full-screen apps
                // live at layer=0. Never let a full-display high-layer HUD blind exposure.
                if window.layer >= 100, display == window.bounds {
                    return false
                }
            }
            return true
        }
    }

    /// True when a higher window in the front-to-back stack is a transient elevated child surface
    /// belonging to `target`'s own interaction scope — such as a same-app `NSMenu` popup
    /// (`kCGPopUpMenuWindowLevel` = 101, e.g. Print sheet's `PDF ▾` menu), popover, or elevated sheet,
    /// OR a macOS system AppKit/Print XPC sheet helper (`com.apple.appkit.xpc.*` / `com.apple.print.*`)
    /// intersecting `target`.
    /// Peer normal windows of the same app (`coverLayer <= targetLayer`) and ALL foreign app windows
    /// (including password managers and AnemllAgentHost's own panels) STILL occlude `target` strictly.
    static func isOwnedTransientOverlay(
        coverPID: pid_t,
        coverLayer: Int,
        coverBounds: CGRect,
        coverBundleID: String?,
        targetPID: pid_t,
        targetLayer: Int,
        targetBounds: CGRect
    ) -> Bool {
        if coverPID == targetPID && coverLayer > targetLayer {
            return true
        }
        if let bid = coverBundleID?.lowercased(),
           (bid.hasPrefix("com.apple.appkit.xpc.") || bid.hasPrefix("com.apple.print.")),
           coverBounds.intersects(targetBounds) {
            return true
        }
        return false
    }

    /// True when `point` sits on the topmost visible surface and that surface is an elevated
    /// transient overlay belonging to `pid` (e.g. an open `NSMenu` popup at layer 101 hanging
    /// below a Print sheet, or an intersecting AppKit/Print XPC sheet). Returns `false` if ANY
    /// foreign window or panel covers `point` in front of the overlay.
    static func isPointInOwnedTransientOverlay(pid: pid_t, point: CGPoint, parentBounds: CGRect) -> Bool {
        let stack = surfaces()
        for win in stack {
            guard win.bounds.contains(point) else { continue }
            let bid = (win.pid == pid) ? nil : NSRunningApplication(processIdentifier: win.pid)?.bundleIdentifier
            return isOwnedTransientOverlay(
                coverPID: win.pid,
                coverLayer: win.layer,
                coverBounds: win.bounds,
                coverBundleID: bid,
                targetPID: pid,
                targetLayer: 0,
                targetBounds: parentBounds
            )
        }
        return false
    }

    /// Returns the exposed bounds + exposure geometry of an active elevated popup menu window
    /// owned by `pid` (e.g. `NSMenu` at `kCGPopUpMenuWindowLevel = 101`, or a popover `layer >= 25`)
    /// that is NOT covered by foreign windows. Used to scope OCR and input strictly to the active
    /// popup menu even when it extends beyond `parentBounds`.
    static func activePopupMenuExposure(pid: pid_t, parentBounds: CGRect) -> DesktopExposure? {
        let stack = surfaces()
        var displays = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &displays, &count) == .success, count > 0 else { return nil }
        let displayRects = displays.prefix(Int(count)).map(CGDisplayBounds)
        // macOS NSMenu popups sit at kCGPopUpMenuWindowLevel (101); avoid tiny tooltips (< 60x28).
        for (idx, win) in stack.enumerated() {
            guard win.pid == pid, win.layer >= 25,
                  win.bounds.width >= 60, win.bounds.height >= 28 else { continue }
            // Must be near or overlapping the parent window/sheet (within 240 pt margin) so
            // unrelated status-bar items on another corner of the display are never mistaken for a sheet popup.
            let expandedParent = parentBounds.insetBy(dx: -240, dy: -240)
            guard win.bounds.intersects(expandedParent) else { continue }
            let above: [CGRect] = stack.prefix(idx).compactMap { cover in
                // Submenus of the same app (higher layer) don't occlude their own menu surface;
                // ALL foreign app windows DO occlude strictly.
                if cover.pid == pid && cover.layer > win.layer { return nil }
                return cover.bounds
            }
            let exp = DesktopExposure(bounds: win.bounds, displays: displayRects, above: above)
            if !exp.regions.isEmpty { return exp }
        }
        return nil
    }

    /// Strictly exposed desktop regions on `displayBounds` (subtracting EVERY visible window,
    /// overlay, password manager, and AnemllAgentHost panel on that display). Never reads behind
    /// any window. Used for explicit `scope:"desktop"` perception and bare-desktop inspection
    /// when zero standard windows exist.
    static func desktopExposure(displayBounds: CGRect) -> DesktopExposure {
        let stack = surfaces()
        let above = stack.compactMap { win -> CGRect? in
            win.bounds.intersects(displayBounds) ? win.bounds : nil
        }
        return DesktopExposure(bounds: displayBounds, displays: [displayBounds], above: above)
    }

    /// Bind the same front-to-back stack used by the blue pointer, once
    /// per scan. Missing or ambiguous surfaces have no visible controls.
    static func exposure(pid:pid_t, bounds:CGRect, id:CGWindowID? = nil) -> DesktopExposure? {
        let stack = surfaces()
        let matches = stack.indices.filter { i in
            stack[i].pid == pid && stack[i].matches(bounds) &&
                (id.map { $0 == stack[i].id } ?? (stack[i].layer == 0))
        }
        guard matches.count == 1, let index = matches.first else { return nil }
        var displays = [CGDirectDisplayID](repeating:0,count:32), count:UInt32 = 0
        guard CGGetActiveDisplayList(32,&displays,&count) == .success, count > 0 else { return nil }
        let target = stack[index]
        let above: [CGRect] = stack.prefix(index).compactMap { cover in
            let coverBid = (cover.pid == target.pid) ? nil : NSRunningApplication(processIdentifier: cover.pid)?.bundleIdentifier
            if isOwnedTransientOverlay(
                coverPID: cover.pid,
                coverLayer: cover.layer,
                coverBounds: cover.bounds,
                coverBundleID: coverBid,
                targetPID: target.pid,
                targetLayer: target.layer,
                targetBounds: target.bounds
            ) {
                return nil
            }
            return cover.bounds
        }
        return DesktopExposure(bounds:target.bounds,displays:displays.prefix(Int(count)).map(CGDisplayBounds),
            above:above)
    }

    static func feedback(for position: Position) -> Feedback? {
        // Read the cursor's current order, but never count it as a covering window.
        let stack = surfaces(includeOverlay: true)
        let overlay = ScreenAndInput.overlayWindowID
        let point: CGPoint
        let layer: Int
        let needsOrdering: Bool
        var exposed: CGRect
        let above: ArraySlice<Window>
        if let surface = position.surface {
            guard let index = stack.firstIndex(where: { $0.key == surface }) else { return nil }
            let target = stack[index]
            guard let tip = position.point(in: target.id, owner: target.pid, bounds: target.bounds) else { return nil }
            point = tip
            layer = target.layer
            let menuLevels: [CGWindowLevelKey] = [.mainMenuWindow, .statusWindow, .popUpMenuWindow]
            if case .screen = position, menuLevels.contains(where: { layer == Int(CGWindowLevelForKey($0)) }) {
                exposed = .infinite
            } else {
                exposed = target.bounds
            }
            above = stack[..<index]
            needsOrdering = above.last?.id != overlay
        } else {
            guard case .screen(let tip, _) = position else { return nil }
            point = tip
            layer = -1  // Desktop feedback stays below ordinary application windows.
            exposed = .infinite
            above = stack[...]
            needsOrdering = false
        }
        guard let display = displayBounds(at: point) else { return nil }
        exposed = exposed.intersection(display)
        for window in above where window.id != overlay {
            guard let remaining = Feedback.excluding(window.bounds, from: exposed, around: point) else { return nil }
            exposed = remaining
        }
        guard exposed.contains(point) else { return nil }
        return Feedback(point: point, bounds: exposed, layer: layer, needsOrdering: needsOrdering)
    }

    private let positionLock = NSLock()
    private var position: Position?
    private let onActivity: (Position, Activity) -> Void
    private var overlayStatus: [String: Any] = ["state": "idle"]

    init(onActivity: @escaping (Position, Activity) -> Void = { _, _ in }) {
        self.onActivity = onActivity
    }

    func overlayInfo() -> [String: Any] {
        positionLock.withLock { overlayStatus }
    }

    func reportOverlay(_ state: String, activity: Activity? = nil, target: WindowKey? = nil) {
        var info: [String: Any] = ["state": state]
        if let activity { info["action"] = activity.rawValue }
        if let target { info["window_id"] = Int(target.id) }
        positionLock.withLock { overlayStatus = info }
    }

    func didRead(id: CGWindowID, pid: pid_t, size: CGSize) {
        let offset = CGPoint(x: max(size.width / 2, size.width - 52), y: min(size.height / 2, 42))
        onActivity(.window(id: id, pid: pid, offset: offset), .read)
    }

    func snapshot() -> Position? {
        positionLock.withLock { position }
    }

    private func publish(_ next: Position, activity: Activity = .move) {
        positionLock.withLock { position = next }
        onActivity(next, activity)
    }

    func location() -> [String: Any]? {
        guard let position = snapshot() else { return nil }
        switch position {
        case .screen(let point, _):
            guard Self.isOnDisplay(point) else { return nil }
            return Self.screenInfo(point)
        case .window(let id, let pid, let offset):
            guard let window = Self.visibleWindow(id: id, pid: pid),
                  let point = window.point(at: offset) else { return nil }
            return Self.locationInfo(window: window, offset: offset, point: point)
        }
    }

    private static func screenInfo(_ point: CGPoint) -> [String: Any] {
        ["pointer": "agent", "x": point.x, "y": point.y, "space": "screen_points"]
    }

    private static func visibleWindow(id: CGWindowID, pid: pid_t) -> Window? {
        guard let info = ScreenAndInput.getWindowInfo(windowID: id), info["on_screen"] as? Bool == true,
              let window = Window(info), window.pid == pid else { return nil }
        return window
    }

    static func screenPoint(for position: Position) -> CGPoint? {
        switch position {
        case .screen(let point, _):
            return isOnDisplay(point) ? point : nil
        case .window(let id, let pid, let offset):
            return visibleWindow(id: id, pid: pid)?.point(at: offset)
        }
    }

    private static func isOnDisplay(_ point: CGPoint) -> Bool {
        var count: UInt32 = 0
        return point.x.isFinite && point.y.isFinite &&
            CGGetDisplaysWithPoint(point, 0, nil, &count) == .success && count > 0
    }

    /// A screen move works even over empty desktop. For actions, ask Accessibility which
    /// window is actually at this point. Never fall back to the user's mouse location.
    func performScreen(_ action: Action, at requested: CGPoint?, isEnabled: () -> Bool) throws -> [String: Any] {
        if requested == nil, case .window(let id, let pid, let offset) = snapshot() {
            return try perform(action, windowID: id, expectedPID: pid, offset: offset,
                               expectedSize: nil, isEnabled: isEnabled)
        }
        guard let point = requested ?? snapshot().flatMap(Self.screenPoint(for:)), Self.isOnDisplay(point) else {
            throw Failure.invalidArguments("Supply a point on an active display or move the agent pointer first.")
        }
        guard isEnabled() else { throw Failure.stopped }
        if case .move = action {
            let surface = Self.surfaces().first { $0.bounds.contains(point) }?.key
            publish(.screen(point, surface: surface))
            var result = Self.screenInfo(point)
            result["ok"] = true
            return result
        }
        guard AXIsProcessTrusted() else { throw Failure.accessibilityRequired }
        let system = Self.timed(AXUIElementCreateSystemWide())
        var element: AXUIElement?
        var owner: pid_t = 0
        let windows = Self.windows()
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success,
              let element, AXUIElementGetPid(element, &owner) == .success,
              let root = Self.elementAttribute(Self.timed(element), kAXWindowAttribute),
              let frame = try Self.frame(of: root),
              let window = windows.first(where: {
                  $0.pid == owner && $0.matches(frame) && $0.bounds.contains(point)
              })
        else { throw Failure.actionUnavailable("No accessible window at the screen point. Use a specific window_id.") }
        let offset = CGPoint(x: point.x - window.bounds.minX, y: point.y - window.bounds.minY)
        return try perform(action, in: window, windows: windows, offset: offset, isEnabled: isEnabled)
    }

    func perform(
        _ action: Action,
        windowID: CGWindowID?,
        expectedPID: pid_t?,
        app: String? = nil,
        title: String? = nil,
        offset: CGPoint?,
        expectedSize: CGSize?,
        isEnabled: () -> Bool
    ) throws -> [String: Any] {
        let windows = Self.windows()
        let matches = windows.filter { window in
            if let windowID, window.id != windowID { return false }
            if let expectedPID, window.pid != expectedPID { return false }
            if let app, (window.info["app"] as? String)?.localizedCaseInsensitiveContains(app) != true { return false }
            if let title, (window.info["title"] as? String)?.localizedCaseInsensitiveContains(title) != true { return false }
            return true
        }
        guard let window = matches.first else { throw Failure.windowNotFound }
        guard matches.count == 1 else {
            throw Failure.invalidArguments("Multiple windows match. Supply a specific window_id.")
        }
        if let expectedSize, expectedSize != window.bounds.size { throw ScreenAndInput.Err.windowChanged }
        return try perform(action, in: window, windows: windows, offset: offset, isEnabled: isEnabled)
    }

    private func perform(
        _ action: Action, in window: Window, windows: [Window], offset: CGPoint?, isEnabled: () -> Bool
    ) throws -> [String: Any] {
        if case .inspect(let pageOnly, let expected) = action {
            guard isEnabled() else { throw Failure.stopped }
            let hit = try Self.hitTest(at: CGPoint(x: window.bounds.midX, y: window.bounds.midY),
                                       in: window, windows: windows)
            let info = try Self.inspect(hit, in: window, pageOnly: pageOnly, expected: expected, isEnabled: isEnabled)
            if info["matches_page"] as? Bool != false {
                didRead(id: window.id, pid: window.pid, size: window.bounds.size)
            }
            return info
        }
        let storedOffset: CGPoint?
        if case .window(let id, let pid, let previous) = snapshot(), id == window.id, pid == window.pid {
            storedOffset = previous
        } else {
            storedOffset = nil
        }
        let center = CGPoint(x: window.bounds.width / 2, y: window.bounds.height / 2)
        let operationOffset: CGPoint
        if case .press(_, let title, let link?) = action {
            guard isEnabled() else { throw Failure.stopped }
            let hit = try Self.hitTest(at: CGPoint(x: window.bounds.midX, y: window.bounds.midY),
                                       in: window, windows: windows)
            operationOffset = try Self.linkOffset(link, title: title, in: hit, window: window)
        } else if case .move = action {
            operationOffset = offset ?? center
        } else {
            operationOffset = offset ?? storedOffset ?? center
        }
        guard let point = window.point(at: operationOffset) else {
            throw Failure.invalidArguments("The offsets must be inside the target window.")
        }

        var result = Self.locationInfo(window: window, offset: operationOffset, point: point)
        guard isEnabled() else { throw Failure.stopped }
        let activity: Activity
        switch action {
        case .inspect:
            throw Failure.invalidArguments("Inspection cannot perform pointer input.")
        case .move:
            activity = .move
            result["cursor_x"] = point.x
            result["cursor_y"] = point.y
        case .press(let expectedRole, let expectedTitle, let link):
            let hit = try Self.hitTest(at: point, in: window, windows: windows)
            let role = try Self.press(hit, expectedRole: expectedRole, expectedTitle: expectedTitle,
                                      link: link) {
                try Self.revalidate(hit, in: window, isEnabled: isEnabled)
            }
            result["click_x"] = point.x
            result["click_y"] = point.y
            result["action"] = kAXPressAction
            result["role"] = role
            activity = .press
        case .scroll(let axis, let fraction):
            let hit = try Self.hitTest(at: point, in: window, windows: windows)
            let (previous, requested) = try Self.scroll(hit, axis: axis, fraction: fraction) {
                try Self.revalidate(hit, in: window, isEnabled: isEnabled)
            }
            result["action"] = "AXSetScrollValue"
            result["axis"] = axis.rawValue
            result["fraction"] = fraction
            result["previous_value"] = previous
            result["requested_value"] = requested
            if previous == requested { activity = .limit }
            else if axis == .vertical { activity = requested > previous ? .down : .up }
            else { activity = requested > previous ? .right : .left }
        case .setText(let text, let expectedValue):
            let hit = try Self.hitTest(at: point, in: window, windows: windows)
            result["role"] = try Self.setText(text, expectedValue: expectedValue, in: hit, isEnabled: isEnabled) {
                try Self.revalidate(hit, in: window, isEnabled: isEnabled)
            }
            result["action"] = "AXSetValue"
            activity = .edit
        }
        let next = Position.window(id: window.id, pid: window.pid, offset: operationOffset)
        publish(next, activity: activity)
        result["ok"] = true
        return result
    }

    private static func windows() -> [Window] {
        ScreenAndInput.listWindows().compactMap(Window.init)
    }

    private static func locationInfo(window: Window, offset: CGPoint, point: CGPoint) -> [String: Any] {
        var result: [String: Any] = [
            "pointer": "agent",
            "window_id": Int(window.id),
            "pid": Int(window.pid),
            "offset_x": offset.x,
            "offset_y": offset.y,
            "x": point.x,
            "y": point.y,
            "space": "screen_points"
        ]
        for key in ["app", "title", "bounds"] {
            result[key] = window.info[key]
        }
        return result
    }

    private typealias Hit = (element: AXUIElement, window: AXUIElement)

    private static func revalidate(_ hit: Hit, in window: Window, isEnabled: () -> Bool) throws {
        guard isEnabled() else { throw Failure.stopped }
        guard let owner = elementAttribute(hit.element, kAXWindowAttribute), CFEqual(owner, hit.window),
              let bounds = try frame(of: owner), window.matches(bounds),
              WindowBinding.isCurrent(window.surface, among: windows().map(\.surface)) else {
            throw Failure.actionUnavailable("The window changed or became ambiguous. Refresh its contents.")
        }
        guard isEnabled() else { throw Failure.stopped }
    }

    private static func hitTest(at point: CGPoint, in window: Window, windows: [Window]) throws -> Hit {
        guard AXIsProcessTrusted() else { throw Failure.accessibilityRequired }
        guard window.pid != getpid() else {
            throw Failure.actionUnavailable("The agent cannot operate its own host controls.")
        }
        // Public Accessibility APIs identify the owning AX window by its frame. Reject coincident
        // windows belonging to the same process because a frame would not identify just one.
        guard WindowBinding.isCurrent(window.surface, among: windows.map(\.surface)) else {
            throw Failure.actionUnavailable("Multiple windows in this app have the same bounds.")
        }

        let application = timed(AXUIElementCreateApplication(window.pid))
        var hit: AXUIElement?
        var status = AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &hit)
        if status == .noValue || status == .notImplemented {
            // Some embedded web views create their Accessibility tree only after it is read.
            // Allow the content process to publish it. Only retry the observation,
            // never an action, and validate the owner again before dispatch.
            prepareAccessibility(at: point, in: window, application: application)
            for delay: useconds_t in [0, 20_000, 40_000, 60_000] {
                if delay > 0 { usleep(delay) }
                status = AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &hit)
                if status != .noValue && status != .notImplemented { break }
            }
        }
        guard status == .success, let hit else {
            if status == .noValue || status == .notImplemented {
                throw Failure.actionUnavailable("The target app exposes no Accessibility element at this point.")
            }
            throw Failure.actionFailed(status)
        }

        _ = timed(hit)
        var owner: pid_t = 0
        guard AXUIElementGetPid(hit, &owner) == .success, owner == window.pid,
              let owningWindow = elementAttribute(hit, kAXWindowAttribute),
              let frame = try frame(of: owningWindow), window.matches(frame)
        else {
            throw Failure.actionUnavailable("The Accessibility hit does not belong to the requested window.")
        }

        return (hit, owningWindow)
    }

    private static func prepareAccessibility(at point: CGPoint, in window: Window, application: AXUIElement) {
        guard let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement],
              windows.count <= 24 else { return }
        var target: AXUIElement?
        for candidate in windows {
            guard let rect = try? frame(of: candidate) else { return }
            if window.matches(rect, tolerance: 4) {
                guard target == nil else { return }
                target = candidate
            }
        }
        guard let root = target else { return }

        var pending = [root]
        var index = 0
        while index < pending.count {
            let element = pending[index]
            index += 1
            let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            if attribute(element, kAXRoleAttribute) as? String == "AXWebArea" { return }
            for child in children.prefix(24) where pending.count < 24 {
                if let frame = try? frame(of: child), !frame.contains(point) { continue }
                if !pending.contains(where: { CFEqual($0, child) }) { pending.append(child) }
            }
        }
    }

    private static func firstMatch<Result>(
        in hit: Hit, where find: (AXUIElement) throws -> Result?
    ) rethrows -> Result? {
        var element = hit.element
        for _ in 0..<20 {
            if CFEqual(element, hit.window) { break }
            if let result = try find(element) { return result }
            guard let parent = elementAttribute(element, kAXParentAttribute),
                  let owner = elementAttribute(parent, kAXWindowAttribute),
                  CFEqual(owner, hit.window), !CFEqual(parent, element)
            else { break }
            element = parent
        }
        return nil
    }

    // Resolve an explicitly requested same-site link, including an icon whose
    // label is absent from OCR. Never follow a URL supplied by page text.
    private static func linkOffset(_ link: URL, title: String?, in hit: Hit, window: Window) throws -> CGPoint {
        guard let area = firstMatch(in: hit, where: {
            attribute($0, kAXRoleAttribute) as? String == "AXWebArea" ? $0 : nil
        }), let page = attribute(area, kAXURLAttribute) as? URL,
              page.scheme == "https", page.host == link.host, page.port == link.port,
              let links = attribute(area, "AXLinkUIElements") as? [AXUIElement], links.count <= 512
        else { throw Failure.actionUnavailable("The active web area or same-site links could not be verified.") }
        var match: CGPoint?
        for element in links where attribute(element, kAXURLAttribute) as? URL == link {
            if let title, attribute(element, kAXTitleAttribute) as? String != title,
               attribute(element, kAXDescriptionAttribute) as? String != title { continue }
            guard let rect = try frame(of: element), !rect.isEmpty else { continue }
            let point = CGPoint(x: rect.midX, y: rect.midY)
            guard window.bounds.contains(point) else { continue }
            guard match == nil else { throw Failure.actionUnavailable("Multiple visible links match.") }
            match = CGPoint(x: point.x - window.bounds.minX, y: point.y - window.bounds.minY)
        }
        guard let match else { throw Failure.actionUnavailable("No matching visible link in the web area.") }
        return match
    }

    private static func press(
        _ hit: Hit, expectedRole: String?, expectedTitle: String?, link: URL?, beforeWrite: () throws -> Void
    ) throws -> String {
        let pressed: String? = try firstMatch(in: hit) { element in
            var actions: CFArray?
            let actionStatus = AXUIElementCopyActionNames(element, &actions)
            if actionStatus == .cannotComplete || actionStatus == .invalidUIElement {
                throw Failure.actionFailed(actionStatus)
            }
            guard actionStatus == .success, let names = actions as? [String], names.contains(kAXPressAction)
            else { return nil }

            let namesToRead = expectedTitle == nil
                ? [kAXEnabledAttribute, kAXRoleAttribute]
                : [kAXEnabledAttribute, kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute]
            let values = try attributes(element, namesToRead)
            if values[kAXEnabledAttribute] as? Bool == false {
                throw Failure.actionUnavailable("The control at the target point is disabled.")
            }
            let role = values[kAXRoleAttribute] as? String ?? "AXUnknown"
            guard expectedRole == nil || expectedRole == role else {
                throw Failure.actionUnavailable("The control at the target point no longer matches expected_role.")
            }
            if let expectedTitle,
               values[kAXTitleAttribute] as? String != expectedTitle,
               values[kAXDescriptionAttribute] as? String != expectedTitle {
                throw Failure.actionUnavailable("The control at the target point no longer matches expected_title.")
            }
            if let link, attribute(element, kAXURLAttribute) as? URL != link {
                throw Failure.actionUnavailable("The link destination changed before the press.")
            }
            try beforeWrite()
            let status = AXUIElementPerformAction(element, kAXPressAction as CFString)
            guard status == .success else { throw Failure.actionFailed(status) }
            return role
        }
        guard let pressed else {
            throw Failure.actionUnavailable("The control at the target point does not expose AXPress.")
        }
        return pressed
    }

    private static func scroll(
        _ hit: Hit, axis: ScrollAxis, fraction: Double, beforeWrite: () throws -> Void
    ) throws -> (Double, Double) {
        guard let scrollbar = firstMatch(in: hit, where: { elementAttribute($0, axis.attribute) }) else {
            throw Failure.actionUnavailable("The control at the target point has no accessible \(axis.rawValue) scroll bar.")
        }
        let values = try attributes(scrollbar, [kAXRoleAttribute, kAXValueAttribute, kAXMinValueAttribute, kAXMaxValueAttribute])
        var canSet = DarwinBoolean(false)
        let status = AXUIElementIsAttributeSettable(scrollbar, kAXValueAttribute as CFString, &canSet)
        guard status == .success, canSet.boolValue,
              values[kAXRoleAttribute] as? String == kAXScrollBarRole,
              let value = values[kAXValueAttribute] as? Double, value.isFinite
        else {
            throw Failure.actionUnavailable("The accessible scroll bar does not expose a writable numeric position.")
        }
        let lower = values[kAXMinValueAttribute] as? Double ?? 0
        var upper = values[kAXMaxValueAttribute] as? Double ?? 1
        // WebKit sometimes reports two zero limits for its normalized scrollbar.
        let webRange = lower == 0 && upper == 0 && (0...1).contains(value) &&
            firstMatch(in: hit, where: { attribute($0, kAXRoleAttribute) as? String == "AXWebArea" ? true : nil }) == true
        if webRange { upper = 1 }
        let span = upper - lower
        guard span.isFinite, span > 0, value >= lower, value <= upper else {
            throw Failure.actionUnavailable("The accessible scroll bar does not expose a usable range.")
        }
        let next = min(upper, max(lower, value - fraction * span))
        if next != value {
            try beforeWrite()
            let status = AXUIElementSetAttributeValue(scrollbar, kAXValueAttribute as CFString, NSNumber(value: next))
            guard status == .success else { throw Failure.actionFailed(status) }
            if webRange {
                // The browser rounds to whole pixels and updates asynchronously. Never retry the write.
                for attempt in 0...4 {
                    if let actual = attribute(scrollbar, kAXValueAttribute) as? Double,
                       actual != value, abs(actual - next) < abs(value - next) { return (value, next) }
                    if attempt < 4 { usleep(25_000) }
                }
                throw Failure.actionUnavailable("Web scroll was not confirmed. Inspect the page before retrying.")
            }
        }
        return (value, next)
    }

    private static func setText(_ text: String, expectedValue: String?, in hit: Hit, isEnabled: () -> Bool,
                                beforeWrite: () throws -> Void) throws -> String {
        let field: String? = try firstMatch(in: hit) { element in
            let values = try attributes(element, [kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute])
            guard let role = values[kAXRoleAttribute] as? String,
                  role == kAXTextFieldRole || role == kAXTextAreaRole
            else { return nil }
            if values[kAXSubroleAttribute] as? String == kAXSecureTextFieldSubrole {
                throw Failure.actionUnavailable("The target is a secure text field.")
            }
            if values[kAXEnabledAttribute] as? Bool == false {
                throw Failure.actionUnavailable("The target text field is disabled.")
            }
            var writable = DarwinBoolean(false)
            let check = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &writable)
            guard check == .success, writable.boolValue else {
                throw Failure.actionUnavailable("The target text field does not expose a writable Accessibility value.")
            }
            try beforeWrite()
            if let expectedValue, attribute(element, kAXValueAttribute) as? String != expectedValue {
                throw Failure.actionUnavailable("The field no longer matches expected_value. No text was entered.")
            }
            guard isEnabled() else { throw Failure.stopped }
            let status = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString)
            guard status == .success else { throw Failure.actionFailed(status) }
            guard attribute(element, kAXValueAttribute) as? String == text else {
                throw Failure.actionUnavailable("The app accepted the edit, but the Accessibility value could not confirm the new text.")
            }
            return role
        }
        guard let field else { throw Failure.actionUnavailable("The target point has no accessible text field.") }
        return field
    }

    private static func attributes(_ element: AXUIElement, _ names: [String]) throws -> [String: Any] {
        var rawValues: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &rawValues)
        if status == .notImplemented {
            var values: [String: Any] = [:]
            for name in names { values[name] = attribute(element, name) }
            return values
        }
        guard status == .success else { throw Failure.actionFailed(status) }
        guard let values = rawValues as? [Any], values.count == names.count else {
            throw Failure.actionUnavailable("The app returned incomplete Accessibility attributes.")
        }
        return Dictionary(uniqueKeysWithValues: zip(names, values))
    }

    /// Three-state Accessibility attribute read so callers never fold
    /// "not offered by this app" and "failed/timed out" into a boolean.
    enum AXRead<T> {
        case value(T)
        case notOffered
        case failed(AXError)
    }

    /// Structured, content-free reason codes explaining why an AX scan was
    /// incomplete or stopped early.
    enum ScanReason: String, Sendable {
        case timeBudget = "time_budget"
        case nodeBudget = "node_budget"
        case controlCap = "control_cap"
        case axReadFailed = "ax_read_failed"
        case notInView = "not_in_view"
        case exposureChanged = "exposure_changed"
    }

    static func readAttribute(_ element: AXUIElement, _ name: String) -> AXRead<CFTypeRef> {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        switch status {
        case .success:
            if let value { return .value(value) }
            return .notOffered
        case .attributeUnsupported, .noValue:
            return .notOffered
        default:
            return .failed(status)
        }
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        if case .value(let value) = readAttribute(element, name) { return value }
        return nil
    }

    private static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return timed(value as! AXUIElement)
    }

    private static func frame(of window: AXUIElement) throws -> CGRect? {
        let values = try attributes(timed(window), [kAXPositionAttribute, kAXSizeAttribute])
        return frame(from: values)
    }

    private static func frame(from values: [String: Any]) -> CGRect? {
        guard let positionValue = values[kAXPositionAttribute] as CFTypeRef?,
              let sizeValue = values[kAXSizeAttribute] as CFTypeRef?,
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: position, size: size)
    }

    private static func timed(_ element: AXUIElement) -> AXUIElement {
        AXUIElementSetMessagingTimeout(element, 0.5)
        return element
    }
}

// Keep AX elements inside the host. Clients get a bounded snapshot, never
// handles they can use after a page or an application has changed.
private extension AgentPointer {
    static func publicLocation(_ url: URL?) -> String? {
        guard let url, url.scheme == "https" || url.scheme == "http", url.host != nil,
              url.user == nil, url.password == nil,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.query = nil
        parts.fragment = nil
        return parts.string
    }

    static func matchesPage(_ url: URL?, _ expected: URL) -> Bool {
        guard let url, url.user == nil, url.password == nil, url.scheme == "https",
              let page = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let goal = URLComponents(url: expected, resolvingAgainstBaseURL: false) else { return false }
        return page.host?.lowercased() == goal.host?.lowercased() && (page.port ?? 443) == (goal.port ?? 443) &&
            (page.percentEncodedPath.isEmpty ? "/" : page.percentEncodedPath) ==
            (goal.percentEncodedPath.isEmpty ? "/" : goal.percentEncodedPath) &&
            page.percentEncodedQuery == goal.percentEncodedQuery && page.percentEncodedFragment == goal.percentEncodedFragment
    }

    private static func inspect(_ hit: Hit, in window: Window, pageOnly: Bool, expected: URL?,
                                isEnabled: () -> Bool) throws -> [String: Any] {
        let web = firstMatch(in: hit, where: {
            attribute($0, kAXRoleAttribute) as? String == "AXWebArea" ? $0 : nil
        })
        let page = web.flatMap { attribute($0, kAXURLAttribute) as? URL }
        var result: [String: Any] = ["ok": true, "window_id": Int(window.id), "pid": Int(window.pid)]
        if let expected {
            result["matches_page"] = matchesPage(page, expected)
            guard result["matches_page"] as? Bool == true else { return result }
        }
        result["page"] = publicLocation(page)
        if pageOnly {
            try revalidate(hit, in: window, isEnabled: isEnabled)
            guard web.flatMap({ attribute($0, kAXURLAttribute) as? URL }) == page else {
                throw Failure.actionUnavailable("The page changed during inspection.")
            }
            return result
        }
        let snapshot = try visibleControls(root:hit.window,bounds:window.bounds,labelsOnly:false,windowID:window.id,isEnabled:isEnabled)
        try revalidate(hit, in: window, isEnabled: isEnabled)
        guard web.flatMap({ attribute($0, kAXURLAttribute) as? URL }) == page else {
            throw Failure.actionUnavailable("Window or page changed during inspection.")
        }
        result["controls"] = snapshot.controls
        result["partial"] = snapshot.partial
        if snapshot.partial && !snapshot.reasons.isEmpty {
            result["partial_reasons"] = snapshot.reasons.map(\.rawValue)
        }
        return result
    }

    private static func accessibleLabel(for element: AXUIElement, values: [String: Any], isField: Bool) -> String {
        if let subrole = values[kAXSubroleAttribute] as? String {
            switch subrole {
            case kAXCloseButtonSubrole: return "Close Window"
            case kAXMinimizeButtonSubrole: return "Minimize Window"
            case kAXFullScreenButtonSubrole, "AXZoomButton": return "Full Screen"
            default: break
            }
        }
        for key in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let text = values[key] as? String {
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { return clean }
            }
        }
        // For non-secure text fields, read only the placeholder/label, never kAXValueAttribute.
        if isField {
            if let placeholder = values[kAXPlaceholderValueAttribute] as? String {
                let clean = placeholder.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { return clean }
            }
            if values[kAXSubroleAttribute] as? String == kAXSearchFieldSubrole ||
               values[kAXRoleAttribute] as? String == "AXSearchField" {
                return "Search"
            }
        }
        // Checkboxes and pop-ups in settings panes often store their name in a linked AXTitleUIElement.
        if let labelRef = values[kAXTitleUIElementAttribute] as CFTypeRef?,
           CFGetTypeID(labelRef) == AXUIElementGetTypeID() {
            let labelElement = timed(labelRef as! AXUIElement)
            let keys = attribute(labelElement,kAXRoleAttribute) as? String == kAXStaticTextRole
                ? [kAXValueAttribute,kAXTitleAttribute] : [kAXTitleAttribute]
            for key in keys {
                if case .value(let raw) = readAttribute(labelElement, key),
                   let text = raw as? String {
                    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty { return clean }
                }
            }
        }
        // Icon-only toolbar buttons often expose a tooltip via AXHelp.
        // Skip macOS's generic green-button zoom tooltip so it never masquerades as a close/zoom label.
        if let help = values[kAXHelpAttribute] as? String {
            let clean = help.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty, !clean.lowercased().hasPrefix("this button also has an action") {
                return clean
            }
        }
        return ""
    }

    static func visibleControls(root: AXUIElement, bounds: CGRect, labelsOnly: Bool, windowID: CGWindowID? = nil,
                                isEnabled: () -> Bool) throws -> (controls:[[String:Any]], partial:Bool, reasons:[ScanReason]) {
        let started = ContinuousClock.now
        var names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                     kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXChildrenAttribute]
        if labelsOnly {
            names.append(contentsOf: [kAXHelpAttribute, kAXPlaceholderValueAttribute, kAXTitleUIElementAttribute, "AXFilename"])
        } else {
            names.append(kAXURLAttribute)
        }
        var roles: Set<String> = ["AXButton", "AXLink", "AXRadioButton", "AXCheckBox", "AXPopUpButton",
                                  "AXMenuButton", "AXTextField", "AXSearchField", "AXTextArea", "AXComboBox", "AXSlider",
                                  "AXHeading", "AXDisclosureTriangle", "AXTab", "AXSwitch"]
        if labelsOnly {
            roles.insert("AXMenuItem")
            roles.insert("AXCell")
        }
        var pid:pid_t = 0
        guard AXUIElementGetPid(root,&pid) == .success,
              let view = exposure(pid:pid,bounds:bounds,id:windowID), !view.regions.isEmpty else {
            return ([],true,[.notInView])
        }
        let rootRole = (attribute(root, kAXRoleAttribute) as? String) ?? ""
        let rootSubrole = (attribute(root, kAXSubroleAttribute) as? String) ?? ""
        let rootIsModal = (rootRole == kAXSheetRole || rootRole == "AXDialog"
            || rootSubrole == "AXDialog" || rootSubrole == "AXSystemDialog"
            || (attribute(root, "AXModal") as? Bool) == true)
        var pending: [(AXUIElement, CGRect, String, String)] = [(root, bounds, rootIsModal ? "dialog" : "window", rootIsModal ? "sheet" : "window")]
        var controls: [[String: Any]] = []
        var controlBounds = [CGRect]()
        var index = 0
        var reasons = Set<ScanReason>()
        let maxControls = labelsOnly ? 96 : 64
        let maxNodes = labelsOnly ? 512 : 384
        let budget = Duration.milliseconds(labelsOnly ? 180 : 400)
        while index < pending.count && controls.count < maxControls && started.duration(to: .now) < budget {
            guard isEnabled() else { throw Failure.stopped }
            let (element, viewport, container, surfaceOwner) = pending[index]
            index += 1
            AXUIElementSetMessagingTimeout(element,labelsOnly ? 0.08 : 0.5)
            guard let values = try? attributes(element, names),
                  let role = values[kAXRoleAttribute] as? String else { reasons.insert(.axReadFailed); continue }
            if values[kAXSubroleAttribute] as? String == kAXSecureTextFieldSubrole { continue }
            let rect = frame(from: values)
            let visible = rect?.intersection(viewport)
            let field = role == kAXTextFieldRole || role == kAXTextAreaRole || role == "AXSearchField"
            if labelsOnly && role == kAXTextAreaRole { continue }
            if labelsOnly && role == kAXCellRole {
                let children = values[kAXChildrenAttribute] as? [AXUIElement] ?? []
                guard children.count <= 6, children.allSatisfy({
                    [kAXImageRole,kAXStaticTextRole,kAXDisclosureTriangleRole].contains(attribute($0,kAXRoleAttribute) as? String ?? "")
                }) else { continue }
            }
            let exposedRect: CGRect? = {
                guard let visible, !visible.isEmpty, let rect, viewport.contains(rect) else { return nil }
                if view.contains(rect) { return rect }
                // For wide list/table rows (e.g. Screen Sharing / Finder / Mail AXCells), a floating
                // HUD on the far right should not hide a row whose label on the left is 100% uncovered.
                // Pick the leftmost exposed clickable region so clicks always land on visible pixels.
                guard labelsOnly && role == kAXCellRole else { return nil }
                let pieces = view.regions
                    .map { $0.intersection(visible) }
                    .filter { !$0.isEmpty && $0.width >= 24 && $0.height >= 12 }
                return pieces.min { a, b in
                    if abs(a.minX - b.minX) > 12 { return a.minX < b.minX }
                    return (a.width * a.height) > (b.width * b.height)
                }
            }()
            let isFilenameIconItem: Bool = {
                guard labelsOnly, (role == "AXGroup" || role == "AXImage") else { return false }
                let sub = (values[kAXSubroleAttribute] as? String) ?? ""
                let fn = ((values["AXFilename"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return !fn.isEmpty || sub == "AXIcon"
            }()
            if (roles.contains(role) || isFilenameIconItem), let visible, !visible.isEmpty, let rect, let clickRect = exposedRect {
                let rawFilename = ((values["AXFilename"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let title: String = {
                    if isFilenameIconItem && !rawFilename.isEmpty { return rawFilename }
                    return labelsOnly
                        ? accessibleLabel(for: element, values: values, isField: field || role == kAXComboBoxRole)
                        : ([values[kAXTitleAttribute], values[kAXDescriptionAttribute]]
                            .compactMap { $0 as? String }.first { !$0.isEmpty } ?? "")
                }()
                if labelsOnly {
                    let isEnabledVal = values[kAXEnabledAttribute] as? Bool ?? true
                    let isDisclosureRole = role == "AXMenuButton" || role == "AXPopUpButton" || role == "AXDisclosureTriangle"
                    var rawActions: CFArray?
                    let axActions: [String] = (AXUIElementCopyActionNames(element, &rawActions) == .success ? (rawActions as? [String]) : nil) ?? []
                    var capActions = [String]()
                    if axActions.contains(kAXPressAction) { capActions.append("press") }
                    if axActions.contains(kAXShowMenuAction) { capActions.append("show_menu") }
                    let effectiveTitle: String = {
                        if !title.isEmpty { return title }
                        // Preserve unlabeled disclosure/menu controls when AX role + actions establish function.
                        if isDisclosureRole && (!capActions.isEmpty) {
                            let roleDesc = (attribute(element, kAXRoleDescriptionAttribute) as? String ?? "")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            return roleDesc.isEmpty ? "Menu" : String(roleDesc.prefix(40))
                        }
                        return ""
                    }()
                    // Keep enabled controls, plus disabled dialog/sheet buttons (marked enabled=false) so
                    // the host & planner know a button (e.g. Print with No Printer Selected) is disabled!
                    let keepDisabledContext = !isEnabledVal && (surfaceOwner == "sheet" || container == "dialog" || container == "sheet") && role == "AXButton"
                    if !effectiveTitle.isEmpty, role != "AXHeading", (isEnabledVal || keepDisabledContext) {
                        let kind = isFilenameIconItem
                            ? "AXIcon"
                            : (values[kAXSubroleAttribute] as? String == "AXTabButton" ? "AXTab" : role)
                        let effContainer = (isFilenameIconItem && container == "window") ? "icon grid" : container
                        // For icon+label containers (e.g. Finder Icon View folders/files), aim at the
                        // upper-middle icon graphic rather than the caption margin so drags & clicks hit squarely.
                        let targetY: CGFloat = (isFilenameIconItem && clickRect.height >= 44 && clickRect.height <= 180)
                            ? (clickRect.minY + clickRect.height * 0.40)
                            : clickRect.midY
                        controlBounds.append(clickRect)
                        var entry: [String: Any] = [
                            "label": effectiveTitle,
                            "role": kind,
                            "container": effContainer,
                            "owner": surfaceOwner,
                            "x": Int(clickRect.midX.rounded()),
                            "y": Int(targetY.rounded()),
                            "enabled": isEnabledVal,
                            "ax_identity": AXIdentity(element)
                        ]
                        if !capActions.isEmpty { entry["actions"] = capActions }
                        // For non-text popup buttons (e.g. Save dialog's `Where:` dropdown), expose the
                        // currently selected option (never reads text fields/passwords!) so the LLM knows
                        // the current destination (e.g. `tmp` vs `Downloads`) without guessing!
                        if role == "AXPopUpButton",
                           let rawSel = attribute(element, kAXValueAttribute) as? String {
                            let cleanSel = rawSel.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !cleanSel.isEmpty && cleanSel.count <= 48 && cleanSel.caseInsensitiveCompare(effectiveTitle) != .orderedSame {
                                entry["selected_value"] = cleanSel
                            }
                        }
                        controls.append(entry)
                        if isFilenameIconItem { continue }
                    }
                } else {
                    var item: [String: Any] = [
                        "role": role, "label": String(title.prefix(160)),
                        "container": container,
                        "offset_x": visible.midX - bounds.minX, "offset_y": visible.midY - bounds.minY,
                        "enabled": values[kAXEnabledAttribute] as? Bool ?? true
                    ]
                    var actions: CFArray?
                    if AXUIElementCopyActionNames(element, &actions) == .success,
                       (actions as? [String])?.contains(kAXPressAction) == true { item["pressable"] = true }
                    if field {
                        var writable = DarwinBoolean(false)
                        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &writable) == .success,
                           writable.boolValue { item["editable"] = true }
                    }
                    if role == "AXLink" { item["link"] = publicLocation(values[kAXURLAttribute] as? URL) }
                    if role == "AXHeading", title.isEmpty, let value = attribute(element, kAXValueAttribute) as? String {
                        item["label"] = String(value.prefix(160))
                    }
                    controlBounds.append(rect)
                    controls.append(item)
                }
            }
            // Do not inspect text field contents or traverse offscreen scroll regions.
            guard !field, let children = values[kAXChildrenAttribute] as? [AXUIElement] else { continue }
            let clip = role == kAXScrollAreaRole ? (visible ?? viewport) : viewport
            guard !clip.isEmpty else { continue }
            let childOwner: String
            switch role {
            case kAXSheetRole, "AXDialog": childOwner = "sheet"
            case kAXMenuRole: childOwner = "menu"
            default: childOwner = surfaceOwner
            }
            let childContainer: String
            switch role {
            case kAXToolbarRole: childContainer = "toolbar"
            case "AXWebArea": childContainer = "web page"
            case kAXSheetRole, "AXDialog": childContainer = "dialog"
            case kAXTabGroupRole: childContainer = "tab group"
            case kAXOutlineRole:
                let onLeft = rect.map { $0.midX < bounds.minX + bounds.width * 0.42 } ?? false
                childContainer = onLeft ? "sidebar list" : "outline"
            case kAXTableRole: childContainer = "table"
            default: childContainer = container
            }
            for child in children {
                if pending.count >= maxNodes { reasons.insert(.nodeBudget); break }
                pending.append((child, clip, childContainer, childOwner))
            }
        }
        if index < pending.count {
            if controls.count >= maxControls { reasons.insert(.controlCap) }
            else if started.duration(to: .now) >= budget { reasons.insert(.timeBudget) }
        }
        guard let current = exposure(pid:pid,bounds:bounds,id:windowID),
              current.bounds == view.bounds, !current.regions.isEmpty else { return ([],true,[.notInView]) }
        // A moving panel changes exposed fragments, even far away from
        // every target. Keep only controls visible in BOTH observations.
        if view != current {
            reasons.insert(.exposureChanged)
            controls = zip(controls,controlBounds).compactMap { current.contains($1) ? $0 : nil }
        }
        let sortedReasons = reasons.sorted { $0.rawValue < $1.rawValue }
        return (controls, !sortedReasons.isEmpty || index < pending.count, sortedReasons)
    }
}

// Local-only selection of a single native sidebar row. This path never
// becomes an HTTP action or part of the remote model's control inventory.
extension AgentPointer {
    struct NativeRowReference: Equatable, @unchecked Sendable {
        let title: String
        fileprivate let owner: NSRunningApplication
        fileprivate let window, table, selected, target: AXIdentity
        fileprivate let windowTitle: Int?
        fileprivate let previous: String
        fileprivate let inventory: [Int]
        fileprivate var ordinal = false
        var count: Int { inventory.count }
        var oldLabel: String { previous }
    }
    private struct NativeRow {
        let reference: NativeRowReference
        let table, selected, target: AXUIElement
    }

    static func focusedLocalControls(pid: pid_t, includeTitle: Bool = false) throws ->
        (focus: AXIdentity, labels: [String], roles: [String:String], window: String, rows: [String:NativeRowReference], reasons:[ScanReason]) {
        let scan = try focusedControlScan(pid:pid,includeTitle:includeTitle)
        var names = (focus:scan.focus,labels:scan.labels.filter { scan.roles[$0] != kAXCellRole },
                     roles:scan.roles,window:scan.window)
        let rows = try localRows(pid:pid,focus:names.focus,excluding:names.labels)
        for label in rows.keys.sorted() {
            names.labels.append(label)
            names.roles[label] = kAXRowRole
        }
        // The cell and the row describe the same control. Never count
        // the same cell twice or publish a rejected cell as an action.
        names.labels += scan.labels.filter { scan.roles[$0] == kAXCellRole && rows[$0] == nil }
        return (names.focus,names.labels,names.roles,names.window,rows.mapValues(\.reference),scan.reasons)
    }

    // AppKit's AXRow often omits AXEnabled. Accept that only when the
    // containing table explicitly enables selection and AXEnabled is absent
    // from the row's advertised attributes. Never read a text field value.
    private static func rowLabel(_ row: AXUIElement, pid: pid_t, ordinal:Bool = false) -> String? {
        func label(_ node: AXUIElement, cell: Bool) -> String? {
            guard belongs(node,to:pid),
                  let values = try? attributes(node,[kAXRoleAttribute,kAXEnabledAttribute,kAXTitleAttribute,
                                                      kAXDescriptionAttribute,kAXChildrenAttribute]),
                  let role = values[kAXRoleAttribute] as? String else { return nil }
            if let enabled = values[kAXEnabledAttribute] as? Bool {
                guard enabled else { return nil }
            } else if role == kAXRowRole {
                var keys: CFArray?
                guard AXUIElementCopyAttributeNames(node,&keys) == .success, let fields = keys as? [String],
                      !fields.contains(kAXEnabledAttribute) else { return nil }
            }
            if role == kAXStaticTextRole {
                return attribute(node,kAXValueAttribute) as? String ?? values[kAXTitleAttribute] as? String
            }
            guard role == kAXRowRole || (cell && role == kAXCellRole) else { return nil }
            if let title = values[kAXTitleAttribute] as? String, !title.isEmpty { return title }
            let children = values[kAXChildrenAttribute] as? [AXUIElement] ?? []
            guard children.count <= 6 else { return nil }
            var names = Set<String>()
            for child in children {
                guard let kind = attribute(child,kAXRoleAttribute) as? String else { return nil }
                if [kAXImageRole,kAXDisclosureTriangleRole].contains(kind) { continue }
                guard kind == kAXStaticTextRole || (kind == kAXCellRole && role == kAXRowRole),
                      let name = label(child,cell:kind == kAXCellRole) else { return nil }
                names.insert(name)
            }
            if names.isEmpty { return values[kAXDescriptionAttribute] as? String }
            // A two-line recent document cell can contain a path. Only the
            // ordinal route may use that cell and only as a drift fingerprint.
            if ordinal && cell && names.count == 2 {
                return String(names.sorted().hashValue)
            }
            return names.count == 1 ? names.first : nil
        }
        guard let name = label(row,cell:false)?.trimmingCharacters(in:.whitespacesAndNewlines),
              !name.isEmpty, name.utf8.count <= 160, name.rangeOfCharacter(from:.controlCharacters) == nil else { return nil }
        return name
    }

    static func orderedRows(pid:pid_t) throws -> [String:NativeRowReference] {
        try localRows(pid:pid,focus:focusedIdentity(pid:pid),excluding:[],ordinal:true).mapValues(\.reference)
    }

    private static func localRows(pid: pid_t, focus: AXIdentity, excluding controls: [String],ordinal:Bool = false) throws -> [String:NativeRow] {
        guard let owner = NSRunningApplication(processIdentifier:pid), !owner.isTerminated else { return [:] }
        let app = timed(AXUIElementCreateApplication(pid))
        let root = try focusedWindow(in:app,pid:pid)
        guard AXIdentity(root) == focus,
              attribute(root,kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              attribute(root,kAXMinimizedAttribute) as? Bool == false,
              let bounds = try frame(of:root), let view = exposure(pid:pid,bounds:bounds), !view.regions.isEmpty else { return [:] }
        let windowTitle = (attribute(root,kAXTitleAttribute) as? String)?.hashValue
        let start = ContinuousClock.now
        var queue: [(AXUIElement,CGRect,AXUIElement?)] = [(root,bounds,nil)], i = 0
        var found = [NativeRow]()
        var lists = 0
        var names = controls.map { $0.trimmingCharacters(in:.whitespacesAndNewlines).lowercased() }
        while i < queue.count {
            try Task.checkCancellation()
            guard start.duration(to:.now) < .milliseconds(180) else { return [:] }
            let (node,clip,parent) = queue[i]
            i += 1
            AXUIElementSetMessagingTimeout(node,0.08)
            guard belongs(node,to:pid), let role = attribute(node,kAXRoleAttribute) as? String else { return [:] }
            if let parent, [kAXScrollAreaRole,kAXGroupRole,kAXSplitGroupRole,kAXTableRole,kAXOutlineRole].contains(role) {
                guard let actual = elementAttribute(node,kAXParentAttribute), CFEqual(parent,actual) else { continue }
            }
            if [kAXWindowRole,kAXScrollAreaRole,kAXGroupRole,kAXSplitGroupRole].contains(role) {
                guard node == root || role != kAXWindowRole else { continue }
                let viewport = role == kAXScrollAreaRole ? clip.intersection(try frame(of:node) ?? .zero) : clip
                guard !viewport.isEmpty, let children = attribute(node,kAXChildrenAttribute) as? [AXUIElement] else { continue }
                guard children.count + queue.count <= 160 else { return [:] }
                for child in children { queue.append((child,viewport,node)) }
                continue
            }
            // Do not fetch a full mailbox or a large document table just
            // to learn its size. Only small one-column lists qualify.
            if ordinal, [kAXTableRole,kAXOutlineRole].contains(role) {
                lists += 1
                guard lists == 1 else { return [:] }
            }
            var count = 0
            guard [kAXTableRole,kAXOutlineRole].contains(role),
                  AXUIElementGetAttributeValueCount(node,kAXRowsAttribute as CFString,&count) == .success,
                  (2...48).contains(count),
                  let values = try? attributes(node,[kAXEnabledAttribute,kAXWindowAttribute,kAXSelectedRowsAttribute,
                                                       kAXRowsAttribute,kAXColumnsAttribute]),
                  values[kAXEnabledAttribute] as? Bool == true,
                  axElement(values[kAXWindowAttribute]) == root,
                  let columns = values[kAXColumnsAttribute] as? [AXUIElement], columns.count == 1,
                  let selected = values[kAXSelectedRowsAttribute] as? [AXUIElement], selected.count == 1,
                  let rows = values[kAXRowsAttribute] as? [AXUIElement], rows.count == count
            else { continue }
            var writable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(node,kAXSelectedRowsAttribute as CFString,&writable) == .success,
                  writable.boolValue else { continue }
            var labels = [(AXUIElement,String,Bool)]()
            for row in rows {
                try Task.checkCancellation()
                guard start.duration(to:.now) < .milliseconds(180) else { return [:] }
                AXUIElementSetMessagingTimeout(row,0.08)
                guard let fields = try? attributes(row,[kAXRoleAttribute,kAXWindowAttribute,kAXParentAttribute,
                                                         kAXSelectedAttribute,kAXPositionAttribute,kAXSizeAttribute]),
                      fields[kAXRoleAttribute] as? String == kAXRowRole,
                      axElement(fields[kAXWindowAttribute]) == root, axElement(fields[kAXParentAttribute]) == node,
                      fields[kAXSelectedAttribute] as? Bool == CFEqual(row,selected[0]),
                      let rect = frame(from:fields), let title = rowLabel(row,pid:pid,ordinal:ordinal) else { break }
                if !ordinal { names.append(title.lowercased()) }
                labels.append((row,title,clip.contains(rect) && view.contains(rect)))
            }
            guard labels.count == rows.count, let old = labels.first(where:{ CFEqual($0.0,selected[0]) && $0.2 }) else { continue }
            let inventory = labels.map { $0.1.hashValue }
            if ordinal && !labels.allSatisfy({ $0.2 }) { return [:] }
            guard let previous = labels.firstIndex(where:{ CFEqual($0.0,old.0) }) else { continue }
            if ordinal { names = labels.indices.map { "row \($0+1)" } }
            for (index,item) in labels.enumerated() where item.2 && !CFEqual(item.0,old.0) {
                let (target,name,_) = item
                let ref = NativeRowReference(title:ordinal ? "Row \(index+1)" : name,owner:owner,window:focus,table:AXIdentity(node),
                    selected:AXIdentity(old.0),target:AXIdentity(target),windowTitle:windowTitle,
                    previous:ordinal ? "Row \(previous+1)" : old.1,inventory:inventory,ordinal:ordinal)
                found.append(NativeRow(reference:ref,table:node,selected:old.0,target:target))
            }
        }
        guard try focusedIdentity(pid:pid) == focus, !owner.isTerminated,
              (attribute(root,kAXTitleAttribute) as? String)?.hashValue == windowTitle else { throw Failure.windowNotFound }
        let counts = Dictionary(grouping:names,by:{ $0 })
        var result = [String:NativeRow]()
        for row in found where counts[row.reference.title.lowercased()]?.count == 1 &&
            counts[row.reference.previous.lowercased()]?.count == 1 { result[row.reference.title] = row }
        return result
    }

    static func selectNativeRow(pid: pid_t, expected: NativeRowReference,
                                isCurrent: () -> Bool) throws -> NativeRowReference {
        try selectRow(pid:pid,expected:expected,isCurrent:isCurrent) { owner in
            owner.isActive && NSWorkspace.shared.frontmostApplication == owner &&
                attribute(timed(AXUIElementCreateApplication(pid)),kAXFrontmostAttribute) as? Bool == true
        }
    }

#if ANEMLL_ROW_FIXTURE
    static func selectFixtureRow(in child: Process, expected: NativeRowReference,
                                 isCurrent: () -> Bool) throws -> NativeRowReference {
        guard child.executableURL == Bundle.main.executableURL, child.arguments == ["--fixture"] else { throw Failure.stopped }
        return try selectRow(pid:child.processIdentifier,expected:expected,isCurrent:isCurrent) {
            child.isRunning && $0.processIdentifier == child.processIdentifier
        }
    }
#endif

    private static func selectRow(pid: pid_t, expected: NativeRowReference, isCurrent: () -> Bool,
                                  foreground: (NSRunningApplication) -> Bool) throws -> NativeRowReference {
        let stale = Failure.actionUnavailable("The window or selection changed. Ask again.")
        let owner = expected.owner
        guard owner.processIdentifier == pid, !owner.isTerminated, foreground(owner) else { throw stale }
        let controls = try focusedControlNames(pid:pid)
        func unchanged(_ node:AXUIElement,_ name:String) -> Bool {
            guard let raw = rowLabel(node,pid:pid,ordinal:expected.ordinal) else { return false }
            if !expected.ordinal { return raw == name }
            guard let n = Int(name.dropFirst(4)), expected.inventory.indices.contains(n-1) else { return false }
            return expected.inventory[n-1] == raw.hashValue
        }
        guard controls.focus == expected.window,
              let fresh = try localRows(pid:pid,focus:controls.focus,excluding:controls.labels,ordinal:expected.ordinal)[expected.title],
              fresh.reference == expected, try focusedIdentity(pid:pid) == expected.window,
              attribute(fresh.table,kAXEnabledAttribute) as? Bool == true,
              unchanged(fresh.target,expected.title), unchanged(fresh.selected,expected.previous),
              let active = attribute(fresh.table,kAXSelectedRowsAttribute) as? [AXUIElement],
              active.count == 1, CFEqual(active[0],fresh.selected), foreground(owner) else { throw stale }
        guard isCurrent(), !Task.isCancelled else { throw Failure.stopped }
        let status = AXUIElementSetAttributeValue(fresh.table,kAXSelectedRowsAttribute as CFString,[fresh.target] as CFArray)
        guard status == .success else { throw Failure.actionFailed(status) }
        let after = expected.ordinal ? try? orderedRows(pid:pid) : try? focusedLocalControls(pid:pid).rows
        guard let inverse = after?[expected.previous], inverse.owner == owner, inverse.window == expected.window,
              inverse.table == expected.table, inverse.selected == expected.target, inverse.target == expected.selected,
              inverse.previous == expected.title, inverse.inventory == expected.inventory, foreground(owner) else {
            throw Failure.actionUnavailable("Sent one row selection. Check the window, as the result is unverified.")
        }
        return inverse
    }

    /// Freshly locates one visible, exposed, enabled native control (button,
    /// checkbox, switch, tab, or row/cell) inside the focused window and invokes
    /// AXPress (or AXConfirm / double-click activation for a row/cell).
    static func pressNativeControl(pid: pid_t, expectedFocus: AXIdentity, label: String,
                                   role expectedRole: String? = nil, activate: Bool = true, inspectOnly: Bool = false,
                                   preferShowMenu: Bool = false,
                                   isCurrent: () -> Bool = { !Task.isCancelled }) throws -> (verb: String, point: CGPoint?) {
        let stale = Failure.actionUnavailable("The window changed. Nothing clicked.")
        guard AXIsProcessTrusted() else { throw Failure.accessibilityRequired }
        guard let owner = NSRunningApplication(processIdentifier: pid), !owner.isTerminated,
              owner.isActive, NSWorkspace.shared.frontmostApplication == owner else { throw stale }
        let app = timed(AXUIElementCreateApplication(pid))
        guard attribute(app, kAXFrontmostAttribute) as? Bool == true else { throw stale }
        let root = try focusedWindow(in: app, pid: pid)
        guard AXIdentity(root) == expectedFocus else { throw stale }
        guard let bounds = try frame(of: root), !bounds.isEmpty,
              let view = exposure(pid: pid, bounds: bounds), !view.regions.isEmpty else {
            throw Failure.actionUnavailable("The target window is not visible on screen.")
        }

        let targetNorm = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !targetNorm.isEmpty else { throw Failure.actionUnavailable("No control label specified.") }

        let actionableRoles: Set<String> = [
            "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
            "AXSwitch", "AXDisclosureTriangle", "AXTab", "AXLink", "AXRow", "AXCell",
            "AXTextField", "AXSearchField", "AXComboBox"
        ]
        let attrNames = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                         kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXChildrenAttribute,
                         kAXHelpAttribute, kAXPlaceholderValueAttribute, kAXTitleUIElementAttribute]
        let started = ContinuousClock.now
        var pending: [(AXUIElement, CGRect)] = [(root, bounds)]
        var index = 0
        struct Match {
            let element: AXUIElement
            let role: String
            let visible: CGRect
        }
        var matches = [Match]()

        while index < pending.count && index < 512 && started.duration(to: .now) < .milliseconds(220) {
            guard isCurrent(), !Task.isCancelled else { throw Failure.stopped }
            let (element, viewport) = pending[index]
            index += 1
            AXUIElementSetMessagingTimeout(element, 0.08)
            guard let values = try? attributes(element, attrNames),
                  let role = values[kAXRoleAttribute] as? String else { continue }
            if values[kAXSubroleAttribute] as? String == kAXSecureTextFieldSubrole { continue }
            if role == kAXTextAreaRole { continue }
            let rect = frame(from: values)
            let visible = rect?.intersection(viewport)
            if actionableRoles.contains(role), let rect, let visible, !visible.isEmpty,
               viewport.contains(rect), view.contains(rect) {
                let kind = values[kAXSubroleAttribute] as? String == "AXTabButton" ? "AXTab" : role
                let roleMatches = expectedRole == nil || expectedRole == kind ||
                    (expectedRole == kAXRowRole && kind == kAXCellRole) ||
                    (expectedRole == kAXCellRole && kind == kAXRowRole)
                let enabled = values[kAXEnabledAttribute] as? Bool ?? true
                if roleMatches && enabled {
                    let isFieldRole = role == kAXTextFieldRole || role == kAXComboBoxRole || role == "AXSearchField"
                    let text: String
                    if role == kAXRowRole {
                        text = rowLabel(element, pid: pid) ?? accessibleLabel(for: element, values: values, isField: false)
                    } else {
                        text = accessibleLabel(for: element, values: values, isField: isFieldRole)
                    }
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetNorm {
                        matches.append(Match(element: element, role: kind, visible: visible))
                    }
                }
            }
            guard role != kAXTextFieldRole, let children = values[kAXChildrenAttribute] as? [AXUIElement] else { continue }
            let clip = role == kAXScrollAreaRole ? (visible ?? viewport) : viewport
            guard !clip.isEmpty else { continue }
            for child in children {
                if pending.count >= 512 { break }
                pending.append((child, clip))
            }
        }

        // Deduplicate row+cell pairs covering the same visual control (prefer AXRow).
        if matches.count == 2,
           let row = matches.first(where: { $0.role == kAXRowRole }),
           let cell = matches.first(where: { $0.role == kAXCellRole }),
           !row.visible.intersection(cell.visible).isEmpty {
            matches = [row]
        }
        guard !matches.isEmpty else {
            if index < pending.count {
                throw Failure.actionUnavailable("The window scan timed out before finding “\(label)”. Nothing clicked.")
            }
            throw Failure.actionUnavailable("Couldn’t find visible control “\(label)” in the active window.")
        }
        guard matches.count == 1, let hit = matches.first else {
            throw Failure.actionUnavailable("Multiple visible controls match “\(label)”. Nothing clicked.")
        }

        guard isCurrent(), !Task.isCancelled,
              owner.isActive, NSWorkspace.shared.frontmostApplication == owner,
              try focusedIdentity(pid: pid) == expectedFocus else { throw stale }

        guard try frame(of:hit.element) == hit.visible,
              exposure(pid:pid,bounds:bounds)?.contains(hit.visible) == true else { throw stale }
        let center = CGPoint(x: hit.visible.midX, y: hit.visible.midY)
        if inspectOnly { return ("Located", center) }
        var rawActions: CFArray?
        let actionNames = (AXUIElementCopyActionNames(hit.element, &rawActions) == .success ? (rawActions as? [String]) : nil) ?? []

        if hit.role == kAXRowRole || hit.role == kAXCellRole {
            // An AX timeout does not prove the dispatch failed. Never
            // retry it with a second action or a physical mouse event.
            let action = activate && actionNames.contains(kAXConfirmAction) ? kAXConfirmAction : kAXPressAction
            if actionNames.contains(action) {
                let result = AXUIElementPerformAction(hit.element, action as CFString)
                guard result == .success else { throw Failure.actionFailed(result) }
                return (activate ? "Activated" : "Selected", center)
            }
            if activate { throw Failure.actionUnavailable("This row has no verified Accessibility action.") }
            throw Failure.actionUnavailable("Couldn’t select “\(label)”.")
        }

        if hit.role == kAXTextFieldRole || hit.role == kAXComboBoxRole || hit.role == "AXSearchField" {
            let status = AXUIElementSetAttributeValue(hit.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            if status == .success { return ("Focused", center) }
            if actionNames.contains(kAXPressAction),
               AXUIElementPerformAction(hit.element, kAXPressAction as CFString) == .success {
                return ("Focused", center)
            }
            throw Failure.actionUnavailable("Couldn’t focus field “\(label)” via Accessibility.")
        }

        if (preferShowMenu || !actionNames.contains(kAXPressAction)) && actionNames.contains(kAXShowMenuAction) {
            let status = AXUIElementPerformAction(hit.element, kAXShowMenuAction as CFString)
            guard status == .success else { throw Failure.actionFailed(status) }
            return ("Opened menu", center)
        }
        guard actionNames.contains(kAXPressAction) else {
            throw Failure.actionUnavailable("Control “\(label)” cannot be pressed via Accessibility.")
        }
        let status = AXUIElementPerformAction(hit.element, kAXPressAction as CFString)
        guard status == .success else { throw Failure.actionFailed(status) }
        return ("Clicked", center)
    }

    /// Returns true if the frontmost window of `pid` reports AXFullScreen == true.
    static func isFrontWindowFullScreen(pid: pid_t) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let app = timed(AXUIElementCreateApplication(pid))
        guard let root = try? focusedWindow(in: app, pid: pid) else { return false }
        return attribute(root, "AXFullScreen") as? Bool == true
    }

    /// Detects whether the focused or main window is a modal dialog/sheet or currently
    /// presents a child AXSheet / AXDialog / AXModal (by AX attributes/role/subrole, never by text).
    static func hasSheetOrDialog(pid: pid_t) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let app = timed(AXUIElementCreateApplication(pid))
        var roots = [AXUIElement]()
        if let focused = try? focusedWindow(in: app, pid: pid) { roots.append(focused) }
        if let main = elementAttribute(app, kAXMainWindowAttribute),
           !roots.contains(where: { CFEqual($0, main) }) {
            roots.append(main)
        }
        guard !roots.isEmpty else { return false }
        func isModalElement(_ el: AXUIElement) -> Bool {
            if attribute(el, "AXModal") as? Bool == true { return true }
            let role = attribute(el, kAXRoleAttribute) as? String ?? ""
            let subrole = attribute(el, kAXSubroleAttribute) as? String ?? ""
            return role == kAXSheetRole
                || subrole == kAXDialogSubrole
                || subrole == kAXSystemDialogSubrole
                || subrole == "AXSheet"
        }
        for root in roots {
            if isModalElement(root) { return true }
            if let sheets = attribute(root, "AXSheets") as? [AXUIElement], !sheets.isEmpty {
                return true
            }
            if let children = attribute(root, kAXChildrenAttribute) as? [AXUIElement] {
                for child in children.prefix(32) where isModalElement(child) {
                    return true
                }
            }
        }
        return false
    }

    /// Presses the focused window's native AXCloseButton (local to macOS, never
    /// swallowed by remote sessions like Screen Sharing). Returns the button's
    /// screen center when pressed, or `nil` if the window has no enabled close button
    /// (e.g. while in full-screen mode).
    static func closeFocusedWindow(pid: pid_t) throws -> CGPoint? {
        guard AXIsProcessTrusted() else { throw Failure.accessibilityRequired }
        let app = timed(AXUIElementCreateApplication(pid))
        let root = try focusedWindow(in: app, pid: pid)
        guard let closeButton = elementAttribute(root, kAXCloseButtonAttribute) else { return nil }
        if attribute(closeButton, kAXEnabledAttribute) as? Bool == false { return nil }
        let center = (try? frame(of: closeButton)).map { CGPoint(x: $0.midX, y: $0.midY) }
        let status = AXUIElementPerformAction(closeButton, kAXPressAction as CFString)
        guard status == .success else { return nil }
        return center
    }
}

// Read a native tab strip without activating its window. The short-lived AX
// references support equality checks across turns, never arbitrary input.
extension AgentPointer {
    struct VisibleTab {
        let title: String
        let selected: Bool
        let position: Position?
        let identity: AXIdentity
        let identifier: String?
    }

    struct TabObservation {
        let focusedIdentity: AXIdentity
        let identity: AXIdentity
        let surface: WindowKey?
        let tabs: [VisibleTab]
        let partial: Bool
        fileprivate var native: NativeStrip?
        fileprivate var exposedTabs = Set<Int>()
        var stripInView: Bool { !tabs.isEmpty && exposedTabs.count == tabs.count }
        func inView(_ index:Int) -> Bool { exposedTabs.contains(index) }

        init(focusedIdentity: AXIdentity, identity: AXIdentity, surface: WindowKey?,
             tabs: [VisibleTab], partial: Bool) {
            self.focusedIdentity = focusedIdentity
            self.identity = identity
            self.surface = surface
            self.tabs = tabs
            self.partial = partial
        }

        /// For presenting a local confirmation only. A new live scan is always
        /// required after confirmation, even when this came from a fresh read.
        func canSelectNativeTab(at index: Int) -> Bool {
            guard !partial, identity == focusedIdentity, let native, let surface,
                  native.owner.processIdentifier == surface.pid, !native.owner.isTerminated,
                  tabs.indices.contains(index), inView(index), !tabs[index].selected,
                  tabs.filter(\.selected).count == 1,
                  tabs.allSatisfy({ $0.position?.surface == surface || (!native.providerList && $0.position == nil) }) else { return false }
            let target = tabs[index].title.trimmingCharacters(in: .whitespacesAndNewlines)
            return !target.isEmpty && tabs.filter {
                $0.title.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(target) == .orderedSame
            }.count == 1
        }

        func reference(at index: Int) -> NativeTabReference? {
            guard canSelectNativeTab(at: index), let native, let surface else { return nil }
            let target = tabs[index]
            return NativeTabReference(strip: native, surface: surface, window: identity, tab: target.identity,
                                      identifier: target.identifier?.hashValue, label: target.title.hashValue)
        }
    }

    /// An offer must resolve to the same native group, app instance, window
    /// and tab at confirmation. No index, image or title is kept in the ref.
    struct NativeTabReference: Equatable {
        fileprivate let strip: NativeStrip
        fileprivate let surface: WindowKey
        fileprivate let window: AXIdentity
        fileprivate let tab: AXIdentity
        fileprivate let identifier: Int?
        fileprivate let label: Int
    }

    fileprivate struct NativeStrip: Equatable {
        let owner: NSRunningApplication
        let group: AXIdentity
        let bounds: CGRect
        let titleFingerprint: Int
        let providerList: Bool
        // Titles for display are clipped. Retain fingerprints of the full
        // labels to catch changes after the displayed prefix.
        let labelFingerprints: [Int]
        var toolbarSegments = false
    }

    private struct TabScan {
        let observation: TabObservation
        // Only the dispatching scan may supply the actual control to press.
        let elements: [AXUIElement]
    }

    private enum TabScope {
        case focused
        case other
        case window(CGWindowID)
    }

    private struct TabSource {
        let focused: AXUIElement
        let root: AXUIElement
        let frame: WindowBinding.Frame
        let surface: WindowKey?
    }

    private static func focusedWindow(in app: AXUIElement, pid: pid_t) throws -> AXUIElement {
        var owner: pid_t = 0
        guard pid > 0, pid != getpid(),
              let root = elementAttribute(app, kAXFocusedWindowAttribute),
              AXUIElementGetPid(root, &owner) == .success, owner == pid else { throw Failure.windowNotFound }
        return root
    }

    static func focusedIdentity(pid: pid_t) throws -> AXIdentity {
        guard AXIsProcessTrusted() else { throw Failure.accessibilityRequired }
        guard pid > 0, pid != getpid() else { throw Failure.windowNotFound }
        return AXIdentity(try focusedWindow(in: timed(AXUIElementCreateApplication(pid)), pid: pid))
    }

    /// Returns the non-sensitive AX container name of the currently focused UI element
    /// (e.g. "sidebar list", "toolbar", "web page", "table", "dialog", "text field")
    /// so post-action focus verification checks actual AX focus rather than region presence.
    static func focusedContainer(pid: pid_t) -> String? {
        guard AXIsProcessTrusted(), pid > 0, pid != getpid() else { return nil }
        let app = timed(AXUIElementCreateApplication(pid))
        guard var node = elementAttribute(app, kAXFocusedUIElementAttribute) else { return nil }
        var leafRole: String?
        for depth in 0..<10 {
            let role = (attribute(node, kAXRoleAttribute) as? String) ?? ""
            let subrole = (attribute(node, kAXSubroleAttribute) as? String) ?? ""
            let desc = ((attribute(node, kAXRoleDescriptionAttribute) as? String) ?? "").lowercased()
            if depth == 0 { leafRole = role }
            if subrole == "AXOutlineRow" || role == "AXOutline" || desc.contains("sidebar") {
                return "sidebar list"
            }
            switch role {
            case "AXToolbar": return "toolbar"
            case "AXWebArea": return "web page"
            case "AXTable": return "table"
            case "AXSheet", "AXDialog": return "dialog"
            case "AXTabGroup": return "tab group"
            case "AXWindow":
                if let leaf = leafRole, ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(leaf) {
                    return "text field"
                }
                return "window"
            default: break
            }
            guard let parent = elementAttribute(node, kAXParentAttribute) else { break }
            node = parent
        }
        if let leaf = leafRole, ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(leaf) {
            return "text field"
        }
        return nil
    }

    /// Return strings only. No AX handles or action coordinates are exposed.
    static func focusedLabels(pid: pid_t) throws -> (AXIdentity,[String]) {
        let scan = try focusedControlNames(pid:pid)
        return (scan.focus,scan.labels)
    }

    static func focusedControlNames(pid: pid_t, includeTitle: Bool = false) throws ->
        (focus:AXIdentity, labels:[String], roles:[String:String], window:String) {
        let scan = try focusedControlScan(pid:pid,includeTitle:includeTitle)
        // Keep local cell text out of the remote control inventory.
        return (scan.focus,scan.labels.filter { scan.roles[$0] != kAXCellRole },scan.roles,scan.window)
    }

    struct StructuredControl: Sendable {
        let label: String
        let role: String
        let container: String
        let owner: String
        let x: Int
        let y: Int
        let enabled: Bool
        let actions: [String]
        let isDefault: Bool
        let isCancel: Bool
        let selectedValue: String?

        init(
            label: String,
            role: String,
            container: String,
            owner: String = "window",
            x: Int,
            y: Int,
            enabled: Bool = true,
            actions: [String] = [],
            isDefault: Bool = false,
            isCancel: Bool = false,
            selectedValue: String? = nil
        ) {
            self.label = label
            self.role = role
            self.container = container
            self.owner = owner
            self.x = x
            self.y = y
            self.enabled = enabled
            self.actions = actions
            self.isDefault = isDefault
            self.isCancel = isCancel
            self.selectedValue = selectedValue
        }
    }

    /// Preserves every distinct visible exposed control in tree order (never merges duplicates),
    /// carrying its real AX container role, capability actions, default/cancel identity, and verified Quartz center coordinates.
    static func focusedStructuredControls(pid: pid_t, includeTitle: Bool = false) throws ->
        (focus: AXIdentity, controls: [StructuredControl], window: String, bounds: CGRect, reasons: [ScanReason]) {
        guard AXIsProcessTrusted() else { throw Failure.accessibilityRequired }
        let app = timed(AXUIElementCreateApplication(pid))
        let root = try focusedWindow(in: app, pid: pid)
        guard let bounds = try frame(of: root), !bounds.isEmpty else { throw Failure.windowNotFound }
        let snapshot = try visibleControls(root: root, bounds: bounds, labelsOnly: true, isEnabled: { !Task.isCancelled })
        let focus = AXIdentity(root)
        let window = includeTitle && exposure(pid: pid, bounds: bounds)?.state == .visible
            ? attribute(root, kAXTitleAttribute) as? String ?? "" : ""
        guard try focusedIdentity(pid: pid) == focus else { throw Failure.windowNotFound }
        // Inspect live AppKit AXDefaultButton and AXCancelButton attributes on root + attached AXSheets
        // so real macOS dialogs (where buttons expose role == "AXButton") carry exact commit/cancel identity.
        var defaultIDs = [AXIdentity]()
        var cancelIDs = [AXIdentity]()
        var dialogContainers: [AXUIElement] = [root]
        if let sheets = attribute(root, "AXSheets") as? [AXUIElement] {
            dialogContainers.append(contentsOf: sheets.prefix(4))
        }
        for dc in dialogContainers {
            if let defEl = elementAttribute(dc, kAXDefaultButtonAttribute) {
                defaultIDs.append(AXIdentity(defEl))
            }
            if let canEl = elementAttribute(dc, kAXCancelButtonAttribute) {
                cancelIDs.append(AXIdentity(canEl))
            }
        }
        var items: [StructuredControl] = snapshot.controls.compactMap { entry -> StructuredControl? in
            guard let label = entry["label"] as? String else { return nil }
            let clean = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            let role = (entry["role"] as? String) ?? "AXControl"
            let container = (entry["container"] as? String) ?? "window"
            let owner = (entry["owner"] as? String) ?? "window"
            let x = (entry["x"] as? Int) ?? 0
            let y = (entry["y"] as? Int) ?? 0
            let enabled = (entry["enabled"] as? Bool) ?? true
            let actions = (entry["actions"] as? [String]) ?? []
            let axID = entry["ax_identity"] as? AXIdentity
            let isDefault = (role == "AXDefaultButton") || (axID.map { defaultIDs.contains($0) } ?? false)
            let isCancel = (role == "AXCancelButton") || (axID.map { cancelIDs.contains($0) } ?? false)
            let selectedValue = entry["selected_value"] as? String
            return StructuredControl(
                label: clean, role: role, container: container, owner: owner, x: x, y: y,
                enabled: enabled, actions: actions, isDefault: isDefault, isCancel: isCancel,
                selectedValue: selectedValue
            )
        }
        // Surface live open transient popup menus (e.g. Print sheet's `PDF ▾` NSMenu) that macOS
        // attaches to AXApplication OR to a sheet/AXMenuButton/AXPopUpButton, even when the popup
        // menu extends below `bounds.maxY`! Each item is still strictly verified uncovered.
        var openMenus = [AXUIElement]()
        if let appChildren = attribute(app, kAXChildrenAttribute) as? [AXUIElement] {
            for child in appChildren.prefix(16) {
                if (attribute(child, kAXRoleAttribute) as? String) == kAXMenuRole {
                    openMenus.append(child)
                }
            }
        }
        // Bounded shallow walk inside `root` for an active popup AXMenu attached to a sheet or button.
        let menuSearchStart = ContinuousClock.now
        var menuQueue: [AXUIElement] = [root]
        var mqIdx = 0
        while mqIdx < menuQueue.count && mqIdx < 160 && menuSearchStart.duration(to: .now) < .milliseconds(35) {
            let el = menuQueue[mqIdx]; mqIdx += 1
            let elRole = attribute(el, kAXRoleAttribute) as? String ?? ""
            if elRole == kAXMenuRole {
                openMenus.append(el)
                continue
            }
            if elRole == kAXTextFieldRole || elRole == kAXTextAreaRole || elRole == "AXWebArea" { continue }
            if let kids = attribute(el, kAXChildrenAttribute) as? [AXUIElement] {
                for k in kids {
                    if menuQueue.count >= 160 { break }
                    menuQueue.append(k)
                }
            }
        }
        if !openMenus.isEmpty {
            let parentExposure = exposure(pid: pid, bounds: bounds)
            var seenMenuLabels = Set(items.filter { $0.container == "menu" }.map { "\($0.label)@\($0.x),\($0.y)" })
            for menu in openMenus.prefix(8) {
                if let menuChildren = attribute(menu, kAXChildrenAttribute) as? [AXUIElement] {
                    for mi in menuChildren.prefix(32) {
                        let mRole = attribute(mi, kAXRoleAttribute) as? String ?? ""
                        guard mRole == kAXMenuItemRole else { continue }
                        if attribute(mi, kAXEnabledAttribute) as? Bool == false { continue }
                        let title = ((attribute(mi, kAXTitleAttribute) as? String) ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !title.isEmpty, let f = try? frame(of: mi), !f.isEmpty else { continue }
                        let center = CGPoint(x: f.midX, y: f.midY)
                        let uncovered = (parentExposure?.contains(f) == true)
                            || isPointInOwnedTransientOverlay(pid: pid, point: center, parentBounds: bounds)
                        guard uncovered else { continue }
                        let cx = Int(center.x.rounded()), cy = Int(center.y.rounded())
                        let key = "\(title)@\(cx),\(cy)"
                        if seenMenuLabels.insert(key).inserted {
                            items.append(StructuredControl(label: title, role: mRole, container: "menu", owner: "menu", x: cx, y: cy))
                        }
                    }
                }
            }
        }
        return (focus, items, window, bounds, snapshot.reasons)
    }

    /// Lightweight on-demand query returning bounds of minimized AX windows for a PID
    /// (bounded 50 ms AX timeout, never blocks the hot path). Used by DesktopWorldStore
    /// to distinguish "minimized" from "another Space" for off-screen windows.
    static func minimizedWindowFrames(pid: pid_t) -> [CGRect] {
        guard AXIsProcessTrusted(), pid > 0, pid != getpid() else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        guard let wins = attribute(app, kAXWindowsAttribute) as? [AXUIElement], !wins.isEmpty else { return [] }
        var frames = [CGRect]()
        for win in wins.prefix(16) {
            AXUIElementSetMessagingTimeout(win, 0.05)
            guard (attribute(win, kAXMinimizedAttribute) as? Bool) == true,
                  let b = try? frame(of: win), !b.isEmpty else { continue }
            frames.append(b)
        }
        return frames
    }

    static func focusedControlScan(pid: pid_t, includeTitle: Bool = false) throws ->
        (focus:AXIdentity, labels:[String], roles:[String:String], window:String, reasons:[ScanReason]) {
        guard AXIsProcessTrusted() else { throw Failure.accessibilityRequired }
        let app = timed(AXUIElementCreateApplication(pid))
        let root = try focusedWindow(in:app,pid:pid)
        guard let bounds = try frame(of:root), !bounds.isEmpty else { throw Failure.windowNotFound }
        let snapshot = try visibleControls(root:root,bounds:bounds,labelsOnly:true,isEnabled:{ !Task.isCancelled })
        let focus = AXIdentity(root)
        let window = includeTitle && exposure(pid:pid,bounds:bounds)?.state == .visible
            ? attribute(root,kAXTitleAttribute) as? String ?? "" : ""
        guard try focusedIdentity(pid:pid) == focus else { throw Failure.windowNotFound }
        var roles = [String:String]()
        let names = snapshot.controls.compactMap { item -> String? in
            guard let name = item["label"] as? String else { return nil }
            let key = name.trimmingCharacters(in:.whitespacesAndNewlines)
            if roles[key] == nil { roles[key] = item["role"] as? String }
            return name
        }
        return (focus,names,roles,window,snapshot.reasons)
    }

    static func visibleTabs(pid: pid_t) throws -> [VisibleTab] {
        try observeTabs(pid: pid).tabs
    }

    static func observeTabs(pid: pid_t, windowID: CGWindowID? = nil) throws -> TabObservation {
        try scanTabs(pid: pid, scope: windowID.map(TabScope.window) ?? .focused).observation
    }

    static func observeOtherWindowTabs(pid: pid_t) throws -> TabObservation {
        try scanTabs(pid: pid, scope: .other).observation
    }

    private static func tabSource(in app: AXUIElement, pid: pid_t, scope: TabScope) throws -> TabSource {
        try Task.checkCancellation()
        let focused = try focusedWindow(in: app, pid: pid)
        let surfaces = windows().filter { $0.pid == pid && $0.layer == 0 }.map(\.surface)
        let frameAttributes = [kAXPositionAttribute,kAXSizeAttribute,kAXTitleAttribute]
        func describe(_ values: [String: Any]) throws -> WindowBinding.Frame {
            guard let bounds = frame(from: values), !bounds.isEmpty else { throw Failure.windowNotFound }
            return WindowBinding.Frame(bounds: bounds, title: values[kAXTitleAttribute] as? String)
        }

        if case .focused = scope {
            // The AX window establishes the target independently. An absent or
            // ambiguous CG attachment only costs us the visual indicator.
            let frame = try describe(attributes(focused, frameAttributes))
            var surface = WindowBinding.attachment(to: frame, among: surfaces, inventory: nil)
            // Some toolbar views append a scope to AXTitle while Window
            // Server reports only the application name. Require one exact
            // frame and a matching application title on every scan.
            if surface == nil, let name = NSRunningApplication(processIdentifier:pid)?.localizedName,
               frame.title?.hasPrefix(name + " – ") == true,
               let only = surfaces.first(where:{ $0.frame.bounds == frame.bounds && $0.frame.title == name }),
               WindowBinding.isCurrent(only,among:surfaces) {
                surface = only.key
            }
            return TabSource(focused: focused, root: focused, frame: frame, surface: surface)
        }

        guard let all = attribute(app, kAXWindowsAttribute) as? [AXUIElement], all.count <= 24 else {
            throw Failure.actionUnavailable("Couldn’t verify the app’s other windows.")
        }
        var roots: [AXUIElement] = []
        var frames: [WindowBinding.Frame] = []
        let started = ContinuousClock.now
        for root in all {
            try Task.checkCancellation()
            guard started.duration(to: .now) < .milliseconds(200) else {
                throw Failure.actionUnavailable("Couldn’t verify the window list in time. Select the window first.")
            }
            var owner: pid_t = 0
            guard AXUIElementGetPid(root, &owner) == .success, owner == pid else { throw Failure.windowNotFound }
            AXUIElementSetMessagingTimeout(root, 0.12)
            let values = try attributes(root, frameAttributes + [kAXSubroleAttribute,kAXMinimizedAttribute])
            guard let minimized = values[kAXMinimizedAttribute] as? Bool else {
                throw Failure.actionUnavailable("Couldn’t verify which windows are open.")
            }
            if minimized { continue }
            guard values[kAXSubroleAttribute] as? String == kAXStandardWindowSubrole,
                  !roots.contains(where: { CFEqual(root,$0) }) else {
                throw Failure.actionUnavailable("Couldn’t distinguish the app’s windows. Select the window first.")
            }
            roots.append(root)
            frames.append(try describe(values))
        }
        guard let current = roots.firstIndex(where: { CFEqual($0,focused) }) else { throw Failure.windowNotFound }
        let index: Int
        switch scope {
        case .focused:
            index = current
        case .other:
            guard let other = WindowBinding.otherIndex(focused: current, roots: frames, surfaces: surfaces) else {
                throw Failure.actionUnavailable("I need exactly one other visible window of this app. Select the window first.")
            }
            index = other
        case .window(let id):
            // A title match may help place read feedback on a separately
            // identified root. It cannot choose which root to read by ID.
            guard let target = surfaces.first(where: { $0.key.id == id }),
                  WindowBinding.isCurrent(target, among: surfaces) else { throw Failure.windowNotFound }
            let matches = frames.indices.filter {
                WindowBinding.attachment(to: frames[$0], among: surfaces, inventory: frames)?.id == id
            }
            guard matches.count == 1 else { throw Failure.windowNotFound }
            index = matches[0]
        }
        let surface = WindowBinding.attachment(to: frames[index], among: surfaces, inventory: frames)
        return TabSource(focused: focused, root: roots[index], frame: frames[index], surface: surface)
    }

    private static func scanTabs(pid: pid_t, scope: TabScope) throws -> TabScan {
        guard AXIsProcessTrusted() else { throw Failure.accessibilityRequired }
        guard pid > 0, pid != getpid() else { throw Failure.windowNotFound }
        let app = timed(AXUIElementCreateApplication(pid))
        let source = try tabSource(in: app, pid: pid, scope: scope)
        let bounds = source.frame.bounds
        let started = ContinuousClock.now
        var pending = [source.root], index = 0, partial = false
        var results: [(offset: CGPoint?, title: String, selected: Bool, element: AXUIElement, identifier: String?, rect:CGRect?)] = []
        var nativeOrder: [AXUIElement]?
        var segmentGroups = [AXUIElement]()
        var nativeParents: [AXUIElement] = []
        var completeTree = true
        let attrs = [kAXRoleAttribute,kAXSubroleAttribute,kAXChildrenAttribute]
        let labels = [kAXTitleAttribute,kAXDescriptionAttribute,kAXSelectedAttribute,kAXValueAttribute,
                      kAXPositionAttribute,kAXSizeAttribute,kAXIdentifierAttribute,kAXWindowAttribute,
                      kAXEnabledAttribute,kAXParentAttribute]
        let containers: Set<String> = ["AXWindow","AXGroup","AXOpaqueProviderGroup","AXSplitGroup",
                                      "AXTabGroup","AXToolbar","AXTabBar","AXScrollArea"]
        while index < pending.count && index < 120 && started.duration(to:.now) < .milliseconds(200) {
            try Task.checkCancellation()
            let element = pending[index]
            index += 1
            AXUIElementSetMessagingTimeout(element,0.12)
            guard let values = try? attributes(element,attrs), let role = values[kAXRoleAttribute] as? String else {
                partial = true
                continue
            }
            if values[kAXSubroleAttribute] as? String == "AXTabButton" || role == "AXTab" {
                guard let details = try? attributes(element,labels),
                      let title = [details[kAXTitleAttribute],details[kAXDescriptionAttribute]]
                        .compactMap({ $0 as? String }).first(where:{ !$0.isEmpty }) else {
                    partial = true
                    continue
                }
                if let owner = details[kAXWindowAttribute] as CFTypeRef?,
                   CFGetTypeID(owner) == AXUIElementGetTypeID(), !CFEqual(owner, source.root) {
                    partial = true
                    continue
                }
                guard !results.contains(where: { CFEqual($0.element, element) }) else {
                    completeTree = false
                    continue
                }
                // AXTabs is authoritative even when a narrow tab strip has
                // collapsed some members to zero width. Never invent a point.
                let ordered = nativeOrder?.contains(where:{ CFEqual($0,element) }) == true
                let offset = frame(from:details).flatMap { rect -> CGPoint? in
                    guard !rect.isEmpty, bounds.contains(CGPoint(x:rect.midX,y:rect.midY)) else { return nil }
                    return CGPoint(x:rect.midX-bounds.minX,y:rect.midY-bounds.minY)
                }
                guard offset != nil || ordered else { partial = true; continue }
                let selected = details[kAXSelectedAttribute] as? Bool == true || details[kAXValueAttribute] as? Int == 1
                if let parent = nativeParent(of: element, kind: values, details: details, title: title,
                                             selected: selected, window: source.root, pid: pid) {
                    nativeParents.append(parent)
                }
                results.append((offset,title,selected,element,details[kAXIdentifierAttribute] as? String,frame(from:details)))
            } else if role == "AXRadioGroup" {
                if let children = values[kAXChildrenAttribute] as? [AXUIElement],
                   (2...20).contains(children.count), let first = children.first,
                   attribute(first,kAXSubroleAttribute) as? String == "AXSegment" {
                    segmentGroups.append(element)
                }
            } else if containers.contains(role) {
                if role == kAXTabGroupRole, let members = attribute(element,kAXTabsAttribute) as? [AXUIElement],
                   !members.isEmpty, members.count <= 120 {
                    if nativeOrder != nil { completeTree = false }
                    else { nativeOrder = members }
                }
                guard let children = values[kAXChildrenAttribute] as? [AXUIElement] else {
                    completeTree = false
                    continue
                }
                let remaining = 120 - pending.count
                if children.count > remaining { partial = true }
                pending.append(contentsOf:children.prefix(remaining))
            }
        }
        partial = partial || index < pending.count
        // A single segmented toolbar can switch views in an app with no
        // tab strip. Never combine it with tabs, form radios or web content.
        if results.isEmpty, nativeOrder == nil, !partial, segmentGroups.count == 1,
           let group = segmentGroups.first, toolbarGroup(group,root:source.root,pid:pid),
           let members = attribute(group,kAXChildrenAttribute) as? [AXUIElement],
           (2...20).contains(members.count) {
            for item in members {
                let kind = try attributes(item,labels + [kAXRoleAttribute,kAXSubroleAttribute])
                let name = webName(kind)
                guard !name.isEmpty, name.count <= 80,
                      kind[kAXSubroleAttribute] as? String == "AXSegment",
                      let box = frame(from:kind), !box.isEmpty,
                      bounds.contains(CGPoint(x:box.midX,y:box.midY)),
                      let value = kind[kAXValueAttribute] as? Int, [0,1].contains(value),
                      let parent = nativeParent(of:item,kind:kind,details:kind,title:name,selected:value == 1,
                                                window:source.root,pid:pid), CFEqual(parent,group)
                else { partial = true; break }
                nativeParents.append(parent)
                let offset = CGPoint(x:box.midX-bounds.minX,y:box.midY-bounds.minY)
                results.append((offset,name,value == 1,item,kind[kAXIdentifierAttribute] as? String,box))
            }
            nativeOrder = members
        }
        try Task.checkCancellation()
        let current = try tabSource(in: app, pid: pid, scope: scope)
        try Task.checkCancellation()
        guard CFEqual(current.focused,source.focused), CFEqual(current.root,source.root),
              current.frame.bounds == bounds, current.frame.title == source.frame.title else {
            throw Failure.actionUnavailable("The window changed while reading tabs. Ask again.")
        }
        let surface = source.surface == current.surface ? current.surface : nil
        if let order = nativeOrder, order.count == results.count,
           order.allSatisfy({ member in results.contains(where:{ CFEqual($0.element,member) }) }) {
            results.sort { a,b in
                (order.firstIndex(where:{CFEqual($0,a.element)}) ?? Int.max) <
                (order.firstIndex(where:{CFEqual($0,b.element)}) ?? Int.max)
            }
        } else {
            if nativeOrder != nil { partial = true }
            results.sort { ($0.offset?.x ?? .infinity) < ($1.offset?.x ?? .infinity) }
        }
        let ids = WindowBinding.uniqueIdentifiers(results.map(\.identifier), partial: partial)
        let tabs = zip(results, ids).map { row, id in
            let position = row.offset.flatMap { point in surface.map { Position.window(id:$0.id,pid:$0.pid,offset:point) } }
            return VisibleTab(title: String(row.title.prefix(200)), selected: row.selected, position: position,
                              identity: AXIdentity(row.element), identifier: id)
        }
        var observation = TabObservation(focusedIdentity: AXIdentity(current.focused), identity: AXIdentity(current.root),
                                         surface: surface, tabs: tabs, partial: partial)
        if let surface, let view = exposure(pid:pid,bounds:bounds,id:surface.id) {
            for (index,row) in results.enumerated() {
                if let box = row.rect, view.contains(box) { observation.exposedTabs.insert(index) }
            }
        }
        if case .focused = scope, !partial, completeTree, surface != nil, nativeParents.count == tabs.count,
           let group = nativeParents.first, nativeParents.allSatisfy({ CFEqual(group, $0) }),
           tabs.filter(\.selected).count == 1 {
            observation.native = nativeStrip(group: group, source: current, tabs: tabs, pid: pid,
                                             labelFingerprints: results.map { $0.title.hashValue })
        }
        try Task.checkCancellation()
        return TabScan(observation: observation, elements: results.map(\.element))
    }

    private static func axElement(_ value: Any?) -> AXUIElement? {
        guard let value = value as CFTypeRef?, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func belongs(_ element: AXUIElement, to pid: pid_t) -> Bool {
        var owner: pid_t = 0
        return AXUIElementGetPid(element, &owner) == .success && owner == pid
    }

    private static func toolbarGroup(_ group:AXUIElement,root:AXUIElement,pid:pid_t) -> Bool {
        guard attribute(group,kAXRoleAttribute) as? String == "AXRadioGroup" else { return false }
        var node = group
        for _ in 0..<6 {
            guard let parent = elementAttribute(node,kAXParentAttribute), belongs(parent,to:pid),
                  let owner = elementAttribute(parent,kAXWindowAttribute), CFEqual(owner,root),
                  let role = attribute(parent,kAXRoleAttribute) as? String else { return false }
            if role == kAXToolbarRole {
                guard let window = elementAttribute(parent,kAXParentAttribute) else { return false }
                return CFEqual(window,root)
            }
            guard role == kAXGroupRole else { return false }
            node = parent
        }
        return false
    }

    private static func nativeParent(of element: AXUIElement, kind: [String: Any], details: [String: Any],
                                     title: String, selected: Bool, window: AXUIElement, pid: pid_t) -> AXUIElement? {
        let segment = kind[kAXSubroleAttribute] as? String == "AXSegment"
        guard kind[kAXRoleAttribute] as? String == kAXRadioButtonRole,
              segment || kind[kAXSubroleAttribute] as? String == "AXTabButton",
              !title.isEmpty, title.utf8.count <= 8192,
              (segment ? webName(details) : details[kAXTitleAttribute] as? String) == title,
              (details[kAXSelectedAttribute] as? Bool ?? selected) == selected,
              let owner = axElement(details[kAXWindowAttribute]), CFEqual(owner, window),
              belongs(element, to: pid), let parent = axElement(details[kAXParentAttribute]) else { return nil }
        if segment {
            guard attribute(parent,kAXRoleAttribute) as? String == "AXRadioGroup",
                  details[kAXEnabledAttribute] as? Bool == true,
                  details[kAXValueAttribute] as? Int == (selected ? 1:0) else { return nil }
            return parent
        }
        if let value = details[kAXValueAttribute] as? Int {
            guard value == (selected ? 1 : 0) else { return nil }
        } else {
            // Some collapsed tabs expose selection only on the group.
            guard !selected, attribute(parent,kAXRoleAttribute) as? String == kAXTabGroupRole,
                  let current = elementAttribute(parent,kAXValueAttribute), !CFEqual(current,element)
            else { return nil }
        }
        if let enabled = details[kAXEnabledAttribute] as? Bool { return enabled ? parent : nil }
        // Some system strips omit AXEnabled. Require an actual native press,
        // missing (not failed) attribute and verified group membership.
        var names: CFArray?
        var actions: CFArray?
        guard let role = attribute(parent,kAXRoleAttribute) as? String,
              role == "AXOpaqueProviderGroup" || role == kAXTabGroupRole,
              AXUIElementCopyAttributeNames(element,&names) == .success,
              let keys = names as? [String], !keys.contains(kAXEnabledAttribute),
              AXUIElementCopyActionNames(element,&actions) == .success,
              (actions as? [String])?.contains(kAXPressAction) == true else { return nil }
        return parent
    }

    /// A tab-like subrole alone also occurs on generic controls. Check the
    /// group's own inventory, value, and complete ancestry back to this window.
    /// An unknown ancestor or a web area cannot qualify for a native press.
    private static func nativeStrip(group: AXUIElement, source: TabSource, tabs: [VisibleTab],
                                    pid: pid_t, labelFingerprints: [Int]) -> NativeStrip? {
        guard let owner = NSRunningApplication(processIdentifier: pid), !owner.isTerminated,
              let title = source.frame.title,
              let window = try? attributes(source.root, [kAXRoleAttribute,kAXSubroleAttribute,kAXMinimizedAttribute]),
              window[kAXRoleAttribute] as? String == kAXWindowRole,
              window[kAXSubroleAttribute] as? String == kAXStandardWindowSubrole,
              window[kAXMinimizedAttribute] as? Bool == false else { return nil }
        var node = group
        let containers = [kAXGroupRole, kAXToolbarRole, kAXSplitGroupRole, kAXScrollAreaRole]
        let start = ContinuousClock.now
        for level in 0..<10 {
            guard !Task.isCancelled, start.duration(to: .now) < .milliseconds(120),
                  belongs(node, to: pid) else { return nil }
            AXUIElementSetMessagingTimeout(node, 0.12)
            var names = [kAXRoleAttribute, kAXParentAttribute, kAXWindowAttribute]
            if level == 0 { names += [kAXTabsAttribute, kAXValueAttribute, kAXSubroleAttribute, kAXChildrenAttribute] }
            guard let values = try? attributes(node, names), let role = values[kAXRoleAttribute] as? String,
                  let window = axElement(values[kAXWindowAttribute]), CFEqual(window, source.root),
                  let parent = axElement(values[kAXParentAttribute]) else { return nil }
            if level == 0, role == "AXRadioGroup" {
                guard toolbarGroup(group,root:source.root,pid:pid),
                      let members = values[kAXChildrenAttribute] as? [AXUIElement],
                      members.map(AXIdentity.init) == tabs.map(\.identity),
                      Set(tabs.map { $0.title.lowercased() }).count == tabs.count else { return nil }
                return NativeStrip(owner:owner,group:AXIdentity(group),bounds:source.frame.bounds,
                                   titleFingerprint:title.hashValue,providerList:false,
                                   labelFingerprints:labelFingerprints,toolbarSegments:true)
            } else if level == 0, role == "AXOpaqueProviderGroup" {
                // This window-level strip exposes no AXTabs or group value.
                // Its complete direct child list must consist of exactly the
                // tab radio buttons we observed, with one selected AXValue.
                guard values[kAXSubroleAttribute] as? String == "AXOpaqueProviderList",
                      CFEqual(parent,source.root),
                      let members = values[kAXChildrenAttribute] as? [AXUIElement],
                      members.count == tabs.count,
                      tabs.allSatisfy({ tab in members.contains { AXIdentity($0) == tab.identity } })
                else { return nil }
                return NativeStrip(owner:owner,group:AXIdentity(group),bounds:source.frame.bounds,
                                   titleFingerprint:title.hashValue,providerList:true,labelFingerprints:labelFingerprints)
            } else if level == 0 {
                guard role == kAXTabGroupRole, let members = values[kAXTabsAttribute] as? [AXUIElement],
                      members.count == tabs.count, let selected = axElement(values[kAXValueAttribute]),
                      tabs.first(where: \.selected)?.identity == AXIdentity(selected),
                      tabs.allSatisfy({ tab in members.contains { AXIdentity($0) == tab.identity } }) else { return nil }
            } else if !containers.contains(role) { return nil }
            if CFEqual(parent, source.root) {
                return NativeStrip(owner: owner, group: AXIdentity(group), bounds: source.frame.bounds,
                                   titleFingerprint: title.hashValue, providerList:false, labelFingerprints:labelFingerprints)
            }
            node = parent
        }
        return nil
    }

    /// Only for an explicitly confirmed local choice. Run on the serialized
    /// worker, outside the main actor. No click, focus, or keystroke fallback.
    static func selectNativeTab(pid: pid_t, expected: TabObservation, index: Int,
                                isCurrent: () -> Bool) throws -> TabObservation {
        try selectTab(pid: pid, expected: expected, index: index, isCurrent: isCurrent) { app in
            app.isActive && NSWorkspace.shared.frontmostApplication == app &&
                attribute(timed(AXUIElementCreateApplication(pid)), kAXFrontmostAttribute) as? Bool == true
        }
    }

#if ANEMLL_TAB_FIXTURE
    /// Only linked by the opt-in check. A child of this test executable may
    /// be verified while inactive, so the test never takes foreground focus.
    static func selectFixtureTab(in child: Process, expected: TabObservation, index: Int,
                                 isCurrent: () -> Bool) throws -> TabObservation {
        guard child.executableURL?.standardizedFileURL == Bundle.main.executableURL?.standardizedFileURL,
              child.arguments == ["--fixture"], child.isRunning else { throw Failure.stopped }
        return try selectTab(pid: child.processIdentifier, expected: expected, index: index, isCurrent: isCurrent) {
            child.isRunning && child.processIdentifier == $0.processIdentifier
        }
    }
#endif

    private static func selectTab(pid: pid_t, expected: TabObservation, index: Int,
                                  isCurrent: () -> Bool, foreground: (NSRunningApplication) -> Bool) throws -> TabObservation {
        let stale = Failure.actionUnavailable("The native tab or window changed. Ask for the tab list again.")
        let uncertain = Failure.actionUnavailable("Sent a single tab press. Check the window, as I couldn’t confirm the selection.")
        try Task.checkCancellation()
        guard expected.canSelectNativeTab(at: index), let strip = expected.native,
              pid == strip.owner.processIdentifier, foreground(strip.owner) else { throw stale }

        func matches(_ observed: TabObservation, afterPress: Bool) -> Bool {
            guard !observed.partial, observed.identity == expected.identity,
                  observed.focusedIdentity == expected.focusedIdentity, observed.surface == expected.surface,
                  let live = observed.native, live.owner == strip.owner, live.group == strip.group,
                  live.bounds == strip.bounds, live.providerList == strip.providerList, live.toolbarSegments == strip.toolbarSegments,
                  live.labelFingerprints == strip.labelFingerprints,
                  afterPress || live.titleFingerprint == strip.titleFingerprint,
                  observed.tabs.count == expected.tabs.count else { return false }
            for i in expected.tabs.indices {
                let before = expected.tabs[i], now = observed.tabs[i]
                // A provider strip can reassign AXIdentifier when selection
                // changes. Only tolerate that in the readback after AXPress.
                // Require the very same ordered AX elements and full labels.
                guard before.identity == now.identity, before.title == now.title,
                      (afterPress && strip.providerList) || before.identifier == now.identifier,
                      now.selected == (afterPress ? i == index : before.selected) else { return false }
            }
            return true
        }

        let fresh = try scanTabs(pid: pid, scope: .focused)
        guard matches(fresh.observation, afterPress: false), fresh.observation.canSelectNativeTab(at: index) else {
            throw stale
        }
        let target = fresh.elements[index]
        var actions: CFArray?
        guard AXUIElementCopyActionNames(target, &actions) == .success,
              (actions as? [String])?.contains(kAXPressAction) == true else {
            throw Failure.actionUnavailable("This tab has no native selection action.")
        }
        let final = try tabSource(in: timed(AXUIElementCreateApplication(pid)), pid: pid, scope: .focused)
        guard AXIdentity(final.root) == expected.identity, final.surface == expected.surface,
              final.frame.bounds == strip.bounds, final.frame.title?.hashValue == strip.titleFingerprint,
              let active = expected.tabs.firstIndex(where: \.selected) else { throw stale }
        // Re-read both members after the full traversal. Never press a cached
        // AX handle, an element that was disabled mid-scan or a new selection.
        for i in [active, index] {
            try Task.checkCancellation()
            let member = fresh.elements[i]
            let details = try attributes(member, [kAXRoleAttribute,kAXSubroleAttribute,kAXTitleAttribute,kAXDescriptionAttribute,
                kAXSelectedAttribute,kAXValueAttribute,kAXEnabledAttribute,kAXParentAttribute,kAXWindowAttribute])
            guard let liveTitle = strip.toolbarSegments ? webName(details) : details[kAXTitleAttribute] as? String,
                  liveTitle.hashValue == strip.labelFingerprints[i],
                  let parent = nativeParent(of: member, kind: details, details: details,
                                            title: liveTitle, selected: i == active,
                                            window: final.root, pid: pid),
                  AXIdentity(parent) == strip.group else { throw stale }
            if i == index {
                AXUIElementSetMessagingTimeout(parent, 0.12)
                if strip.providerList || strip.toolbarSegments {
                    guard let members = attribute(parent,kAXChildrenAttribute) as? [AXUIElement],
                          members.count == expected.tabs.count,
                          expected.tabs.allSatisfy({ tab in members.contains { AXIdentity($0) == tab.identity } })
                    else { throw stale }
                } else {
                    guard let selected = elementAttribute(parent, kAXValueAttribute),
                          AXIdentity(selected) == expected.tabs[active].identity else { throw stale }
                }
            }
        }
        guard foreground(strip.owner), AXIsProcessTrusted(),
              let surface = final.surface,
              let view = exposure(pid:pid,bounds:strip.bounds,id:surface.id),
              let targetRect = try frame(of:target), view.contains(targetRect) else {
            throw Failure.actionUnavailable("Bring the target tab fully into view first. Nothing switched.")
        }
        try Task.checkCancellation()
        guard isCurrent() else { throw Failure.stopped }
        try Task.checkCancellation()
        guard AXUIElementPerformAction(target, kAXPressAction as CFString) == .success else { throw uncertain }
        // A browser can update its selected value and window title on
        // different run-loop turns. Repeat only the read, never the press.
        let deadline = ContinuousClock.now + .milliseconds(550)
        repeat {
            try Task.checkCancellation()
            guard foreground(strip.owner), isCurrent() else { throw uncertain }
            if let checked = try? scanTabs(pid: pid, scope: .focused).observation,
               matches(checked, afterPress: true), foreground(strip.owner) { return checked }
            if !strip.providerList && !strip.toolbarSegments { break }
            Thread.sleep(forTimeInterval:0.035)
        } while ContinuousClock.now < deadline
        throw uncertain
    }
}

// The local panel observes the document separately from the window chrome.
// Never export addresses, AX handles, field values or document text to a chooser.
extension AgentPointer {
    struct DocumentID: Equatable {
        let window: AXIdentity
        let surface: WindowKey
        let area: AXIdentity
        let address: URL
    }

    struct DocumentLink: Equatable {
        let identity: AXIdentity
        let name: String
        let destination: URL
        let position: Position?
    }

    struct Document {
        let id: DocumentID
        let title: String
        let links: [DocumentLink]
        let partial: Bool
        let excerpt: String
    }

    private struct WebRoot {
        let window: Window
        let element: AXUIElement
        let id: DocumentID
        let viewport: CGRect
        let view: DesktopExposure
    }

    private static func webRoot(_ pid: pid_t) throws -> WebRoot? {
        guard AXIsProcessTrusted() else { throw Failure.accessibilityRequired }
        let app = timed(AXUIElementCreateApplication(pid))
        let focus = try focusedWindow(in:app,pid:pid)
        let stack = windows()
        guard let bounds = try frame(of:focus),
              let window = stack.first(where: { $0.pid == pid && $0.layer == 0 && $0.matches(bounds) }),
              WindowBinding.isCurrent(window.surface,among:stack.map(\.surface)),
              let view = exposure(pid:pid,bounds:bounds,id:window.id), !view.regions.isEmpty else { return nil }
        // A direct hit initializes WebKit's lazy tree. Walking toolbar children first
        // can consume the entire AX budget before a web area even exists.
        for x in [0.5, 0.7, 0.3] {
            try Task.checkCancellation()
            let point = CGPoint(x:bounds.minX+bounds.width*x,y:bounds.midY)
            guard let hit = try? hitTest(at:point,in:window,windows:stack), CFEqual(hit.window,focus),
                  let area = firstMatch(in:hit,where:{ attribute($0,kAXRoleAttribute) as? String == "AXWebArea" ? $0 : nil }),
                  let address = attribute(area,kAXURLAttribute) as? URL, publicLocation(address) != nil,
                  var viewport = try frame(of:area)?.intersection(bounds), !viewport.isEmpty else { continue }
            var node = area
            var reached = false
            for _ in 0..<20 {
                guard let parent = elementAttribute(node,kAXParentAttribute) else { break }
                if CFEqual(parent,focus) { reached = true; break }
                let role = attribute(parent,kAXRoleAttribute) as? String
                if role == "AXWebArea" { break } // Never operate inside a nested frame.
                if role == kAXScrollAreaRole, let clip = try frame(of:parent) { viewport = viewport.intersection(clip) }
                node = parent
            }
            guard reached, viewport.contains(point), try focusedIdentity(pid:pid) == AXIdentity(focus) else { continue }
            return WebRoot(window:window,element:area,id:DocumentID(window:AXIdentity(focus),surface:window.key,
                area:AXIdentity(area),address:address),viewport:viewport,view:view)
        }
        return nil
    }

    private static func webName(_ values: [String:Any]) -> String {
        for key in [kAXTitleAttribute,kAXDescriptionAttribute] {
            if let raw = values[key] as? String, !raw.isEmpty {
                let name = raw.split(whereSeparator:\.isWhitespace).joined(separator:" ")
                if !name.isEmpty { return name }
            }
        }
        return ""
    }

    // Only for explicit reading requests. No AXValue reads on editable controls.
    private static func webExcerpt(_ root: WebRoot) throws -> String {
        var pending = [root.element], lines = [String]()
        let end = ContinuousClock.now + .milliseconds(160)
        var visited = 0
        while let element = pending.popLast(), visited < 320, ContinuousClock.now < end {
            try Task.checkCancellation()
            visited += 1
            AXUIElementSetMessagingTimeout(element,0.08)
            guard let data = try? attributes(element,[kAXRoleAttribute,kAXSubroleAttribute,kAXChildrenAttribute,
                kAXPositionAttribute,kAXSizeAttribute,"AXEditable"]),
                  let role = data[kAXRoleAttribute] as? String,
                  data[kAXSubroleAttribute] as? String != kAXSecureTextFieldSubrole,
                  data["AXEditable"] as? Bool != true else { continue }
            if let box = frame(from:data), !box.isEmpty, !box.intersects(root.viewport) { continue }
            if role == kAXStaticTextRole, let box = frame(from:data), root.viewport.contains(box), root.view.contains(box),
               let raw = attribute(element,kAXValueAttribute) as? String {
                let line = raw.split(whereSeparator:\.isWhitespace).joined(separator:" ")
                if !line.isEmpty, line != lines.last { lines.append(String(line.prefix(400))) }
                if lines.reduce(0, { $0+$1.count }) >= 1200 { break }
            } else if (CFEqual(element,root.element) || [kAXGroupRole,"AXHeading","AXList","AXListItem","AXParagraph",
                        "AXArticle","AXSection","AXLandmarkRegion"].contains(role)),
                      let children = data[kAXChildrenAttribute] as? [AXUIElement] {
                pending.append(contentsOf:children.prefix(96).reversed())
            }
        }
        return String(lines.joined(separator:" · ").prefix(1200))
    }

    static func document(pid: pid_t, readText: Bool) throws -> Document? {
        guard let root = try webRoot(pid) else { return nil }
        return try scanDocument(root,pid:pid,readText:readText,mayRetry:true)
    }

    private static func scanDocument(_ root: WebRoot, pid:pid_t, readText:Bool, mayRetry:Bool) throws -> Document {
        let title = webName(try attributes(root.element,[kAXTitleAttribute,kAXDescriptionAttribute]))
        let items = attribute(root.element,"AXLinkUIElements") as? [AXUIElement]
        var links = [DocumentLink]()
        let end = ContinuousClock.now + .milliseconds(320)
        var partial = items == nil || (items?.count ?? 0) > 512
        for node in (items ?? []).prefix(512) {
            try Task.checkCancellation()
            if ContinuousClock.now >= end { partial = true; break }
            AXUIElementSetMessagingTimeout(node,0.08)
            guard let data = try? attributes(node,[kAXRoleAttribute,kAXTitleAttribute,kAXDescriptionAttribute,
                    kAXURLAttribute,kAXEnabledAttribute,kAXPositionAttribute,kAXSizeAttribute]) else {
                partial = true
                continue
            }
            guard data[kAXRoleAttribute] as? String == "AXLink", data[kAXEnabledAttribute] as? Bool != false,
                  let link = data[kAXURLAttribute] as? URL, publicLocation(link) != nil,
                  let box = frame(from:data), box.width > 2, box.height > 2 else { continue }
            let name = webName(data)
            guard !name.isEmpty, name.count <= 180, !name.unicodeScalars.contains(where:{ $0.properties.generalCategory == .format || CharacterSet.controlCharacters.contains($0) }) else { continue }
            let center = CGPoint(x:box.midX,y:box.midY)
            let offset = CGPoint(x:center.x-root.window.bounds.minX,y:center.y-root.window.bounds.minY)
            let position: Position? = root.viewport.contains(box) && root.view.contains(box) ? .window(id:root.window.id,pid:pid,offset:offset) : nil
            links.append(DocumentLink(identity:AXIdentity(node),name:name,destination:link,position:position))
        }
        let excerpt = readText ? try webExcerpt(root) : ""
        guard let current = try webRoot(pid), current.id == root.id else { throw Failure.windowNotFound }
        if current.view != root.view || current.viewport != root.viewport {
            // The page is still the same. Re-read once on panel movement
            // instead of reporting a missing owner or trusting stale geometry.
            guard mayRetry else { throw Failure.actionUnavailable("The view is still changing. Nothing clicked.") }
            try Task.checkCancellation()
            return try scanDocument(current,pid:pid,readText:readText,mayRetry:false)
        }
        return Document(id:root.id,title:String(title.prefix(220)),links:links,partial:partial,excerpt:excerpt)
    }

    static func documentID(pid: pid_t) throws -> DocumentID? { try webRoot(pid)?.id }

    static func safeNavigation(from source: URL, to target: URL, allowReselect: Bool = false) -> Bool {
        guard source.scheme == "https", target.scheme == "https", let host = source.host,
              host == target.host, source.port == target.port, source.user == nil, source.password == nil,
              target.user == nil, target.password == nil, target.query == nil, target.fragment == nil,
              allowReselect || source != target, let path = URLComponents(url:target,resolvingAgainstBaseURL:false)?.percentEncodedPath,
              !path.contains("%"), !path.contains("//"), !path.contains("\\") else { return false }
        let effects: Set<Substring> = ["delete","remove","logout","signout","unsubscribe","buy","purchase","checkout",
            "pay","send","submit","publish","confirm","download","install","authorize","revoke","accept","reject","merge"]
        return effects.isDisjoint(with:path.lowercased().split(whereSeparator:{ !$0.isLetter }))
    }

    // Re-resolve the exact link, including its document and parent, before
    // dispatch. One press at most. A postcondition failure never retries it.
    static func followLink(in source: DocumentID, target: DocumentLink) throws {
        let pid = source.surface.pid
        let stale = Failure.actionUnavailable("The page or link changed. Nothing clicked.")
        func active() -> Bool {
            !Task.isCancelled && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid &&
                attribute(timed(AXUIElementCreateApplication(pid)),kAXFrontmostAttribute) as? Bool == true
        }
        guard safeNavigation(from:source.address,to:target.destination,allowReselect:true), active(),
              let root = try webRoot(pid), root.id == source, let position = target.position,
              let point = position.point(in:source.surface.id,owner:pid,bounds:root.window.bounds),
              root.viewport.contains(point) else { throw stale }
        let hit = try hitTest(at:point,in:root.window,windows:windows())
        guard AXIdentity(hit.window) == source.window,
              let area = firstMatch(in:hit,where:{ attribute($0,kAXRoleAttribute) as? String == "AXWebArea" ? $0 : nil }),
              CFEqual(area,root.element),
              let link = firstMatch(in:hit,where:{ attribute($0,kAXRoleAttribute) as? String == "AXLink" ? $0 : nil }),
              AXIdentity(link) == target.identity,
              webName(try attributes(link,[kAXTitleAttribute,kAXDescriptionAttribute])) == target.name else { throw stale }
        _ = try press((link,hit.window),expectedRole:"AXLink",expectedTitle:nil,link:target.destination) {
            try revalidate(hit,in:root.window,isEnabled:active)
            guard let box = try frame(of:link), root.viewport.contains(box),
                  exposure(pid:pid,bounds:root.window.bounds,id:source.surface.id)?.contains(box) == true,
                  try focusedIdentity(pid:pid) == source.window,
                  attribute(area,kAXURLAttribute) as? URL == source.address, active() else { throw stale }
        }
    }
}

// General voice typing is scoped to the current insertion point. A proposal
// carries a fingerprint, never the contents of the editor or the clipboard.
extension AgentPointer {
    struct EditorTarget: Equatable {
        let surface: WindowKey
        let window, field: AXIdentity
        let point: CGPoint
        let caret: Int
        let fingerprint: Int
        let pasteOnly: Bool
        var position: Position { .screen(point,surface:surface) }
    }

    private struct EditorScan {
        let target: EditorTarget
        let field: AXUIElement
        let value: String
        let insert: Bool
    }

    private static func editorScan(pid:pid_t) throws -> EditorScan {
        guard AXIsProcessTrusted() else { throw Failure.accessibilityRequired }
        let app = timed(AXUIElementCreateApplication(pid))
        let focus = try focusedWindow(in:app,pid:pid)
        guard let field = elementAttribute(app,kAXFocusedUIElementAttribute),
              let owner = elementAttribute(field,kAXWindowAttribute), CFEqual(focus,owner),
              let role = attribute(field,kAXRoleAttribute) as? String,
              [kAXTextFieldRole,kAXTextAreaRole,kAXComboBoxRole].contains(role),
              attribute(field,kAXFocusedAttribute) as? Bool == true,
              attribute(field,kAXEnabledAttribute) as? Bool != false else { throw Failure.actionUnavailable("Click in a visible editable field first. Nothing typed.") }
        switch readAttribute(field,kAXSubroleAttribute) {
        case .failed: throw Failure.actionUnavailable("I couldn’t verify the editor’s privacy settings.")
        case .value(let role) where role as? String == kAXSecureTextFieldSubrole:
            throw Failure.actionUnavailable("Secure fields are excluded from voice typing.")
        default: break
        }
        guard attribute(field,"AXIdentifier") as? String != "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD" else {
            throw Failure.actionUnavailable("Say “type” followed by the text and “in the address bar”.")
        }
        let stack = windows()
        guard let bounds = try frame(of:focus), let rect = try frame(of:field), !rect.isEmpty,
              let window = stack.first(where:{ $0.pid == pid && $0.layer == 0 && $0.matches(bounds) }),
              let view = exposure(pid:pid,bounds:bounds,id:window.id) else { throw Failure.actionUnavailable("The editor is not in a visible window.") }
        var range = CFRange()
        let selection = attribute(field,kAXSelectedTextRangeAttribute)
        let hasRange = selection.map {
            CFGetTypeID($0) == AXValueGetTypeID() && AXValueGetValue($0 as! AXValue,.cfRange,&range)
        } ?? false
        guard !hasRange || (range.length == 0 && range.location >= 0) else {
            throw Failure.actionUnavailable("Text is selected. Place the caret where you want to type.")
        }
        // Long documents can extend far beyond the viewport. Prefer the
        // insertion point over the frame, and hit-test against the field.
        var visible = rect
        var caretBox: CFTypeRef?
        if hasRange, let selection,
           AXUIElementCopyParameterizedAttributeValue(field,kAXBoundsForRangeParameterizedAttribute as CFString,
                                                      selection,&caretBox) == .success,
           let caretBox, CFGetTypeID(caretBox) == AXValueGetTypeID() {
            var box = CGRect.zero
            if AXValueGetValue(caretBox as! AXValue,.cgRect,&box), box.height > 0 {
                box.size.width = max(1,box.width)
                // Some AppKit editors report the line immediately above
                // their top edge for a zero-length first-line range.
                if abs(box.maxY - rect.minY) < 0.5 && view.contains(rect) {
                    var inView = CFRange()
                    if let rangeValue = attribute(field,kAXVisibleCharacterRangeAttribute),
                       CFGetTypeID(rangeValue) == AXValueGetTypeID(),
                       AXValueGetValue(rangeValue as! AXValue,.cfRange,&inView),
                       inView.location == 0, range.location <= inView.length {
                        box.origin.y = rect.minY
                    }
                }
                visible = box
            }
        }
        let point = CGPoint(x:visible.midX,y:visible.midY)
        guard view.contains(visible), rect.contains(point) else { throw Failure.actionUnavailable("The insertion point is out of view.") }
        let hit = try hitTest(at:point,in:window,windows:stack)
        guard firstMatch(in:hit,where:{ CFEqual($0,field) ? true : nil }) == true else { throw Failure.actionUnavailable("The insertion point is covered.") }
        func writable(_ key:String) -> Bool {
            var flag = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(field,key as CFString,&flag) == .success && flag.boolValue
        }
        if !writable(kAXValueAttribute) {
            // Terminals often expose the viewport as a read-only text
            // area. Never fetch its scrollback to compose a proposed paste.
            guard role == kAXTextAreaRole else {
                throw Failure.actionUnavailable("This field doesn’t allow editing.")
            }
            let length = attribute(field,kAXNumberOfCharactersAttribute) as? Int ?? -1
            let target = EditorTarget(surface:window.key,window:AXIdentity(focus),field:AXIdentity(field),
                point:point,caret:range.location,fingerprint:length,pasteOnly:true)
            return .init(target:target,field:field,value:"",insert:false)
        }
        guard let value = attribute(field,kAXValueAttribute) as? String,
              value.utf8.count < 262144 else { throw Failure.actionUnavailable("This editor doesn’t expose writable text to Accessibility.") }
        let insert = hasRange && writable(kAXSelectedTextAttribute)
        guard value.isEmpty || insert, range.location <= value.utf16.count else {
            throw Failure.actionUnavailable("I can’t safely insert into this draft. Nothing changed.")
        }
        let target = EditorTarget(surface:window.key,window:AXIdentity(focus),field:AXIdentity(field),point:point,
                                  caret:range.location,fingerprint:value.hashValue,pasteOnly:false)
        return .init(target:target,field:field,value:value,insert:insert)
    }

    static func focusedEditor(pid:pid_t) throws -> EditorTarget { try editorScan(pid:pid).target }

    static func typeInEditor(_ target:EditorTarget, text:String) throws {
        let pid = target.surface.pid
        let changed = Failure.actionUnavailable("The app, editor, or insertion point changed. Nothing typed.")
        func current() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
        guard current(), !target.pasteOnly, !text.isEmpty, text.utf8.count <= 2048,
              text.rangeOfCharacter(from:.controlCharacters.union(.newlines)) == nil else { throw changed }
        let scan = try editorScan(pid:pid)
        let app = timed(AXUIElementCreateApplication(pid))
        guard scan.target == target, let focused = elementAttribute(app,kAXFocusedUIElementAttribute),
              CFEqual(focused,scan.field), attribute(scan.field,kAXValueAttribute) as? String == scan.value,
              current() else { throw changed }
        let expected = (scan.value as NSString).replacingCharacters(in:NSRange(location:target.caret,length:0),with:text)
        let key = scan.insert ? kAXSelectedTextAttribute : kAXValueAttribute
        try Task.checkCancellation()
        let status = AXUIElementSetAttributeValue(scan.field,key as CFString,text as CFString)
        guard status == .success else { throw Failure.actionFailed(status) }
        guard attribute(scan.field,kAXValueAttribute) as? String == expected else {
            throw Failure.actionUnavailable("The editor didn’t confirm the exact insertion. Check it before retrying.")
        }
    }
}

// Native browser input has no global keystroke or clipboard fallback.
// Only the dispatching scan provides a writable AX element.
extension AgentPointer {
    struct SearchTarget: Equatable {
        let document: DocumentID
        let address: Bool
        let field: AXIdentity
        let bounds: CGRect
        let submit: AXIdentity?
        var position: Position { .screen(CGPoint(x:bounds.midX,y:bounds.midY),surface:document.surface) }
    }
    private struct SearchScan {
        let target: SearchTarget
        let input: AXUIElement
        let button: AXUIElement?
    }

    static func addressFocused(pid:pid_t) -> Bool {
        guard let field = elementAttribute(timed(AXUIElementCreateApplication(pid)),kAXFocusedUIElementAttribute) else { return false }
        return attribute(field,"AXIdentifier") as? String == "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD"
    }

    private static func inputRoot(_ pid:pid_t, address:Bool) throws -> WebRoot? {
        if !address { return try webRoot(pid) }
        // The address bar belongs to browser chrome. An empty or private
        // start tab has no HTTP document, and still has a real toolbar.
        let focus = try focusedWindow(in:timed(AXUIElementCreateApplication(pid)),pid:pid)
        let stack = windows()
        guard let bounds = try frame(of:focus),
              let window = stack.first(where: { $0.pid == pid && $0.layer == 0 && $0.matches(bounds) }),
              WindowBinding.isCurrent(window.surface,among:stack.map(\.surface)),
              let view = exposure(pid:pid,bounds:bounds,id:window.id), !view.regions.isEmpty else { return nil }
        let doc = try? webRoot(pid)
        if let doc, doc.id.window == AXIdentity(focus), doc.id.surface == window.key { return doc }
        let tabs = try? observeTabs(pid:pid)
        let selected = tabs?.tabs.filter(\.selected) ?? []
        if let tabs, !tabs.tabs.isEmpty {
            guard tabs.focusedIdentity == AXIdentity(focus), selected.count == 1 else { throw Failure.windowNotFound }
        }
        let id = DocumentID(window:AXIdentity(focus),surface:window.key,area:selected.first?.identity ?? AXIdentity(focus),
                            address:URL(string:"about:blank")!)
        return WebRoot(window:window,element:focus,id:id,viewport:bounds,view:view)
    }

    private static func scanSearch(pid: pid_t, address: Bool) throws -> SearchScan {
        guard let root = try inputRoot(pid,address:address) else {
            throw Failure.actionUnavailable("I couldn’t verify the active web page.")
        }
        let window = try focusedWindow(in:timed(AXUIElementCreateApplication(pid)),pid:pid)
        guard AXIdentity(window) == root.id.window else { throw Failure.windowNotFound }
        let visible = address ? root.window.bounds : root.viewport
        let start = ContinuousClock.now
        var queue: [(AXUIElement,Bool,Int?)] = [(address ? window : root.element,false,nil)]
        var cursor = 0
        var fields = [(AXUIElement,CGRect,Int?)]()
        var buttons = [(AXUIElement,CGRect,Int?)]()
        let names = [kAXRoleAttribute,kAXSubroleAttribute,kAXPositionAttribute,kAXSizeAttribute,
                     kAXChildrenAttribute,kAXEnabledAttribute]
        let incomplete = Failure.actionUnavailable("The search controls are still loading. Nothing typed.")
        while cursor < queue.count {
            try Task.checkCancellation()
            guard start.duration(to:.now) < .milliseconds(360) else { throw incomplete }
            let (item,toolbar,landmark) = queue[cursor]
            cursor += 1
            AXUIElementSetMessagingTimeout(item,0.08)
            guard let props = try? attributes(item,names), let role = props[kAXRoleAttribute] as? String else { throw incomplete }
            if role == "AXWebArea" && (address || !CFEqual(item,root.element)) { continue }
            if ["AXSheet","AXDialog","AXTextArea","AXMenu","AXTabGroup"].contains(role) { continue }
            let rect = frame(from:props)
            if let rect, !rect.isEmpty, !visible.intersects(rect), role == kAXScrollAreaRole { continue }
            let isField = role == kAXTextFieldRole || role == kAXComboBoxRole
            let isButton = role == kAXButtonRole
            if isField || isButton {
                guard let rect, !rect.isEmpty, visible.contains(rect), root.view.contains(rect),
                      props[kAXEnabledAttribute] as? Bool != false,
                      props[kAXSubroleAttribute] as? String != kAXSecureTextFieldSubrole else { continue }
                if address {
                    guard toolbar, isField,
                          attribute(item,"AXIdentifier") as? String == "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD" else { continue }
                    fields.append((item,rect,nil))
                } else {
                    let labels = try attributes(item,[kAXTitleAttribute,kAXDescriptionAttribute,kAXPlaceholderValueAttribute])
                    let terms = labels.values.compactMap { ($0 as? String)?.lowercased().trimmingCharacters(in:.whitespacesAndNewlines) }
                    let isSearch = terms.contains { ["search","search field","search box","search input","search button"].contains($0) }
                    // Search landmarks group controls even when a site uses a
                    // long prompt and inserts other buttons beside the field.
                    let namedInSearch = landmark != nil && terms.contains { $0.hasPrefix("search ") }
                    if isField, isSearch || namedInSearch || props[kAXSubroleAttribute] as? String == "AXSearchField" {
                        fields.append((item,rect,landmark))
                    } else if isButton, isSearch { buttons.append((item,rect,landmark)) }
                }
                continue
            }
            guard let kids = props[kAXChildrenAttribute] as? [AXUIElement] else { continue }
            // Prune whole offscreen result containers but never discard
            // visible siblings in order to manufacture a unique match.
            if let rect, !rect.isEmpty, !visible.intersects(rect), role == kAXGroupRole { continue }
            guard queue.count + kids.count <= 1500 else { throw incomplete }
            let group = props[kAXSubroleAttribute] as? String == "AXLandmarkSearch" ? cursor : landmark
            for child in kids { queue.append((child,toolbar || role == kAXToolbarRole,group)) }
        }
        guard fields.count == 1, let (field,box,group) = fields.first else {
            if fields.count > 1 { throw Failure.actionUnavailable("More than one search field is visible. Nothing typed.") }
            throw Failure.actionUnavailable(address ? "No visible browser address bar." : "No visible search field on this page.")
        }
        let nearby = buttons.filter { _,r,owner in
            group == owner && abs(r.midY-box.midY) <= max(8,box.height/2) && r.midX >= box.maxX-2 &&
                (group != nil || r.minX <= box.maxX+48)
        }
        let submit = nearby.count == 1 ? nearby[0].0 : nil
        return SearchScan(target:.init(document:root.id,address:address,field:AXIdentity(field),
                          bounds:box,submit:submit.map(AXIdentity.init)),input:field,button:submit)
    }

    static func searchTarget(pid:pid_t, address:Bool) throws -> SearchTarget {
        try scanSearch(pid:pid,address:address).target
    }

    static func fillSearch(_ target:SearchTarget, text:String, submit:Bool) throws -> Bool {
        try writeSearch(target,text:text,submit:submit,authorized:{
            NSWorkspace.shared.frontmostApplication?.processIdentifier == target.document.surface.pid
        })
    }

    private static func writeSearch(_ target:SearchTarget,text:String,submit:Bool,authorized:()->Bool) throws -> Bool {
        let pid = target.document.surface.pid
        let changed = Failure.actionUnavailable("The page or search field changed. Nothing submitted.")
        guard authorized(), !text.isEmpty, text.count <= 88, !submit || !target.address else { throw changed }
        let scan = try scanSearch(pid:pid,address:target.address)
        guard scan.target == target else { throw changed }
        func check(_ item:AXUIElement) throws {
            try Task.checkCancellation()
            guard authorized(), let root = try inputRoot(pid,address:target.address), root.id == target.document,
                  let rect = try frame(of:item), root.view.contains(rect),
                  (target.address || root.viewport.contains(rect)),
                  attribute(item,kAXEnabledAttribute) as? Bool != false,
                  let owner = elementAttribute(item,kAXWindowAttribute), AXIdentity(owner) == target.document.window else { throw changed }
            let point = CGPoint(x:rect.midX,y:rect.midY)
            let hit = try hitTest(at:point,in:root.window,windows:windows())
            guard firstMatch(in:hit,where:{ CFEqual($0,item) ? true : nil }) == true else { throw changed }
        }
        let field = scan.input
        try check(field)
        var writable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(field,kAXValueAttribute as CFString,&writable) == .success,
              writable.boolValue, let old = attribute(field,kAXValueAttribute) as? String else {
            throw Failure.actionUnavailable("The browser does not allow editing this field.")
        }
        let url = target.document.address
        func safeOriginal(_ value:String) -> Bool {
            if value == text { return true }
            if value.isEmpty { return true }
            guard target.address, let host = url.host else { return false }
            return [url.absoluteString,host,host.hasPrefix("www.") ? String(host.dropFirst(4)) : host,
                    url.absoluteString.replacingOccurrences(of:#"^https?://"#,with:"",options:.regularExpression)].contains(value)
        }
        guard safeOriginal(old) else {
            throw Failure.actionUnavailable("There’s already text in the field. I left it unchanged.")
        }
        if old != text {
            if attribute(field,kAXFocusedAttribute) as? Bool != true {
                let status = AXUIElementSetAttributeValue(field,kAXFocusedAttribute as CFString,kCFBooleanTrue)
                guard status == .success else { throw Failure.actionFailed(status) }
            }
            try check(field)
            guard let current = attribute(field,kAXValueAttribute) as? String, safeOriginal(current),
                  attribute(field,kAXFocusedAttribute) as? Bool == true, authorized() else { throw changed }
            try Task.checkCancellation()
            let status = AXUIElementSetAttributeValue(field,kAXValueAttribute as CFString,text as CFString)
            guard status == .success else { throw Failure.actionFailed(status) }
        }
        guard attribute(field,kAXValueAttribute) as? String == text else {
            throw Failure.actionUnavailable("The browser didn’t confirm the text. Nothing submitted.")
        }
        guard submit, let button = scan.button else { return false }
        try check(button)
        guard attribute(field,kAXValueAttribute) as? String == text, authorized() else { throw changed }
        try Task.checkCancellation()
        let pressed = AXUIElementPerformAction(button,kAXPressAction as CFString)
        guard pressed == .success else { throw Failure.actionFailed(pressed) }
        return true
    }
}

// Local voice scrolling shares the window-relative AX implementation used
// by REST. Store evidence only, never a writable scrollbar across turns.
extension AgentPointer {
    struct ScrollTarget {
        let window: AXIdentity
        let surface: WindowKey
        let bar: AXIdentity
        let document: DocumentID?
        let title: Int?
        let offset: CGPoint
        let value: Double
        let step: Double
    }

    private static func scrollContext(pid:pid_t,webOnly:Bool) throws -> (ScrollTarget,Window,Hit,AXUIElement) {
        guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              AXIsProcessTrusted() else { throw Failure.stopped }
        let focus = try focusedWindow(in:timed(AXUIElementCreateApplication(pid)),pid:pid)
        let stack = windows()
        guard let bounds = try frame(of:focus),
              let surface = stack.first(where:{ $0.layer == 0 && $0.pid == pid && $0.matches(bounds) }) else {
            throw Failure.windowNotFound
        }
        let root = try webRoot(pid)
        guard !webOnly || root != nil else { throw Failure.actionUnavailable("Bring the browser page forward to scroll it.") }
        let region = root?.viewport ?? bounds
        let point = CGPoint(x:region.midX,y:region.midY)
        guard exposure(pid:pid,bounds:bounds,id:surface.id)?.regions.contains(where:{ $0.contains(point) }) == true else {
            throw Failure.actionUnavailable("Bring the scroll area into view first.")
        }
        let actual = try hitTest(at:point,in:surface,windows:stack)
        guard CFEqual(actual.window,focus) else { throw Failure.windowNotFound }
        // Start at the document, not a nested editor or code block under the pointer.
        let hit:Hit = (root?.element ?? actual.element,focus)
        guard let bar = firstMatch(in:hit,where:{ elementAttribute($0,kAXVerticalScrollBarAttribute) }),
              let value = attribute(bar,kAXValueAttribute) as? Double, value.isFinite else {
            throw Failure.actionUnavailable("The foreground window has no accessible vertical scroll bar here.")
        }
        var step = 0.12
        if let root, let full = try frame(of:root.element), full.height > region.height {
            step = min(1,0.80*region.height/(full.height-region.height))
        }
        let target = ScrollTarget(window:AXIdentity(focus),surface:surface.key,bar:AXIdentity(bar),document:root?.id,
                                  title:(attribute(focus,kAXTitleAttribute) as? String)?.hashValue,
                                  offset:CGPoint(x:point.x-bounds.minX,y:point.y-bounds.minY),value:value,step:step)
        return (target,surface,hit,bar)
    }

    static func scrollTarget(pid:pid_t,webOnly:Bool) throws -> ScrollTarget {
        try scrollContext(pid:pid,webOnly:webOnly).0
    }

    func scrollFocused(_ expected:ScrollTarget, down:Bool, edge:Bool) throws -> Bool {
        let pid = expected.surface.pid
        let (fresh,window,hit,bar) = try Self.scrollContext(pid:pid,webOnly:expected.document != nil)
        let changed = Failure.actionUnavailable("The window or its scroll position changed. Nothing scrolled.")
        guard expected.surface == fresh.surface, expected.window == fresh.window, expected.title == fresh.title,
              expected.document == fresh.document, expected.bar == fresh.bar, expected.value == fresh.value else { throw changed }
        let fraction = (down ? -1.0 : 1.0) * (edge ? 1 : fresh.step)
        let (before,requested) = try Self.scroll(hit,axis:.vertical,fraction:fraction) {
            try Self.revalidate(hit,in:window,isEnabled:{ !Task.isCancelled && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid })
            guard try Self.focusedIdentity(pid:pid) == expected.window,
                  let current = Self.firstMatch(in:hit,where:{ Self.elementAttribute($0,kAXVerticalScrollBarAttribute) }),
                  CFEqual(current,bar), Self.attribute(current,kAXValueAttribute) as? Double == fresh.value,
                  fresh.document == nil || Self.attribute(hit.element,kAXURLAttribute) as? URL == fresh.document?.address
            else { throw changed }
        }
        let position = Position.window(id:window.id,pid:pid,offset:fresh.offset)
        if before == requested { publish(position,activity:.limit); return false }
        for _ in 0..<10 {
            try Task.checkCancellation()
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  try Self.focusedIdentity(pid:pid) == expected.window else { break }
            if let actual = Self.attribute(bar,kAXValueAttribute) as? Double,
               down ? actual > before : actual < before,
               fresh.document == nil || Self.attribute(hit.element,kAXURLAttribute) as? URL == fresh.document?.address {
                publish(position,activity:down ? .down:.up)
                return true
            }
            usleep(25_000)
        }
        throw Failure.actionUnavailable("Sent one scroll. I couldn’t verify movement in that window.")
    }
}
