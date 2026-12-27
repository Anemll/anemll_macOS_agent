import ApplicationServices
import Foundation

enum AutomationInput: String {
    case click
    case doubleClick = "double_click"
    case rightClick = "right_click"
    case move
    case scroll
    case type
    case focus
    case inspectWindow = "inspect_window"
    case clickWindow = "click_window"
    case scrollWindow = "scroll_window"
    case setTextWindow = "set_text_window"

    struct Failure: Error {
        let status: Int
        let code: String
        let detail: String

        init(_ status: Int, _ code: String, _ detail: String) {
            self.status = status
            self.code = code
            self.detail = detail
        }

        static func badRequest(_ detail: String) -> Failure {
            Failure(400, "bad_request", detail)
        }

        static let systemLocked = Failure(403, "system_input_disabled", "System mouse and keyboard input is disabled in the host.")

        var payload: [String: Any] {
            ["ok": false, "error": code, "detail": detail]
        }
    }

    struct WindowTarget {
        let id: CGWindowID?
        let pid: pid_t?
        let app: String?
        let title: String?

        var hasSelector: Bool { id != nil || pid != nil || app != nil || title != nil }

        init(_ args: [String: Any], required: Bool = true) throws {
            id = AutomationInput.number(args["window_id"]).flatMap(CGWindowID.init(exactly:))
            pid = AutomationInput.number(args["pid"]).flatMap(pid_t.init(exactly:))
            app = args["app"] as? String
            title = args["title"] as? String
            if args["window_id"] != nil && (id == nil || id == kCGNullWindowID) {
                throw Failure.badRequest("window_id must be a positive window ID.")
            }
            if args["pid"] != nil && (pid ?? 0) <= 0 {
                throw Failure.badRequest("pid must be a positive process ID.")
            }
            if args["app"] != nil && app?.isEmpty != false || args["title"] != nil && title?.isEmpty != false {
                throw Failure.badRequest("app and title must be non-empty strings when supplied.")
            }
            if required && !hasSelector {
                throw Failure.badRequest("Expected at least one of window_id, pid, app, and title.")
            }
        }
    }

    init?(toolName: String) {
        guard toolName.hasPrefix("anemll_") else { return nil }
        let name = String(toolName.dropFirst("anemll_".count))
        self.init(rawValue: name == "focus_window" ? "focus" : name)
    }

    func perform(
        _ args: [String: Any], agentPointer: AgentPointer,
        systemInputAllowed: () -> Bool = { false }, isEnabled: () -> Bool
    ) throws -> [String: Any] {
        guard isEnabled() else { throw Failure(503, "server_stopped", "The server stopped before the input could run.") }
        if self == .inspectWindow {
            guard args.keys.allSatisfy({ ["window_id", "pid", "title", "expected_url", "page_only"].contains($0) }),
                  args["page_only"] == nil || args["page_only"] is Bool else {
                throw Failure.badRequest("Inspect accepts a window_id, pid, title, expected_url and page_only.")
            }
        }
        if let expected = args["expected_value"], self != .setTextWindow || !(expected is String) {
            throw Failure.badRequest("expected_value requires set_text_window and a string.")
        }
        if args["pointer"] == nil || args["pointer"] as? String == "agent" {
            return try performAgent(args, pointer: agentPointer, isEnabled: isEnabled)
        }
        guard args["pointer"] as? String == "system" else {
            throw Failure.badRequest("pointer must be system or agent.")
        }
        guard systemInputAllowed() else { throw Failure.systemLocked }
        // Only an explicit system request with local consent may reach CGEvent posting.
        func checkAccess() throws {
            guard isEnabled(), systemInputAllowed() else { throw Failure.systemLocked }
            try requirePostAccess()
        }
        if args["unit"] != nil && args["unit"] as? String != "pixels" {
            throw Failure.badRequest("Use agent input for fractional scrolling.")
        }
        if args["expected_role"] != nil || args["expected_title"] != nil || args["link_url"] != nil {
            throw Failure.badRequest("Control expectations require agent input.")
        }

        switch self {
        case .inspectWindow:
            throw Failure.badRequest("Inspection does not use system input.")
        case .focus, .clickWindow, .scrollWindow:
            return try performWindow(args, checkAccess: checkAccess)
        case .setTextWindow:
            throw Failure.badRequest("set_text_window uses the agent pointer.")
        case .type:
            let text = try Self.text(args)
            try checkAccess()
            let success = ScreenAndInput.type(text: text, shouldContinue: { isEnabled() && systemInputAllowed() })
            if !isEnabled() { throw Failure(503, "server_stopped", "Typing stopped when the server stopped.") }
            guard systemInputAllowed() else { throw Failure.systemLocked }
            return try posted(success)
        case .scroll:
            guard args["capture_id"] == nil else {
                throw Failure.badRequest("Window capture_id requires scroll_window.")
            }
            let delta = try scrollDelta(args)
            let point: CGPoint?
            if args["x"] != nil || args["y"] != nil || args["screenshot_id"] != nil {
                point = try screenPoint(args)
            } else {
                point = nil
            }
            if let point {
                try checkAccess()
                _ = try posted(ScreenAndInput.move(to: point))
            }
            try checkAccess()
            return try posted(ScreenAndInput.scroll(dx: delta.x, dy: delta.y), extra: ["dx": delta.requestedX, "dy": delta.requestedY])
        case .click, .doubleClick, .rightClick, .move:
            let point = try screenPoint(args)
            try checkAccess()
            let success: Bool
            switch self {
            case .doubleClick: success = ScreenAndInput.doubleClick(at: point)
            case .rightClick: success = ScreenAndInput.click(at: point, button: .right)
            case .move: success = ScreenAndInput.move(to: point)
            default: success = ScreenAndInput.click(at: point)
            }
            return try posted(success)
        }
    }

    private func performWindow(_ args: [String: Any], checkAccess: () throws -> Void) throws -> [String: Any] {
        let window = try WindowTarget(args)
        let target = try windowOffset(args, for: window)
        let point: CGPoint
        var info: [String: Any]
        do {
            (point, info) = try ScreenAndInput.windowPoint(
                windowID: window.id, pid: target.pid, app: window.app, title: window.title,
                offset: target.point, expectedSize: target.size
            )
        } catch ScreenAndInput.Err.windowNotFound {
            throw Failure(404, "window_not_found", "No matching window is on screen.")
        } catch ScreenAndInput.Err.windowPointOutside {
            throw Failure.badRequest("The offsets must be inside the target window.")
        } catch ScreenAndInput.Err.windowChanged {
            throw Failure(409, "window_changed", "The window size has changed. Take a new window capture.")
        }

        switch self {
        case .clickWindow:
            try checkAccess()
            info["click_x"] = point.x
            info["click_y"] = point.y
            return try posted(ScreenAndInput.click(at: point), extra: info)
        case .scrollWindow:
            let delta = try scrollDelta(args)
            try checkAccess()
            info["cursor_x"] = point.x
            info["cursor_y"] = point.y
            info["dx"] = delta.requestedX
            info["dy"] = delta.requestedY
            _ = try posted(ScreenAndInput.move(to: point))
            try checkAccess()
            return try posted(ScreenAndInput.scroll(dx: delta.x, dy: delta.y), extra: info)
        default:
            try checkAccess()
            info["cursor_x"] = point.x
            info["cursor_y"] = point.y
            return try posted(ScreenAndInput.move(to: point), extra: info)
        }
    }

    private func performAgent(
        _ args: [String: Any], pointer: AgentPointer, isEnabled: () -> Bool
    ) throws -> [String: Any] {
        if self != .clickWindow && self != .click, args["expected_role"] != nil || args["expected_title"] != nil {
            throw Failure.badRequest("Control expectations apply to click or click_window.")
        }
        var link: URL?
        if let raw = args["link_url"] {
            guard self == .clickWindow, args["window_id"] != nil, args["pid"] != nil,
                  ["offset_x", "offset_y", "space", "capture_id"].allSatisfy({ args[$0] == nil }),
                  let text = raw as? String, let url = URL(string: text), url.scheme == "https",
                  url.host != nil, url.user == nil, url.password == nil else {
                throw Failure.badRequest("link_url requires an HTTPS URL, click_window, window_id and pid without offsets.")
            }
            link = url
        }
        let action: AgentPointer.Action
        switch self {
        case .inspectWindow:
            guard args["window_id"] != nil, args["pid"] != nil else {
                throw Failure.badRequest("Inspection requires window_id and pid.")
            }
            var expected: URL?
            if let raw = args["expected_url"] {
                guard let string = raw as? String, let url = URL(string: string), url.scheme == "https",
                      url.host != nil, url.user == nil, url.password == nil else {
                    throw Failure.badRequest("expected_url must be an HTTPS URL without credentials.")
                }
                expected = url
            }
            action = .inspect(pageOnly: args["page_only"] as? Bool ?? false, expected: expected)
        case .move, .focus:
            action = .move
        case .click, .clickWindow:
            action = .press(
                expectedRole: try expectedString(args, key: "expected_role"),
                expectedTitle: try expectedString(args, key: "expected_title"), link: link
            )
        case .scroll, .scrollWindow:
            guard args["unit"] as? String == "fraction",
                  let dx = Self.number(args["dx"] ?? 0), let dy = Self.number(args["dy"] ?? 0),
                  (dx == 0) != (dy == 0), abs(dx) <= 1, abs(dy) <= 1
            else {
                throw Failure.badRequest("Use unit=fraction and one nonzero dx or dy within -1 through 1.")
            }
            action = dx != 0 ? .scroll(.horizontal, fraction: dx) : .scroll(.vertical, fraction: dy)
        case .setTextWindow:
            action = .setText(try Self.text(args), expectedValue: args["expected_value"] as? String)
        case .type:
            throw Failure(409, "agent_action_unavailable", "Use set_text_window to edit an accessible field without typing into the user's focused app.")
        case .rightClick, .doubleClick:
            throw Failure(409, "agent_action_unavailable", "The agent supports a single Accessibility press. No mouse events were posted.")
        }

        do {
            if self == .move || self == .click || self == .scroll {
                guard ["window_id", "pid", "app", "title", "offset_x", "offset_y", "capture_id"].allSatisfy({ args[$0] == nil }) else {
                    throw Failure.badRequest("Use a window input endpoint for a window target.")
                }
                let reusePosition = self == .scroll && args["x"] == nil && args["y"] == nil && args["screenshot_id"] == nil
                return try pointer.performScreen(action, at: reusePosition ? nil : screenPoint(args), isEnabled: isEnabled)
            }
            guard args["x"] == nil && args["y"] == nil else {
                throw Failure.badRequest("Use offset_x and offset_y for window coordinates.")
            }
            let window = try WindowTarget(args)
            if self == .setTextWindow && window.id == nil {
                throw Failure.badRequest("Use window_id to address the text field.")
            }
            let target = try windowOffset(args, for: window)
            return try pointer.perform(
                action, windowID: window.id, expectedPID: target.pid, app: window.app, title: window.title, offset: target.point,
                expectedSize: target.size, isEnabled: isEnabled
            )
        } catch let failure as AgentPointer.Failure {
            let response = failure.response
            throw Failure(response.status, response.error, response.detail)
        } catch ScreenAndInput.Err.windowChanged {
            throw Failure(409, "window_changed", "The window size has changed. Take a new window capture.")
        }
    }

    private func screenPoint(_ args: [String: Any]) throws -> CGPoint {
        guard args["capture_id"] == nil else {
            throw Failure.badRequest("Window capture_id requires a window input endpoint.")
        }
        guard let x = Self.number(args["x"]), let y = Self.number(args["y"]) else {
            throw Failure.badRequest("Supply x and y as finite numbers.")
        }
        let space = ScreenAndInput.CoordinateSpace.parse(args["space"])
        let id: String?
        if let raw = args["screenshot_id"] {
            guard space == .imagePixels,
                  let text = raw as? String, let uuid = UUID(uuidString: text)
            else { throw Failure.badRequest("screenshot_id requires space=image_pixels and a screenshot UUID.") }
            id = uuid.uuidString
        } else {
            id = nil
        }
        guard let point = ScreenAndInput.screenPoint(from: CGPoint(x: x, y: y), space: space, screenshotID: id) else {
            throw Failure(409, "image_point_unavailable", "The point is outside the screenshot, or the screenshot is no longer available for this display.")
        }
        return point
    }

    private func offsets(_ args: [String: Any]) throws -> CGPoint? {
        guard args["offset_x"] != nil || args["offset_y"] != nil else { return nil }
        guard let x = Self.number(args["offset_x"]), let y = Self.number(args["offset_y"]) else {
            throw Failure.badRequest("Supply both offset_x and offset_y as finite numbers.")
        }
        return CGPoint(x: x, y: y)
    }

    private func windowOffset(
        _ args: [String: Any], for window: WindowTarget
    ) throws -> (point: CGPoint?, pid: pid_t?, size: CGSize?) {
        guard args["screenshot_id"] == nil else {
            throw Failure.badRequest("Use the window capture_id for a window input endpoint.")
        }
        let point = try offsets(args)
        let space = args["space"] as? String
        if args["capture_id"] == nil && (args["space"] == nil || space == "window_points") {
            return (point, window.pid, nil)
        }
        guard space == "image_pixels", let point,
              let raw = args["capture_id"] as? String, let captureID = UUID(uuidString: raw),
              let id = window.id, window.app == nil, window.title == nil
        else {
            throw Failure.badRequest("Window image pixels require both offsets, window_id, and capture_id with space=image_pixels.")
        }
        do {
            let capture = try ScreenAndInput.offsetFromCapture(captureID.uuidString, windowID: id, pid: window.pid, pixel: point)
            return (capture.offset, capture.pid, capture.size)
        } catch ScreenAndInput.Err.capturePointUnavailable {
            throw Failure(409, "capture_point_unavailable", "The point is outside the window image, or the capture no longer matches the target window.")
        }
    }

    private func expectedString(_ args: [String: Any], key: String) throws -> String? {
        guard let raw = args[key] else { return nil }
        guard let value = raw as? String, !value.isEmpty else {
            throw Failure.badRequest("\(key) must be a non-empty string.")
        }
        return value
    }

    private func scrollDelta(_ args: [String: Any]) throws -> (x: Int32, y: Int32, requestedX: Double, requestedY: Double) {
        guard let x = Self.number(args["dx"] ?? 0), let y = Self.number(args["dy"] ?? 0),
              let dx = Int32(exactly: x.rounded()), let dy = Int32(exactly: y.rounded()), dx != 0 || dy != 0
        else { throw Failure.badRequest("Supply a nonzero dx or dy within the signed 32-bit pixel range.") }
        return (dx, dy, x, y)
    }

    private func requirePostAccess() throws {
        guard CGPreflightPostEventAccess() else {
            throw Failure(403, "input_not_allowed", "Enable Accessibility for AnemllAgentHost.")
        }
    }

    private static func text(_ args: [String: Any]) throws -> String {
        guard let text = args["text"] as? String, text.utf16.count <= 100_000 else {
            throw Failure.badRequest("Expected text with at most 100,000 UTF-16 code units.")
        }
        return text
    }

    private func posted(_ success: Bool, extra: [String: Any] = [:]) throws -> [String: Any] {
        guard success else { throw Failure(500, "input_failed", "Could not create the requested input event.") }
        var result = extra
        result["ok"] = true
        result["pointer"] = "system"
        return result
    }

    static func number(_ raw: Any?) -> Double? {
        let value: Double
        if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            value = number.doubleValue
        } else if let string = raw as? String, let parsed = Double(string) {
            value = parsed
        } else {
            return nil
        }
        return value.isFinite ? value : nil
    }
}
