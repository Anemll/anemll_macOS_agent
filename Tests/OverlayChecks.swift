import AppKit
import ApplicationServices
import WebKit

/// Opt-in desktop smoke test. A separate process owns the only button we press.
@main @MainActor
struct OverlayChecks {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if CommandLine.arguments.count == 2 {
            let fixture = Fixture(title: CommandLine.arguments[1])
            withExtendedLifetime(fixture) { app.run() }
            return
        }
        Task {
            do {
                try await run()
                print("Overlay checks passed.")
                exit(0)
            } catch {
                print("Overlay checks failed: \(error)")
                exit(1)
            }
        }
        app.run()
    }

    typealias JSON = [String: Any]
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static func check(_ ok: Bool, _ message: String) throws {
        if !ok { throw Failure(message) }
    }

    static func wait(_ message: String, until condition: () -> Bool) async throws {
        for _ in 0..<40 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure(message)
    }

    static func run() async throws {
        try check(AXIsProcessTrusted() && CGPreflightScreenCaptureAccess(),
                  "This test requires an authorized local terminal with Accessibility and Screen Recording.")
        let fixture = Process()
        let title = "Probe " + UUID().uuidString.prefix(8)
        fixture.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        fixture.arguments = [title]
        try fixture.run()
        defer { if fixture.isRunning { fixture.terminate() } }

        let overlay = CursorOverlay()
        var indicator: AgentPointer.Activity?
        overlay.onActivity = { indicator = $0 }
        let port = UInt16.random(in: 49152...65535)
        let token = UUID().uuidString
        let server = LocalHTTPServer(bindHost: "127.0.0.1", port: port, bearerToken: token, pointer: overlay.pointer)
        try server.start()
        defer { server.stop(); overlay.stop() }

        @discardableResult
        func request(_ path: String, _ args: JSON? = nil, status: Int = 200,
                     credential: String? = nil) async throws -> JSON {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/\(path)")!)
            request.setValue("Bearer \(credential ?? token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 4
            if let args {
                request.httpMethod = "POST"
                request.httpBody = try JSONSerialization.data(withJSONObject: args)
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  let body = try JSONSerialization.jsonObject(with: data) as? JSON else { throw Failure("Invalid response") }
            try check(http.statusCode == status, "\(path) returned \(http.statusCode) \(body["detail"] ?? "")")
            return body
        }

        func tool(_ name: String, _ args: JSON, error: Bool = false) async throws {
            let response = try await request("mcp", ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                                    "params": ["name": "anemll_" + name, "arguments": args]])
            guard let result = response["result"] as? JSON, (result["isError"] as? Bool ?? false) == error else {
                throw Failure("Unexpected MCP result for \(name): \(response)")
            }
        }

        func target() -> JSON? {
            ScreenAndInput.listWindows().first { $0["pid"] as? Int == Int(fixture.processIdentifier) && $0["layer"] as? Int == 0 }
        }
        try await wait("Could not find the test window") { target()?["title"] as? String == title }
        guard let info = target(), let id = info["id"] as? Int,
              let frame = info["bounds"] as? [String: Double], let x = frame["x"], let y = frame["y"],
              let w = frame["w"], let h = frame["h"], let top = NSScreen.screens.first?.frame.maxY
        else { throw Failure("Missing window bounds") }
        let targetFrame = CGRect(x: x, y: top - y - h, width: w, height: h)
        let px = x + 120, py = y + h - 55
        let point: JSON = ["x": px, "y": py]
        let initialMouse = ScreenAndInput.mouseLocation()
        let initialApp = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let health = try await request("health")
        try check(health["default_pointer"] as? String == "agent" && health["system_input_allowed"] as? Bool == false,
                  "New session did not default to agent-only")
        try check(health["guarded_text"] as? Bool == true, "Missing guarded text capability")
        try check(health["guarded_links"] as? Bool == true, "Missing guarded links capability")
        try check(health["window_inspection"] as? Bool == true, "Missing inspection capability")
        try check(health["input_request_ids"] as? Bool == true, "Missing input request IDs")
        let listing = try await request("mcp", ["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        guard let tools = (listing["result"] as? JSON)?["tools"] as? [JSON] else { throw Failure("Missing MCP tools") }
        for name in ["move", "click", "scroll", "focus_window", "click_window", "scroll_window"] {
            let tool = tools.first { $0["name"] as? String == "anemll_" + name }
            let properties = (tool?["inputSchema"] as? JSON)?["properties"] as? JSON
            try check((properties?["pointer"] as? JSON)?["default"] as? String == "agent",
                      "Incorrect MCP pointer default for \(name)")
            try check(properties?["request_id"] != nil, "Missing request ID on \(name)")
        }
        func panel() -> NSWindow? {
            NSApp.windows.first { CGWindowID(exactly: $0.windowNumber) == ScreenAndInput.overlayWindowID && $0.isVisible }
        }
        func at(_ x: Double, _ y: Double) -> Bool {
            guard let f = panel()?.frame else { return false }
            let quartz = CGRect(x: f.minX, y: top - f.maxY, width: f.width, height: f.height)
            return quartz.contains(CGPoint(x: x, y: y)) &&
                overlay.pointer.snapshot().flatMap(AgentPointer.screenPoint(for:)) == CGPoint(x: x, y: y)
        }
        func stacked(_ frontToBack: [Int]) -> Bool {
            let stack = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [JSON] ?? []
            return stack.compactMap { $0[kCGWindowNumber as String] as? Int }.filter(frontToBack.contains) == frontToBack
        }
        let scope: JSON = ["window_id": id, "pid": Int(fixture.processIdentifier)]
        let wrongSite = try await request("inspect_window", scope.merging(["expected_url":"https://elsewhere.example/"]) { _,new in new })
        try check(wrongSite["matches_page"] as? Bool == false && wrongSite["controls"] == nil,
                  "Wrong site exposed page controls")
        let inspected = try await request("inspect_window", scope)
        let controls = inspected["controls"] as? [JSON] ?? []
        try check(inspected["page"] as? String == "https://catalog.example/library", "Unknown page location")
        try check(controls.contains { $0["label"] as? String == title && $0["pressable"] as? Bool == true },
                  "Missing native button")
        try check(controls.contains { $0["role"] as? String == "AXTextField" && $0["editable"] as? Bool == true },
                  "Missing editable field")
        try check(controls.contains { $0["role"] as? String == "AXLink" && $0["link"] as? String == "https://catalog.example/history" },
                  "Missing visible web link")
        try check(controls.contains { $0["label"] as? String == "Reserve" && $0["enabled"] as? Bool == false },
                  "Missing disabled web button")
        try check(!String(describing: inspected).contains("private-fixture") && !String(describing: inspected).contains("Original"),
                  "Leaked a query or field value")
        try await tool("inspect_window",scope)
        let reader = try server.issueGrant(name:"Test reader", scopes:[.metadata,.text])
        let viewer = try server.issueGrant(name:"Test image client", scopes:[.metadata,.pixels])
        let limited = try await request("inspect_window",scope,credential:reader.token)
        try check(limited["controls"] != nil && limited["page"] as? String == inspected["page"] as? String,
                  "Text grant could not inspect the fixture")
        try await request("inspect_window",scope,status:403,credential:viewer.token)
        try await request("click_window",scope,status:403,credential:reader.token)
        let ocr = scope.merging(["ocr":true,"max_dimension":1120,"resize_mode":"scale"]) { _,new in new }
        let pixels = scope.merging(["return_base64":true,"max_dimension":420]) { _,new in new }
        try await request("capture",ocr,status:403,credential:viewer.token)
        try await request("capture",pixels,status:403,credential:reader.token)
        let textOnly = try await request("capture",ocr,credential:reader.token)
        try check(textOnly["ocr"] != nil && textOnly["image_base64"] == nil && textOnly["path"] == nil &&
                  textOnly["total_ms"] != nil && textOnly["ocr_input_w"] != nil,
                  "Unexpected fields in the scoped OCR response")
        let imageOnly = try await request("capture",pixels,credential:viewer.token)
        try check(imageOnly["image_base64"] != nil && imageOnly["title"] == nil &&
                  imageOnly["ocr"] == nil && imageOnly["path"] == nil, "Unexpected image grant fields")
        server.revokeGrant(id:reader.grant.id)
        try await request("capture",ocr,status:401,credential:reader.token)
        try await request("health",credential:viewer.token)
        server.revokeGrant(id:viewer.grant.id)
        print("Verified scoped text, inline PNG, denied inputs and revocation on loopback.")
        try check(overlay.pointer.snapshot() == nil, "Inspection moved the virtual pointer")
        print("Verified native and web controls, page guard, disabled state and field privacy.")
        let readArgs: JSON = ["window_id": id, "pid": Int(fixture.processIdentifier), "ocr": true,
                              "save_to_file": false, "return_base64": false, "cursor": false]
        let capture = try await request("capture", readArgs)
        try await wait("A read did not show a scoped badge") {
            guard let frame = panel()?.frame else { return false }
            return targetFrame.contains(frame) && overlay.pointer.overlayInfo()["action"] as? String == "read"
        }
        let observed = try await request("mouse")
        let status = observed["overlay"] as? JSON
        try check(indicator == .read && observed["agent"] == nil && status?["state"] as? String == "visible" &&
                  status?["window_id"] as? Int == id && initialMouse == ScreenAndInput.mouseLocation(),
                  "A read changed the pointer or reported the wrong target")
        try check(capture["ocr"] != nil && capture["path"] == nil && capture["image_base64"] == nil, "Expected OCR only")
        let scrollArgs: JSON = ["window_id": id, "pid": Int(fixture.processIdentifier), "unit": "fraction",
                                "dy": -0.2, "offset_x": 120, "offset_y": h - 165]
        try await request("scroll_window", scrollArgs)
        try await wait("Missing scroll direction") { overlay.pointer.overlayInfo()["action"] as? String == "scroll_down" }
        let actionPoint = overlay.pointer.snapshot()
        let readStart = ContinuousClock.now
        try await tool("capture", readArgs)
        let readTime = readStart.duration(to: .now)
        let afterRead = overlay.pointer.overlayInfo()
        try check(indicator == .down && overlay.pointer.snapshot() == actionPoint &&
                  afterRead["action"] as? String == "scroll_down",
                  "A verification read displaced the scroll indicator after \(readTime) · \(afterRead)")
        // An in-memory read can finish before the 180 ms motion. Check the
        // logical action immediately and require the correct final placement.
        try await wait("The scroll indicator never arrived at the original action point") {
            indicator == .down && overlay.pointer.snapshot() == actionPoint &&
                overlay.pointer.overlayInfo()["action"] as? String == "scroll_down" && at(px, y + h - 165)
        }
        let scrollWidth = ("Agent · Scroll ↓" as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold)
        ]).width
        guard let scrollFrame = panel()?.frame else { throw Failure("Missing scroll panel") }
        try check(max(px - scrollFrame.minX, scrollFrame.maxX - px) >= ceil(scrollWidth) + 33,
                  "Full scroll label did not fit beside the pointer in an uncovered window")
        print("Verified window OCR, scroll direction and steady cursor through a verification read.")
        let move = try await request("move", point)
        try check(move["pointer"] as? String == "agent", "Default move used the wrong pointer")
        try await wait("Default move did not show a correctly aligned panel") { at(px, py) }
        guard let window = panel() else { throw Failure("No panel") }
        try check(window.ignoresMouseEvents && !window.canBecomeKey && !window.canBecomeMain && !window.isKeyWindow,
                  "The overlay could intercept input")
        try check(!ScreenAndInput.listWindows().contains { $0["id"] as? Int == window.windowNumber },
                  "Overlay appeared in the target list")

        try await request("move", ["pointer": "system", "x": px, "y": py], status: 403)
        try await request("type", ["text": ""], status: 409)
        try await tool("right_click", point, error: true)
        try await tool("move", ["pointer": "system", "x": px, "y": py], error: true)
        try check(initialMouse == ScreenAndInput.mouseLocation(), "REST move or a rejected request changed the physical cursor")
        try await tool("move", ["x": px + 30, "y": py + 10])
        try await wait("MCP move did not move the overlay") { at(px + 30, py + 10) }
        try check(initialMouse == ScreenAndInput.mouseLocation(), "MCP move changed the physical cursor")
        let targetArgs: JSON = ["window_id": id, "pid": Int(fixture.processIdentifier), "offset_x": 120, "offset_y": h - 55]
        let edit: JSON = ["window_id": id, "pid": Int(fixture.processIdentifier), "offset_x": 88, "offset_y": h - 90,
                          "expected_value": "Original", "text": "Changed"]
        let stale = edit.merging(["expected_value": "Outdated"]) { _, new in new }
        try await request("set_text_window", stale, status: 409)
        let once = edit.merging(["request_id": UUID().uuidString]) { _, new in new }
        let edited = try await request("set_text_window", once)
        try check(edited["action"] as? String == "AXSetValue", "Guarded field replacement failed")
        let replay = try await request("set_text_window", once)
        try check(edited["request_replay"] as? Bool == false && replay["request_replay"] as? Bool == true,
                  "The retry did not use the original result")
        try await tool("set_text_window", once)
        let conflict = try await request("set_text_window", once.merging(["text":"Different"]) { _, new in new }, status: 409)
        try check(conflict["error"] as? String == "request_id_conflict", "Conflicting retry was not rejected")
        try await request("set_text_window", edit, status: 409)
        try await request("focus", targetArgs)
        try await wait("Window focus did not position the overlay") { at(px, py) }
        try check(initialMouse == ScreenAndInput.mouseLocation(), "Window focus changed the physical cursor")
        try check(window.level == .normal && targetFrame.contains(window.frame), "Window overlay escaped its target")
        try await wait("Cursor is behind its target") { stacked([window.windowNumber, id]) }

        let edge = targetArgs.merging(["offset_x": w - 4, "offset_y": h - 4]) { _, new in new }
        try await request("focus", edge)
        try await wait("The arrow spilled over the lower-right corner") {
            at(x + w - 4, y + h - 4) && targetFrame.contains(window.frame) &&
                window.frame.maxX == targetFrame.maxX && window.frame.minY == targetFrame.minY
        }
        try await request("focus", targetArgs)
        try await wait("Did not return to the target") { at(px, py) }

        let cover = NSPanel(contentRect: NSRect(x: px + 15, y: targetFrame.minY, width: 190, height: 110),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        cover.title = "Other window"
        cover.hidesOnDeactivate = false
        cover.animationBehavior = .none
        cover.level = .normal
        cover.orderFrontRegardless()
        defer { cover.orderOut(nil) }
        try await wait("The badge overlapped a foreground window") {
            at(px, py) && window.frame.maxX <= cover.frame.minX && targetFrame.contains(window.frame) &&
                stacked([cover.windowNumber, window.windowNumber, id])
        }
        cover.setFrameOrigin(NSPoint(x: px - 48, y: targetFrame.minY))
        try await wait("The cursor was drawn over a covered point") { panel() == nil }
        let covered = try await request("mouse")
        try check((covered["agent"] as? JSON)?["window_id"] as? Int == id, "Occlusion lost the virtual target")
        try check(indicator == .move && (covered["overlay"] as? JSON)?["state"] as? String == "obscured",
                  "Covered targets should still report menu bar activity")
        try await request("focus", targetArgs)
        try await Task.sleep(for: .milliseconds(160))
        try check(panel() == nil, "Focusing a covered window promoted its overlay")
        cover.orderOut(nil)
        try await wait("The cursor did not return when uncovered") { at(px, py) }

        try await request("move", point)
        try await wait("Screen move lost its original surface") {
            overlay.pointer.snapshot()?.surface?.id == CGWindowID(id) && at(px, py)
        }
        cover.orderFrontRegardless()
        try await wait("A screen move followed the covering window") { panel() == nil }
        cover.orderOut(nil)
        try await wait("Screen move did not reappear") { at(px, py) }

        // Use a temporary menu-level window so this also works when the menu bar auto-hides.
        cover.level = .popUpMenu
        cover.orderFrontRegardless()
        try await wait("The popup did not obscure the old cursor") { panel() == nil }
        try await request("move", point)
        try await wait("Menu cursor did not appear at the menu's level") {
            at(px, py) && window.level == .popUpMenu && stacked([window.windowNumber, cover.windowNumber, id])
        }
        cover.orderOut(nil)
        try await wait("A dismissed menu left a global overlay") { panel() == nil }
        try await request("focus", targetArgs)
        try await wait("Menu level leaked to the next window") { window.level == .normal && at(px, py) }
        print("Verified corner clipping, foreground stacking, covered and uncovered points, screen moves and menus.")

        // The panel covers the same point as the target. A global hit must pass through it.
        try await request("click", ["x": px, "y": py, "expected_title": title])
        try await wait("Press did not reach the button or follow the moved window") {
            target()?["title"] as? String == "Pressed" && at(px + 80, py) &&
                window.frame.maxX == targetFrame.minX + 80 + 168
        }
        let mouse = try await request("mouse")
        try check((mouse["agent"] as? JSON)?["x"] as? Double == px + 80, "Reported agent position did not follow the window")
        try check(initialMouse == ScreenAndInput.mouseLocation(), "AX press changed the physical cursor")

        overlay.enabled = false
        try await request("capture", readArgs)
        try check(panel() == nil && overlay.pointer.overlayInfo()["state"] as? String == "disabled",
                  "A read bypassed the visibility switch")
        try await tool("move", point)
        try check(panel() == nil && overlay.pointer.snapshot().flatMap(AgentPointer.screenPoint(for:)) == CGPoint(x: px, y: py),
                  "Hiding the panel changed virtual input")
        overlay.enabled = true
        try await wait("Re-enabling lost the agent position") { at(px, py) }
        try await tool("click_window", targetArgs.merging(["expected_title": title]) { _, new in new })
        try await wait("Overlay did not disappear with its target") { target() == nil && panel() == nil }
        try await tool("move", point)
        try await wait("Overlay did not reappear") { at(px, py) }
        try check(initialMouse == ScreenAndInput.mouseLocation(), "The physical cursor changed during the test")
        try check(initialApp == NSWorkspace.shared.frontmostApplication?.processIdentifier, "The foreground app changed")
        print("Verified REST and MCP moves, click-through, two AX presses, window tracking and physical cursor isolation.")
        try await Task.sleep(for: .milliseconds(6300))
        try check(indicator == nil && panel() == nil && overlay.pointer.snapshot() != nil, "Idle hiding lost the pointer or left a visible panel")
        try await request("move", point)
        try await wait("Idle overlay did not reappear") { at(px, py) }
        overlay.stop()
        try check(!window.isVisible && ScreenAndInput.overlayWindowID == nil, "Stop left a panel on screen")
    }
}

@MainActor
private final class Fixture: NSObject {
    let window = NSWindow(contentRect: NSRect(x: 45, y: 95, width: 660, height: 235),
                          styleMask: [.titled], backing: .buffered, defer: false)
    init(title: String) {
        super.init()
        window.title = "Preparing"
        window.animationBehavior = .none
        let web = WKWebView(frame: NSRect(x: 280, y: 0, width: 380, height: 235))
        window.contentView?.addSubview(web)
        web.loadHTMLString("""
            <h1>Library</h1><a href="/history?ref=private-fixture">History</a>
            <button disabled>Reserve</button><input aria-label="Member" type="password" value="private-fixture">
            """, baseURL: URL(string: "https://catalog.example/library?ref=private-fixture"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { self.window.title = title }
        let scroll = NSScrollView(frame: NSRect(x: 12, y: 110, width: 256, height: 115))
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 230, height: 720))
        text.string = (1...36).map { "Example row \($0)" }.joined(separator: "\n")
        text.isEditable = false
        scroll.documentView = text
        window.contentView?.addSubview(scroll)
        let button = NSButton(title: title, target: self, action: #selector(press))
        button.frame = NSRect(x: 30, y: 35, width: 180, height: 40)
        window.contentView?.addSubview(button)
        let field = NSTextField(string: "Original")
        field.setAccessibilityLabel("Library card")
        field.frame = NSRect(x: 32, y: 78, width: 160, height: 24)
        window.contentView?.addSubview(field)
        window.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { exit(0) }
    }
    @objc private func press() {
        if window.title == "Pressed" { window.orderOut(nil); return }
        window.title = "Pressed"
        var frame = window.frame
        frame.origin.x += 80
        frame.size.width = 168
        window.setFrame(frame, display: true)
    }
}
