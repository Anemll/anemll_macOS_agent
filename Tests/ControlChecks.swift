import CoreGraphics
import Foundation
import ImageIO

@main
struct ControlChecks {
    static func main() async throws {
        try cropUsesTopLeftPixels()
        try scaledCoordinatesRoundTrip()
        try windowFeedbackStaysExposed()
        try recordingSurfaces()
        try ownedTransientOverlaysDoNotOccludeParent()
        try invalidInputStopsBeforePosting()
        try parsesCompleteHTTPRequest()
        try await authorizesBackgroundNavigation()
        print("Control checks passed.")
    }

    /// No browser or network. Exercise the real request boundary and substitute
    /// only the final handoff to LaunchServices.
    @MainActor private static func authorizesBackgroundNavigation() async throws {
        let session = ActionSession(token: "testing")
        session.setEnabled(true)
        let server = LocalHTTPServer(bindHost: "127.0.0.1", port: 51231, session: session)
        let child = try server.issueGrant(name: "Window client", scopes: Set(ClientScope.allCases))
        let requestID = UUID().uuidString
        let address = "https://library.example/catalog?q=books#results"
        let args = ["url": address, "request_id": requestID]
        @Sendable @MainActor func request(_ body: [String:String], credential: String = "testing") async throws -> HTTPResponse {
            let payload = try JSONSerialization.data(withJSONObject: body)
            return await server.route(HTTPRequest(method:"POST",path:"/open_url",
                headers:["authorization":"Bearer " + credential],body:payload))
        }
        var opened = [URL]()
        try check(try await request(args).status == 403, "Navigation requires an installed handler")
        server.openBackgroundURL = { url in
            opened.append(url)
            try await Task.sleep(for:.milliseconds(10))
        }
        try check(try await request(args, credential:child.token).status == 403,
                  "A scoped window token requested a browser launch")
        for invalid in ["http://test.invalid","https:///bad","javascript:alert(1)","file:///tmp/test",
                        "https://name@private.example/", "https://one.example other", "https://site.example\\more"] {
            try check(try await request(["url":invalid,"request_id":requestID]).status == 400,"Unsafe URL accepted")
        }
        try check(try await request(["url":address]).status == 400, "Missing key accepted")
        try check(try await request(["url":address,"request_id":"none"]).status == 400, "Invalid key accepted")
        try check(opened.isEmpty, "Rejected request reached the browser")
        async let first = request(args)
        async let other = request(args)
        let receipts = try await [first,other]
        let flags = try receipts.compactMap { response -> Bool? in
            try check(response.status == 200, "Expected a navigation receipt")
            let info = try JSONSerialization.jsonObject(with:response.body) as? [String:Any]
            try check(info?["action"] as? String == "requested" && info?["request_id"] as? String == requestID,
                      "Receipt did not identify the requested operation")
            try check(!String(decoding:response.body,as:UTF8.self).contains("library"), "Receipt disclosed a URL")
            return info?["request_replay"] as? Bool
        }
        try check(Set(flags) == [true,false] && opened.map(\.absoluteString) == [address], "Concurrent retry repeated a launch")
        try check(try await request(["url":"https://other.example","request_id":requestID]).status == 409,
                  "Reused operation key changed destination")
        let failed = ["url":address,"request_id":UUID().uuidString]
        server.openBackgroundURL = { url in opened.append(url); throw CheckError("Lost ack") }
        for _ in 0..<2 {
            try check(try await request(failed).status == 503, "Unconfirmed launch should be reported")
        }
        try check(opened.count == 2, "Lost ack led to a duplicate launch")
        server.onWillAct = { session.setToken("new session") }
        try check(try await request(["url":address,"request_id":UUID().uuidString]).status == 401,
                  "Revoked navigation was accepted")
        try check(opened.count == 2, "Revoked navigation reached the browser")
    }

    private static func recordingSurfaces() throws {
        let screen = CGRect(x: 0, y: 0, width: 1352, height: 878)
        for (level, path) in [(1498, "/usr/sbin/screencapture"),
                              (24, "/System/Library/CoreServices/screencaptureui.app/Contents/MacOS/screencaptureui")] {
            try check(AgentPointer.isRecordingSurface(layer: level, bounds: screen, display: screen, executable: path),
                      "Recording shield hid the cursor.")
            try check(!AgentPointer.isRecordingSurface(layer: level, bounds: screen.insetBy(dx: 1, dy: 0),
                                                       display: screen, executable: path), "Ignored the recording toolbar.")
            try check(!AgentPointer.isRecordingSurface(layer: 0, bounds: screen, display: screen, executable: path),
                      "Ignored a normal window.")
            try check(!AgentPointer.isRecordingSurface(layer: level, bounds: screen, display: screen,
                                                       executable: "/tmp/screencapture"), "Ignored an unrelated overlay.")
        }
    }

    private static func windowFeedbackStaysExposed() throws {
        let area = CGRect(x: -300, y: -40, width: 220, height: 140)
        let point = CGPoint(x: -184, y: 36)
        let position = AgentPointer.Position.screen(point, surface: .init(id: 35, pid: 10))
        try check(position.point(in: 35, owner: 10, bounds: area) == point, "Screen move lost its original window.")
        try check(position.point(in: 36, owner: 10, bounds: area) == nil, "Screen move transferred to another window.")
        try check(position.point(in: 35, owner: 11, bounds: area) == nil, "A reused window ID inherited the cursor.")
        try check(AgentPointer.Feedback.excluding(area, from: area, around: point) == nil,
                  "Completely covered cursor remained visible.")
        var remaining = area
        for cover in [
            CGRect(x: -400, y: -40, width: 216, height: 140),
            CGRect(x: -150, y: 12, width: 180, height: 60),
            CGRect(x: -220, y: -40, width: 280, height: 30),
            CGRect(x: -300, y: 80, width: 220, height: 40)
        ] {
            guard let next = AgentPointer.Feedback.excluding(cover, from: remaining, around: point) else {
                throw CheckError("An exposed pointer disappeared.")
            }
            try check(next.contains(point) && remaining.contains(next) && next.intersection(cover).isEmpty,
                      "Feedback crossed a window boundary.")
            remaining = next
        }
        let thin = CGRect(x: point.x, y: point.y, width: 1, height: 1)
        try check(AgentPointer.Feedback.excluding(thin, from: remaining, around: point) == nil,
                  "A one-point obstruction should hide the cursor.")
    }

    private static func cropUsesTopLeftPixels() throws {
        let capture = CaptureImage(testImage(), maxDimension: 3, mode: .crop, cursor: CGPoint(x: 4.5, y: 2.5))
        try check(capture.resizeInfo["trim_x"] as? Int == 3, "Expected three source pixels trimmed from the left.")
        try check(capture.resizeInfo["trim_y"] as? Int == 1, "Expected one source row trimmed from the top.")
        let data = try CaptureImage.pngData(capture.image)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let pixels = image.dataProvider?.data, let bytes = CFDataGetBytePtr(pixels)
        else { throw CheckError("The cropped image could not be decoded.") }
        try check(image.width == 3 && image.height == 3, "The PNG must match the cropped dimensions.")
        try check(bytes[0] == 23, "The first output pixel must be source column 3, row 1.")

        let geometry = capture.geometry(in: CGRect(x: -20, y: 8, width: 4, height: 2.5))
        let point = geometry.point(fromImage: CGPoint(x: 1, y: 2))
        try check(point == CGPoint(x: -18, y: 9.5), "A cropped image pixel must map through its trim and display origin.")
    }

    private static func scaledCoordinatesRoundTrip() throws {
        let capture = CaptureImage(testImage(), maxDimension: 3, mode: .scale)
        let bounds = CGRect(x: -140, y: 50, width: 80, height: 50)
        let geometry = capture.geometry(in: bounds)
        let pixel = CGPoint(x: 1.75, y: 0.5)
        let point = geometry.point(fromImage: pixel)
        try check(geometry.imageSize == CGSize(width: 3, height: 1), "Expected the rounded scaled dimensions.")
        try check(abs(point.x - (-140 + 80 * 1.75 / 3)) < 0.0001 && point.y == 75,
                  "Each axis must use its actual output dimension.")
        let returned = geometry.pixel(fromPoint: point)
        try check(abs(returned.x - pixel.x) < 0.0001 && abs(returned.y - pixel.y) < 0.0001,
                  "Screen and image coordinates must round-trip.")
        try check(!geometry.contains(pixel: CGPoint(x: 3, y: 0)), "An image's right edge is outside its pixels.")
    }

    private static func ownedTransientOverlaysDoNotOccludeParent() throws {
        let winBounds = CGRect(x: 0, y: 29, width: 1200, height: 760)
        let popupBounds = CGRect(x: 180, y: 420, width: 220, height: 180)
        // Same-PID elevated popup menu (NSMenu layer=101, e.g. Print sheet PDF menu) must NOT occlude parent!
        try check(AgentPointer.isOwnedTransientOverlay(
            coverPID: 500, coverLayer: 101, coverBounds: popupBounds, coverBundleID: nil,
            targetPID: 500, targetLayer: 0, targetBounds: winBounds
        ), "Same-app elevated popup menu must remain exposed for OCR, Vision, and clicks.")
        // System AppKit/Print XPC sheet intersecting parent must NOT occlude parent!
        try check(AgentPointer.isOwnedTransientOverlay(
            coverPID: 501, coverLayer: 0, coverBounds: popupBounds, coverBundleID: "com.apple.appkit.xpc.openAndSavePanelService",
            targetPID: 500, targetLayer: 0, targetBounds: winBounds
        ), "System Open/Save XPC sheet intersecting parent must remain exposed.")
        try check(AgentPointer.isOwnedTransientOverlay(
            coverPID: 502, coverLayer: 101, coverBounds: popupBounds, coverBundleID: "com.apple.print.PrintUITool",
            targetPID: 500, targetLayer: 0, targetBounds: winBounds
        ), "System Print XPC menu intersecting parent must remain exposed.")
        // Peer normal window (layer=0) of the SAME app MUST STILL occlude!
        try check(!AgentPointer.isOwnedTransientOverlay(
            coverPID: 500, coverLayer: 0, coverBounds: popupBounds, coverBundleID: nil,
            targetPID: 500, targetLayer: 0, targetBounds: winBounds
        ), "Same-app peer layer-0 window must still occlude covered areas.")
        // Foreign app window (e.g. password manager or AnemllAgentHost panel) MUST STILL occlude at ANY layer!
        try check(!AgentPointer.isOwnedTransientOverlay(
            coverPID: 600, coverLayer: 101, coverBounds: popupBounds, coverBundleID: "com.1password.1password",
            targetPID: 500, targetLayer: 0, targetBounds: winBounds
        ), "Foreign app elevated window must still occlude target.")
        try check(!AgentPointer.isOwnedTransientOverlay(
            coverPID: 601, coverLayer: 3, coverBounds: popupBounds, coverBundleID: "com.anemll.agenthost",
            targetPID: 500, targetLayer: 0, targetBounds: winBounds
        ), "Own floating panel must still occlude target so clicks never pass through UI.")
    }

    private static func invalidInputStopsBeforePosting() throws {
        let pointer = AgentPointer()
        let cases: [(AutomationInput, [String: Any], Int)] = [
            (.click, ["pointer": "agent", "x": 0], 400),
            (.move, ["pointer": NSNull(), "x": 1, "y": 2], 400),
            (.move, ["pointer": "other", "x": 1, "y": 2], 400),
            (.type, ["text": "ignore"], 409),
            (.doubleClick, ["x": 1, "y": 2], 409),
            (.rightClick, ["x": 1, "y": 2], 409),
            (.clickWindow, ["window_id": 1, "x": 0, "y": 0], 400),
            (.click, ["x": 1, "y": 2, "link_url": "https://example.org"], 400),
            (.clickWindow, ["window_id": 1, "link_url": "https://example.org"], 400),
            (.clickWindow, ["window_id": 1, "pid": 1, "link_url": "file:///tmp"], 400),
            (.clickWindow, ["window_id": 1, "pid": 1, "offset_x": 5, "offset_y": 2,
                            "link_url": "https://example.org"], 400),
            (.scroll, ["unit": "fraction", "dy": 0.25], 400),
            (.focus, ["pointer": "agent", "window_id": true], 400),
            (.inspectWindow, ["window_id": 1], 400),
            (.inspectWindow, ["window_id": 1, "pid": 1, "expected_url": "file:///tmp"], 400),
            (.inspectWindow, ["window_id": 1, "pid": 1, "pointer": "system"], 400),
            (.scrollWindow, ["pointer": "agent", "window_id": 1, "unit": "fraction", "dx": 0.25, "dy": 0.25], 400),
            (.setTextWindow, ["window_id": 1, "text": "test", "offset_x": 4], 400),
            (.setTextWindow, ["window_id": 1, "text": "test", "expected_value": true], 400),
            (.click, ["x": 50, "y": 50, "expected_value": "value"], 400),
            (.clickWindow, ["window_id": 1, "screenshot_id": "unrelated", "offset_x": 0, "offset_y": 0], 400),
            (.clickWindow, [
                "window_id": 1, "pointer": "agent", "offset_x": 1, "offset_y": 1,
                "space": "image_pixels", "capture_id": "00000000-0000-0000-0000-000000000000"
            ], 409),
            (.scroll, ["dy": 3_000_000_000], 400),
            (.click, [
                "x": 1, "y": 1, "space": "image_pixels",
                "screenshot_id": "00000000-0000-0000-0000-000000000000"
            ], 409)
        ]
        let operations: [AutomationInput] = [
            .move, .click, .doubleClick, .rightClick, .scroll, .focus, .clickWindow, .scrollWindow, .type, .setTextWindow
        ]
        for operation in operations {
            do {
                _ = try operation.perform(["pointer": "system"], agentPointer: pointer, isEnabled: { true })
                throw CheckError("System input was allowed by default.")
            } catch let failure as AutomationInput.Failure {
                try check(failure.code == "system_input_disabled", "System input must be blocked before validation.")
            }
        }
        for (operation, arguments, status) in cases {
            do {
                _ = try operation.perform(arguments, agentPointer: pointer, isEnabled: { true })
                throw CheckError("Invalid \(operation.rawValue) unexpectedly succeeded.")
            } catch let failure as AutomationInput.Failure {
                try check(failure.status == status, "Unexpected status for invalid \(operation.rawValue).")
            }
        }
        do {
            _ = try AutomationInput.click.perform(["x": 0, "y": 0], agentPointer: pointer, isEnabled: { false })
            throw CheckError("A stopped server accepted input.")
        } catch let failure as AutomationInput.Failure {
            try check(failure.status == 503, "A stopped server must reject input before posting.")
        }
        try check(pointer.snapshot() == nil, "Invalid input changed the agent pointer.")
    }

    private static func parsesCompleteHTTPRequest() throws {
        let body = Data(#"{"text":"Привет"}"#.utf8)
        var request = Data("POST /set_text_window HTTP/1.1\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        request.append(body.dropLast())
        let incomplete = try HTTPRequest.tryParse(data: request)
        try check(incomplete == nil, "The server must wait for the full UTF-8 body.")
        request.append(body.suffix(1))
        let complete = try HTTPRequest.tryParse(data: request)
        try check(complete?.jsonBody?["text"] as? String == "Привет", "The completed text body must decode verbatim.")
    }

    private static func testImage() -> CGImage {
        let bytes = Data((0..<5).flatMap { row in (0..<8).map { UInt8(row * 20 + $0) } })
        return CGImage(
            width: 8, height: 5, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: CGDataProvider(data: bytes as CFData)!, decode: nil, shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }

    private static func check(_ result: Bool, _ message: String) throws {
        if !result { throw CheckError(message) }
    }

    private struct CheckError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
