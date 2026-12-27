import Foundation

// Exercise the real REST and MCP routers in memory. No listener is started.
// Successful actions are seeded receipts, and negative tests use incomplete
// input or a bad capture cursor so a policy regression can't operate a desktop.
private typealias JSON = [String: Any]

private struct Fixture {
    let session = ActionSession(token: "owner")
    let server: LocalHTTPServer

    init() {
        server = LocalHTTPServer(bindHost: "127.0.0.1", port: 8765, session: session)
        session.setEnabled(true)
        server.setSystemInputAllowed(true)
    }

    func issue(_ name: String, _ scopes: Set<ClientScope>) throws -> String {
        try server.issueGrant(name: name, scopes: scopes.union([.metadata])).token
    }

    func ticket(_ token: String) -> ActionSession.Ticket {
        session.authorize(header: token, query: nil)!
    }

    func send(_ token: String?, _ path: String, _ body: Any? = nil,
              status: Int = 200, headers: [String: String] = [:], line: UInt = #line) async throws -> HTTPResponse {
        var fields = headers
        if let token { fields["authorization"] = "Bearer " + token }
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        let req = HTTPRequest(method: body == nil ? "GET" : "POST", path: path, headers: fields, body: data)
        let response = await server.route(req)
        precondition(response.status == status, "Line \(line) expected \(status), got \(response.status)")
        return response
    }

    func object(_ token: String, _ path: String, _ body: JSON? = nil, status: Int = 200,
                line: UInt = #line) async throws -> JSON {
        let response = try await send(token, path, body, status: status, line: line)
        return try JSONSerialization.jsonObject(with: response.body) as! JSON
    }

    func rpc(_ method: String, _ params: JSON = [:]) -> JSON {
        ["jsonrpc": "2.0", "method": method, "params": params, "id": 1]
    }

    func tools(_ token: String) async throws -> [String: JSON] {
        let envelope = try await object(token, "/mcp", rpc("tools/list"))
        let result = envelope["result"] as! JSON
        return Dictionary(uniqueKeysWithValues: (result["tools"] as! [JSON]).map {
            ($0["name"] as! String, $0["inputSchema"] as! JSON)
        })
    }

    func call(_ token: String, _ name: String, _ arguments: JSON, error: Bool,
              line: UInt = #line) async throws -> JSON {
        let params: JSON = ["name": "anemll_" + name, "arguments": arguments]
        let envelope = try await object(token, "/mcp", rpc("tools/call", params))
        let result = envelope["result"] as! JSON
        precondition((result["isError"] as? Bool ?? false) == error, "Unexpected MCP result at line \(line)")
        let content = result["content"] as! [JSON]
        precondition(content.count == 1 && content[0]["type"] as? String == "text")
        return try JSONSerialization.jsonObject(with: Data((content[0]["text"] as! String).utf8)) as! JSON
    }

    func denied(_ token: String, _ name: String, _ arguments: JSON = [:], line: UInt = #line) async throws {
        let rest = try await object(token, "/" + name, arguments, status: 403, line: line)
        precondition(rest["error"] as? String == "scope_denied")
        let tool = name == "focus" ? "focus_window" : name
        let mcp = try await call(token, tool, arguments, error: true, line: line)
        precondition(mcp["error"] as? String == "scope_denied")
    }
}

@main
struct ClientGrantChecks {
    static func main() async throws {
        try await credentials()
        try await viewer()
        try await schemas()
        try await access()
        try projectionAndCapture()
        try await replayAndRevocation()
        try await queuedRevocation()
        print("Scoped REST and MCP checks passed.")
    }

    private static func viewer() async throws {
        let f = Fixture()
        let old = try f.session.issueViewerToken(now: .now - .seconds(301))
        _ = try await f.send(nil,"/debug?token=" + old,status:401)
        let token = try f.server.issueViewerToken()
        let ticket = f.session.authorize(header:nil,query:token,viewerRoute:true)!
        precondition(ticket.isDebug && !ticket.isOwner && !f.session.canPost(ticket))
        _ = try await f.send(nil, "/debug?token=" + token)
        _ = try await f.send(token,"/health",status:401)
        _ = try await f.send(token,"/windows",status:401)
        _ = try await f.send(nil,"/mcp?token=" + token,f.rpc("ping"),status:401)
        _ = try await f.send(token,"/open_url",JSON(),status:401)
        let replacement = try f.server.issueViewerToken()
        precondition(!f.session.isCurrent(ticket))
        _ = try await f.send(token,"/debug",status:401)
        _ = try await f.send(replacement,"/debug")
        f.server.setBearerToken("new session")
        _ = try await f.send(replacement,"/debug",status:401)
    }

    private static func credentials() async throws {
        let f = Fixture()
        let token = try f.issue("Text", [.text])
        let child = try await f.object(token, "/health")
        _ = try await f.send(token, "/mouse?screenshot_id=123", status: 403)
        precondition(child["scoped_access"] as? Bool == true)
        precondition(child["scopes"] as? [String] == ["metadata", "text"])
        precondition(child["window_inspection"] as? Bool == true && child["guarded_text"] as? Bool == false)
        precondition(child["system_input_allowed"] as? Bool == false)
        let owner = try await f.object("owner", "/health")
        precondition(owner["scoped_access"] as? Bool == false && owner["system_input_allowed"] as? Bool == true)

        _ = try await f.send(nil, "/health?token=owner", status: 401)
        _ = try await f.send(nil, "/click?token=owner", JSON(), status: 401)
        _ = try await f.send(nil, "/mcp?token=owner", f.rpc("ping"))
        _ = try await f.send(nil, "/mcp?token=" + token, f.rpc("ping"), status: 401)
        _ = try await f.send("bad", "/mcp?token=owner", f.rpc("ping"), status: 401)
        _ = try await f.send(nil, "/mcp?token=owner", f.rpc("ping"), status: 401,
                             headers: ["authorization": "Basic owner"])
        _ = try await f.send(token, "/mcp", f.rpc("ping"), status: 403,
                             headers: ["origin": "https://localhost.example"])
        _ = try await f.send(token, "/mcp", f.rpc("ping"), headers: ["origin": "http://localhost:8765"])
        let page = try await f.send(nil, "/debug?token=owner")
        precondition(!String(decoding: page.body, as: UTF8.self).contains("token=owner"))
        for path in ["/debug", "/debug/meta", "/debug/image"] {
            _ = try await f.send(nil, path + "?token=" + token, status: 401)
            _ = try await f.send(token, path + "?token=owner", status: 403)
        }
        f.server.setBearerToken("next")
        precondition(f.server.clientGrants.isEmpty)
        _ = try await f.send(token, "/health", status: 401)
        _ = try await f.send("owner", "/health", status: 401)
        _ = try await f.send("next", "/health")
        let replacement = try f.issue("Text", [.metadata])
        f.server.stop()
        precondition(f.server.clientGrants.isEmpty)
        _ = try await f.send(replacement, "/health", status: 401)
    }

    private static func schemas() async throws {
        let f = Fixture()
        let owner = try await f.tools("owner")
        precondition(owner["anemll_type"] != nil && owner["anemll_burst"] != nil)
        let meta = try await f.tools(f.issue("Metadata", []))
        precondition(Set(meta.keys) == ["anemll_windows", "anemll_displays", "anemll_mouse"])
        let text = try await f.tools(f.issue("Text", [.text]))
        precondition(text["anemll_inspect_window"] != nil && text["anemll_click_window"] == nil)
        let ocr = text["anemll_capture"]!
        precondition(Set(ocr["required"] as! [String]) == ["pid", "window_id", "ocr"])
        let fields = ocr["properties"] as! [String: JSON]
        for key in ["save_to_file", "return_base64"] {
            precondition(fields[key]?["enum"] as? [Bool] == [false])
        }
        let pixels = try await f.tools(f.issue("Pixels", [.pixels]))
        let image = pixels["anemll_capture"]!["properties"] as! [String: JSON]
        precondition(image["ocr"] == nil && image["title"] == nil && pixels["anemll_inspect_window"] == nil)
        let action = try await f.tools(f.issue("Actions", [.actions]))
        let press = action["anemll_click_window"]!["properties"] as! [String: JSON]
        precondition(press["pointer"]?["enum"] as? [String] == ["agent"])
        precondition(press["title"] == nil && press["expected_title"] == nil && press["link_url"] == nil)
        precondition(press["request_id"] != nil && action["anemll_set_text_window"] == nil)
        let all = try await f.tools(f.issue("All", Set(ClientScope.allCases)))
        precondition(all["anemll_set_text_window"] != nil)
        for name in ["type", "burst", "screenshot", "move", "scroll", "click", "double_click", "right_click"] {
            precondition(all["anemll_" + name] == nil)
        }
        for name in ["focus_window", "click_window", "scroll_window", "inspect_window", "set_text_window", "capture"] {
            let required = all["anemll_" + name]!["required"] as! [String]
            precondition(Set(required).isSuperset(of: ["window_id", "pid"]))
        }
    }

    private static func access() async throws {
        let f = Fixture()
        let meta = try f.issue("Metadata", [])
        let actions = try f.issue("Actions", [.actions])
        let text = try f.issue("Text", [.text])
        let pixels = try f.issue("Pixels", [.pixels])
        let all = try f.issue("All", Set(ClientScope.allCases))
        for name in ["focus", "click_window", "scroll_window", "set_text_window", "inspect_window", "capture"] {
            try await f.denied(meta, name)
        }
        for name in ["type", "move", "click", "scroll", "double_click", "right_click"] {
            try await f.denied(all, name)
        }
        try await f.denied(all, "screenshot", ["cursor_source": "invalid"])
        try await f.denied(all, "burst", ["window_id": 0])
        try await f.denied(all, "click_window", ["pointer": "system"])
        try await f.denied(text, "focus")
        try await f.denied(actions, "set_text_window")
        try await f.denied(actions, "inspect_window")
        for key in ["title", "expected_title", "link_url", "expected_url", "expected_value"] {
            try await f.denied(actions, "click_window", [key: "guess"])
        }
        let own: JSON = ["window_id": 1, "pid": Int(getpid()), "offset_x": 1]
        try await f.denied(all, "focus", own)
        try await f.denied(all, "inspect_window", own)
        try await f.denied(all, "capture", ["window_id": 1, "pid": Int(getpid()), "cursor_source": "invalid"])
        try await f.denied(all, "capture", ["save_to_file": true])
        try await f.denied(all, "capture", ["display_id": 1])
        try await f.denied(text, "capture", ["ocr": true, "return_base64": true])
        try await f.denied(pixels, "capture", ["ocr": true])
        _ = try await f.send(pixels, "/calibrate", JSON(), status: 403)
        _ = try await f.send(all, "/mouse?screenshot_id=unknown", status: 403)
        _ = try await f.send(text, "/capture", ["ocr": true, "window_id": 10, "cursor_source": "invalid"] as JSON, status: 400)
        _ = try await f.send(all, "/capture", ["save_to_file": 0], status: 400)
        _ = try await f.send(all, "/focus", ["window_id": 0], status: 400)
        let batch = [f.rpc("tools/call", ["name": "anemll_type"]), f.rpc("tools/call", ["name": "anemll_move"])]
        let response = try await f.send(all, "/mcp", batch)
        let messages = try JSONSerialization.jsonObject(with: response.body) as! [JSON]
        precondition(messages.count == 2 && messages.allSatisfy { ($0["result"] as? JSON)?["isError"] as? Bool == true })
    }

    private static func projectionAndCapture() throws {
        let f = Fixture()
        let raw: JSON = [
            "id": 11, "pid": 23, "app": "Editor", "title": "private", "path": "private",
            "bounds": ["x": 1, "title": "private"] as JSON, "new_key": "private", "image_base64": "pixels",
            "ocr": [["text": "private"]], "controls": [["label": "private"]], "page": "private",
            "overlay": ["state": "live", "title": "private"], "agent": ["x": 10, "title": "private"] as JSON
        ]
        let meta = try f.ticket(f.issue("Metadata", []))
        let action = try f.ticket(f.issue("Actions", [.actions]))
        let text = try f.ticket(f.issue("Text", [.text]))
        let pixels = try f.ticket(f.issue("Pixels", [.pixels]))
        for client in [meta, action, pixels] {
            let info = client.visibleFields(raw)
            let string = String(decoding: try JSONSerialization.data(withJSONObject: info), as: UTF8.self)
            precondition(!string.contains("private"))
            precondition(info["app"] as? String == "Editor" && info["id"] as? Int == 11)
            precondition((info["image_base64"] != nil) == client.scopes.contains(.pixels))
            precondition(client.visibleFields(["pid": Int(getpid()), "id": 1]).isEmpty)
        }
        let reading = text.visibleFields(raw)
        precondition(reading["title"] != nil && reading["ocr"] != nil && reading["controls"] != nil)
        precondition(reading["image_base64"] == nil && reading["path"] == nil)
        let target: JSON = ["window_id": 10, "pid": Int(getpid()) + 1]
        let image = try pixels.captureOptions(.capture, arguments: target)
        precondition(image["return_base64"] as? Bool == true && image["save_to_file"] as? Bool == false)
        var options = target
        options["ocr"] = true
        let ocr = try text.captureOptions(.capture, arguments: options)
        precondition(ocr["return_base64"] as? Bool == false && ocr["save_to_file"] as? Bool == false)
    }

    private static func replayAndRevocation() async throws {
        let f = Fixture()
        let client = try f.issue("One", [.actions])
        let other = try f.issue("Two", [.actions])
        let ticket = f.ticket(client)
        // Missing offset_y ensures that any unexpected cache miss fails before AX.
        let args: JSON = ["request_id": UUID().uuidString, "window_id": 8, "pid": Int(getpid()) + 1, "offset_x": 1]
        _ = try f.session.dispatch(ticket, operation: "focus", arguments: args) {
            ticket.visibleFields(["ok": true, "window_id": 8, "title": "private"])
        }
        let rest = try await f.object(client, "/focus", args)
        let mcp = try await f.call(client, "focus_window", args, error: false)
        for reply in [rest, mcp] {
            precondition(reply["request_replay"] as? Bool == true && reply["title"] == nil)
        }
        let conflict = try await f.object(client, "/click_window", args, status: 409)
        precondition(conflict["error"] as? String == "request_id_conflict")
        let independent = try await f.call(other, "focus_window", args, error: true)
        precondition(independent["error"] as? String == "bad_request")

        // Revoke from the host hook while a batch is in flight. The second
        // operation must not run and the first result must not be returned.
        let grant = f.server.clientGrants.first { $0.name == "One" }!
        var fresh = args
        fresh["request_id"] = UUID().uuidString
        let message = f.rpc("tools/call", ["name": "anemll_focus_window", "arguments": fresh])
        f.server.onWillAct = { f.server.revokeGrant(id: grant.id) }
        _ = try await f.send(client, "/mcp", [f.rpc("ping"), message, message], status: 401)
        f.server.onWillAct = nil
        _ = try await f.send(client, "/health", status: 401)
        _ = try await f.send(other, "/health")
    }

    private static func queuedRevocation() async throws {
        let f = Fixture()
        let client = try f.issue("Queued", [.actions])
        let grant = f.server.clientGrants[0]
        let writer = ActionCoordinator.shared
        let pending = try await writer.perform {
            let task = Task {
                let args: JSON = ["window_id": 1, "pid": Int(getpid()) + 1, "offset_x": 1]
                return try await f.object(client, "/focus", args, status: 401)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while await writer.pendingCount == 0 {
                precondition(ContinuousClock.now < deadline, "The action never entered the writer queue")
                try await Task.sleep(for: .milliseconds(1))
            }
            f.server.revokeGrant(id: grant.id)
            return task
        }
        let response = try await pending.value
        precondition(response["error"] as? String == "unauthorized")
    }
}
