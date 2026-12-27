import Foundation
import Network
import CoreGraphics

final class LocalHTTPServer {
    enum ServerError: Error { case startFailed(String) }

    fileprivate static let scopeDenied = AutomationInput.Failure(
        403, "scope_denied", "This client does not have permission for that operation."
    )

    enum CaptureOperation: String {
        case screenshot
        case capture
        case burst

        init?(toolName: String) {
            guard toolName.hasPrefix("anemll_") else { return nil }
            self.init(rawValue: String(toolName.dropFirst("anemll_".count)))
        }
    }

    var onLog: ((String) -> Void)?
    var onState: ((NWListener.State) -> Void)?
    var onWillAct: (@MainActor () -> Void)?
    var openBackgroundURL: (@MainActor (URL) async throws -> Void)?

    // Debug viewer state: sequence-based to avoid relying on filesystem mtime resolution.
    private static let debugCaptureLock = NSLock()
    private static var debugCaptureSeq: Int64 = 0
    private static var debugCaptureMs: Int64 = 0

    private static func bumpDebugCapture(nowMs: Int64? = nil) {
        let ms = nowMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        debugCaptureLock.lock()
        debugCaptureSeq += 1
        debugCaptureMs = max(debugCaptureMs, ms)
        debugCaptureLock.unlock()
    }

    private static func debugCaptureMeta(fileMtimeMs: Int64?) -> (seq: Int64, ms: Int64) {
        debugCaptureLock.lock()
        if let m = fileMtimeMs, m > debugCaptureMs {
            debugCaptureSeq += 1
            debugCaptureMs = m
        }
        let seq = debugCaptureSeq
        let ms = debugCaptureMs
        debugCaptureLock.unlock()
        return (seq, ms)
    }

    private let host: NWEndpoint.Host
    private let port: NWEndpoint.Port
    private let inputSession: ActionSession
    private let pointer: AgentPointer
    private var listener: NWListener?
    convenience init(bindHost: String, port: UInt16, bearerToken: String, pointer: AgentPointer = AgentPointer()) {
        self.init(bindHost: bindHost, port: port, session: ActionSession(token: bearerToken), pointer: pointer)
    }

    init(bindHost: String, port: UInt16, session: ActionSession, pointer: AgentPointer = AgentPointer()) {
        self.host = NWEndpoint.Host(bindHost)
        self.port = NWEndpoint.Port(rawValue: port)!
        self.inputSession = session
        self.pointer = pointer
    }

    // Local menu only. Remote clients cannot mint grants or enable system input.
    var clientGrants: [ClientGrant] { inputSession.clientGrants }

    func issueGrant(name: String, scopes: Set<ClientScope>) throws -> (grant: ClientGrant, token: String) {
        try inputSession.issueGrant(name: name, scopes: scopes)
    }

    func revokeGrant(id: UUID) { inputSession.revokeGrant(id: id) }

    func issueViewerToken() throws -> String { try inputSession.issueViewerToken() }
    func revokeViewer() { inputSession.revokeViewer() }

    func setSystemInputAllowed(_ allowed: Bool) {
        inputSession.setSystemInputAllowed(allowed)
    }

    func setBearerToken(_ token: String) {
        inputSession.setToken(token)
    }

    func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: host, port: port)

        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        l.stateUpdateHandler = { [weak self] state in
            self?.onLog?("Listener: \(state)")
            self?.onState?(state)
        }

        self.listener = l
        inputSession.setEnabled(true)
        l.start(queue: .global(qos: .userInitiated))
        onLog?("Started on 127.0.0.1:\(port)")
    }

    func stop() {
        inputSession.setEnabled(false)
        listener?.cancel()
        listener = nil
        onLog?("Stopped")
    }

    private func handle(_ conn: NWConnection) {
        // Enforce localhost origin
        if case let .hostPort(h, _) = conn.endpoint, h.debugDescription != "127.0.0.1" && h.debugDescription != "::1" {
            conn.cancel()
            return
        }

        conn.start(queue: .global(qos: .userInitiated))
        receiveRequest(on: conn)
    }

    private func receiveRequest(on conn: NWConnection) {
        var buffer = Data()

        func receiveNext() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let error {
                    self.onLog?("recv error: \(error)")
                    conn.cancel()
                    return
                }
                if let data, !data.isEmpty {
                    buffer.append(data)
                }

                do {
                    if let req = try HTTPRequest.tryParse(data: buffer) {
                        Task {
                            let response = await self.route(req)
                            conn.send(content: response.serialize(), completion: .contentProcessed { _ in
                                conn.cancel()
                            })
                        }
                        return
                    }
                } catch let error as HTTPParseError {
                    let response = HTTPResponse.json(error.status, ["error": "invalid_http_request", "detail": error.localizedDescription])
                    conn.send(content: response.serialize(), completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                    return
                } catch {
                    conn.cancel()
                    return
                }

                if isComplete {
                    conn.cancel()
                    return
                }

                receiveNext()
            }
        }

        receiveNext()
    }

    func route(_ req: HTTPRequest) async -> HTTPResponse {
        onLog?("Request \(req.method) \(req.pathOnly)")

        var headerToken: String?
        if let auth = req.headers["authorization"] {
            let parts = auth.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, parts[0].lowercased() == "bearer" else {
                return .json(401, ["error": "unauthorized"])
            }
            headerToken = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let debug = req.method == "GET" && ["/debug", "/debug/image", "/debug/meta"].contains(req.pathOnly)
        let legacyQuery = debug || (req.method == "POST" && req.pathOnly == "/mcp")
        let query = legacyQuery ? req.queryParam("token") : nil
        guard let ticket = inputSession.authorize(header: headerToken, query: query, viewerRoute: debug) else {
            onLog?("Unauthorized request")
            return .json(401, ["error": "unauthorized"])
        }
        if debug && !ticket.isOwner && !ticket.isDebug { return .json(403, Self.scopeDenied.payload) }
        let response = await routeAuthorized(req, ticket: ticket)
        // The owner may have revoked this client while capture or inference was running.
        guard inputSession.isCurrent(ticket) else { return .json(401, ["error": "unauthorized"]) }
        return response
    }

    private func routeAuthorized(_ req: HTTPRequest, ticket: ActionSession.Ticket) async -> HTTPResponse {
        let body: [String: Any]
        if req.method == "POST", req.pathOnly != "/mcp", !req.body.isEmpty {
            guard let object = req.jsonBody else {
                return .json(400, ["error": "bad_request", "detail": "Expected a JSON object."])
            }
            body = object
        } else {
            body = [:]
        }

        if req.method == "POST" {
            let name = String(req.pathOnly.dropFirst())
            if let input = AutomationInput(rawValue: name) {
                do {
                    return .json(200, try await performInput(input, args: body, ticket: ticket))
                } catch let failure as AutomationInput.Failure {
                    return .json(failure.status, failure.payload)
                } catch {
                    return .json(500, ["error": "input_failed", "detail": "\(error)"])
                }
            }
            if let capture = CaptureOperation(rawValue: name) {
                do {
                    return .json(200, try await performCapture(capture, args: body, ticket: ticket))
                } catch let failure as AutomationInput.Failure {
                    return .json(failure.status, failure.payload)
                } catch {
                    return .json(500, ["error": "\(name)_failed", "detail": "\(error)"])
                }
            }
        }

        switch (req.method, req.pathOnly) {
        case ("POST", "/open_url"):
            do {
                return .json(200, try await navigate(body, ticket: ticket))
            } catch let failure as AutomationInput.Failure {
                return .json(failure.status, failure.payload)
            } catch {
                return .json(503, ["error": "navigation_unconfirmed",
                                   "detail": "Check Safari before retrying. The host could not confirm the request."])
            }
        case ("GET", "/health"):
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
            let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
            let mayEdit = ticket.scopes.isSuperset(of: [.text, .actions])
            return .json(200, ["ok": true, "version": version, "build": build, "default_pointer": "agent",
                               "scoped_access": !ticket.isOwner, "scopes": ticket.scopes.map(\.rawValue).sorted(),
                               "background_navigation": ticket.isOwner && openBackgroundURL != nil,
                               "system_input_allowed": inputSession.canPost(ticket), "guarded_text": mayEdit,
                               "guarded_links": mayEdit, "window_inspection": ticket.scopes.contains(.text),
                               "input_request_ids": ticket.scopes.contains(.actions)])

        case ("POST", "/mcp"):
            return await routeMCP(req, ticket: ticket)

        case ("OPTIONS", "/mcp"):
            // Allow non-browser MCP clients that may probe endpoints.
            return HTTPResponse(status: 204, headers: [:], body: Data())

        case ("GET", "/mouse"):
            if !ticket.isOwner, req.queryParam("screenshot_id") != nil {
                return .json(403, Self.scopeDenied.payload)
            }
            guard let info = mouseInfo(screenshotID: req.queryParam("screenshot_id")) else {
                return .json(500, ["error": "mouse_unavailable"])
            }
            return .json(200, ticket.visibleFields(info))

        case ("GET", "/windows"):
            let onScreenOnly = req.queryParam("on_screen") != "false"
            return .json(200, windowInfo(onScreenOnly: onScreenOnly, ticket: ticket))

        case ("GET", "/displays"):
            return .json(200, displayInfo())

        case ("GET", "/debug"):
            // Debug viewer - serves HTML page that shows latest capture without full-page refresh
            // Access via: http://127.0.0.1:8765/debug?token=YOUR_TOKEN (browser-friendly)
            // For SSH tunnel: ssh -L 8765:localhost:8765 user@mac
            let html = """
            <!DOCTYPE html>
            <html>
            <head>
                <title>AnemllAgentHost Debug Viewer</title>
                <style>
                    body { font-family: -apple-system, sans-serif; margin: 20px; background: #1a1a1a; color: #fff; }
                    h1 { margin: 0 0 10px 0; }
                    .info { font-size: 12px; color: #888; margin-bottom: 10px; }
                    .container { display: flex; gap: 20px; }
                    .image-box { flex: 1; }
                    img { max-width: 100%; border: 1px solid #333; }
                    .no-image { padding: 40px; text-align: center; color: #666; border: 1px dashed #333; }
                </style>
            </head>
            <body>
                <h1>AnemllAgentHost Debug</h1>
                <div class="info">Updates only when a new capture is available (no flashing).</div>
                <div class="container">
                    <div class="image-box">
                        <img id="capture" src="" style="display:none;"
                             onerror="this.style.display='none';document.getElementById('no-img').style.display='block';">
                        <div id="no-img" class="no-image">No capture available.<br>Run /capture to see image here.</div>
                    </div>
                </div>
                <script>
                    let lastSeq = 0;
                    let lastMtime = 0;
                    const token = new URLSearchParams(location.search).get("token");
                    if (token) history.replaceState(null, "", location.pathname);
                    const tokenParam = token ? "token=" + encodeURIComponent(token) : "";
                    const metaUrl = tokenParam ? `/debug/meta?${tokenParam}` : "/debug/meta";
                    const imgBase = tokenParam ? `/debug/image?${tokenParam}&t=` : "/debug/image?t=";

                    async function poll() {
                        try {
                            const res = await fetch(metaUrl, { cache: "no-store" });
                            if (res.status === 401 || res.status === 403) {
                                clearInterval(timer);
                                document.getElementById("capture").removeAttribute("src");
                                document.getElementById("capture").style.display = "none";
                                const notice = document.getElementById("no-img");
                                notice.textContent = "Viewer access ended. Copy a new debug URL in the host.";
                                notice.style.display = "block";
                                return;
                            }
                            if (!res.ok) return;
                            const data = await res.json();
                            const seq = data.seq || 0;
                            const mtime = data.mtime_ms || 0;
                            if ((seq && seq !== lastSeq) || (!seq && mtime && mtime !== lastMtime)) {
                                lastSeq = seq;
                                lastMtime = mtime || Date.now();
                                const img = document.getElementById("capture");
                                img.src = imgBase + (mtime || lastMtime);
                                img.style.display = "block";
                                document.getElementById("no-img").style.display = "none";
                            }
                        } catch (e) {
                            // Ignore transient errors
                        }
                    }

                    const timer = setInterval(poll, 2000);
                    poll();
                </script>
            </body>
            </html>
            """
            return HTTPResponse(
                status: 200,
                headers: [
                    "Content-Type": "text/html; charset=utf-8",
                    "Cache-Control": "no-store, no-cache, must-revalidate, max-age=0",
                    "Referrer-Policy": "no-referrer",
                    "Pragma": "no-cache"
                ],
                body: Data(html.utf8)
            )

        case ("GET", "/debug/image"):
            // Serve the last captured window image
            let path = "/tmp/anemll_window.png"
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                return HTTPResponse(status: 200, headers: ["Content-Type": "image/png", "Cache-Control": "no-store"], body: data)
            } else {
                // Return a 1x1 transparent PNG if no image exists
                let emptyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!
                return HTTPResponse(status: 200, headers: ["Content-Type": "image/png"], body: emptyPNG)
            }
        case ("GET", "/debug/meta"):
            // Return last modified time for the capture image (to avoid flashing refresh)
            let path = "/tmp/anemll_window.png"
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let modDate = attrs[.modificationDate] as? Date {
                let mtimeMs = Int64(modDate.timeIntervalSince1970 * 1000)
                let meta = Self.debugCaptureMeta(fileMtimeMs: mtimeMs)
                return .json(200, ["ok": true, "mtime_ms": mtimeMs, "seq": meta.seq, "last_capture_ms": meta.ms])
            } else {
                let meta = Self.debugCaptureMeta(fileMtimeMs: nil)
                return .json(200, ["ok": false, "mtime_ms": 0, "seq": meta.seq, "last_capture_ms": meta.ms])
            }

        case ("POST", "/calibrate"):
            do {
                var arguments = body
                arguments["cursor"] = true
                arguments["max_dimension"] = 0
                arguments["ocr"] = true
                let captureInfo = try await performCapture(.capture, args: arguments, ticket: ticket)
                var response: [String: Any] = [
                    "ok": true,
                    "calibration": [
                        "image_w": captureInfo["w"] ?? 0,
                        "image_h": captureInfo["h"] ?? 0,
                        "ocr_scale": captureInfo["ocr_scale"] ?? 1.0,
                        "instructions": [
                            "Use click_x and click_y as offset_x and offset_y with the returned window_id.",
                            "Capture the window again after its layout changes.",
                            "For an agent click, use expected_title to verify an accessible target before pressing."
                        ]
                    ]
                ]

                // Copy relevant fields from capture
                for key in ["window_id", "app", "title", "pid", "bounds", "path", "capture_id", "ocr", "ocr_count", "ocr_ms", "ocr_error"] {
                    if let val = captureInfo[key] {
                        response[key] = val
                    }
                }

                return .json(200, response)
            } catch let failure as AutomationInput.Failure {
                return .json(failure.status, failure.payload)
            } catch {
                return .json(500, ["error": "calibrate_failed", "detail": "\(error)"])
            }

        default:
            return .json(404, ["error": "not_found"])
        }
    }

    // MARK: - MCP (Model Context Protocol) JSON-RPC

    private static let supportedMCPProtocolVersions: [String] = [
        "2025-11-25",
        "2025-06-18",
        "2025-03-26"
    ]

    private func routeMCP(_ req: HTTPRequest, ticket: ActionSession.Ticket) async -> HTTPResponse {
        // Basic Origin validation (MCP recommends rejecting browser origins to prevent DNS rebinding).
        if let origin = req.headers["origin"], !isAllowedMCPOrigin(origin) {
            return .json(403, ["error": "forbidden", "detail": "origin_not_allowed"])
        }

        guard !req.body.isEmpty else {
            return HTTPResponse.jsonAny(200, jsonrpcError(id: nil, code: -32700, message: "Parse error", data: "empty_body"))
        }

        let payloadAny: Any
        do {
            payloadAny = try JSONSerialization.jsonObject(with: req.body, options: [])
        } catch {
            return HTTPResponse.jsonAny(200, jsonrpcError(id: nil, code: -32700, message: "Parse error", data: "\(error)"))
        }

        if let msg = payloadAny as? [String: Any] {
            if let response = await handleMCPMessage(msg, ticket: ticket) {
                return HTTPResponse.jsonAny(200, response)
            }
            // Notification: no JSON-RPC response.
            return HTTPResponse(status: 202, headers: ["Content-Type": "application/json"], body: Data())
        }

        if let batch = payloadAny as? [Any] {
            var responses: [Any] = []
            for item in batch {
                guard inputSession.isCurrent(ticket) else { return .json(401, ["error": "unauthorized"]) }
                guard let msg = item as? [String: Any] else {
                    responses.append(jsonrpcError(id: nil, code: -32600, message: "Invalid Request"))
                    continue
                }
                if let resp = await handleMCPMessage(msg, ticket: ticket) {
                    responses.append(resp)
                }
            }

            if responses.isEmpty {
                return HTTPResponse(status: 202, headers: ["Content-Type": "application/json"], body: Data())
            }
            return HTTPResponse.jsonAny(200, responses)
        }

        return HTTPResponse.jsonAny(200, jsonrpcError(id: nil, code: -32600, message: "Invalid Request", data: "expected_object_or_array"))
    }

    private func isAllowedMCPOrigin(_ origin: String) -> Bool {
        // Keep non-HTTP native clients compatible, but compare browser hosts exactly.
        guard let components = URLComponents(string: origin) else { return false }
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else { return true }
        guard components.user == nil, components.password == nil, let host = components.host else { return false }
        return ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased())
    }

    private func handleMCPMessage(_ msg: [String: Any], ticket: ActionSession.Ticket) async -> [String: Any]? {
        // JSON-RPC 2.0 envelope
        guard (msg["jsonrpc"] as? String) == "2.0" else {
            return jsonrpcError(id: nil, code: -32600, message: "Invalid Request", data: "missing_jsonrpc_2.0")
        }

        let id = msg["id"]
        guard let method = msg["method"] as? String else {
            return jsonrpcError(id: nil, code: -32600, message: "Invalid Request", data: "missing_method")
        }

        let params = msg["params"] as? [String: Any] ?? [:]

        // Notifications have no id and must not return a JSON-RPC response.
        let isNotification = (id == nil)

        do {
            switch method {
            case "initialize":
                if isNotification {
                    return jsonrpcError(id: nil, code: -32600, message: "Invalid Request", data: "initialize_requires_id")
                }
                let result = try mcpInitialize(params: params, ticket: ticket)
                return jsonrpcResult(id: id, result: result)

            case "ping":
                return isNotification ? nil : jsonrpcResult(id: id, result: [:])

            case "tools/list":
                let result: [String: Any] = ["tools": mcpToolsList(ticket: ticket)]
                return isNotification ? nil : jsonrpcResult(id: id, result: result)

            case "tools/call":
                let result = try await mcpToolsCall(params: params, ticket: ticket)
                return isNotification ? nil : jsonrpcResult(id: id, result: result)

            case "resources/list":
                let result: [String: Any] = ["resources": []]
                return isNotification ? nil : jsonrpcResult(id: id, result: result)

            case "prompts/list":
                let result: [String: Any] = ["prompts": []]
                return isNotification ? nil : jsonrpcResult(id: id, result: result)

            case "notifications/initialized":
                return nil

            default:
                if isNotification { return nil }
                return jsonrpcError(id: id, code: -32601, message: "Method not found", data: method)
            }
        } catch let failure as AutomationInput.Failure {
            if isNotification { return nil }
            return jsonrpcError(id: id, code: -32602, message: "Invalid params", data: failure.detail)
        } catch let err as MCPToolError {
            if isNotification { return nil }
            return jsonrpcError(id: id, code: -32602, message: "Invalid params", data: err.message)
        } catch {
            if isNotification { return nil }
            return jsonrpcError(id: id, code: -32603, message: "Internal error", data: "\(error)")
        }
    }

    private func mcpInitialize(params: [String: Any], ticket: ActionSession.Ticket) throws -> [String: Any] {
        let negotiated: String
        if let requested = params["protocolVersion"] as? String {
            guard Self.supportedMCPProtocolVersions.contains(requested) else {
                throw MCPToolError("unsupported_protocol_version: \(requested)")
            }
            negotiated = requested
        } else {
            negotiated = Self.supportedMCPProtocolVersions[0]
        }

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let serverInfo: [String: Any] = ["name": "AnemllAgentHost", "version": version]
        let capabilities: [String: Any] = [
            "tools": ["listChanged": false]
        ]

        return [
            "protocolVersion": negotiated,
            "capabilities": capabilities,
            "serverInfo": serverInfo,
            "instructions": ticket.isOwner
                ? "Use the virtual agent cursor and Accessibility by default. For background actions, prefer window_id. Never retry an unavailable action with system input automatically."
                : "Only the tools listed for this client are available. Use window_id and pid together from anemll_windows. System input is unavailable."
        ]
    }

    private func mcpToolsList(ticket: ActionSession.Ticket) -> [[String: Any]] {
        let pointerSchema: [String: Any] = [
            "type": "string", "enum": ["agent", "system"], "default": "agent",
            "description": "Virtual agent cursor by default. System input affects the user and requires local opt-in."
        ]
        let systemOnly: [String: Any] = ["type": "string", "enum": ["system"]]
        var tools: [[String: Any]] = [
            [
                "name": "anemll_inspect_window",
                "description": "Read visible Accessibility controls, headings and page location without moving either pointer. Use expected_url to verify an HTTPS page before reading it.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "window_id": ["type": "integer", "minimum": 1],
                        "pid": ["type": "integer", "minimum": 1],
                        "title": ["type": "string"],
                        "expected_url": ["type": "string"],
                        "page_only": ["type": "boolean", "default": false]
                    ],
                    "required": ["window_id", "pid"], "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_screenshot",
                "description": "Capture the main display or the active display selected by display_id. Use cursor_source=agent to mark the agent position.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "display_id": ["type": "integer", "minimum": 1],
                        "cursor": ["type": "boolean", "default": true],
                        "cursor_source": ["type": "string", "enum": ["agent", "system"], "default": "agent"],
                        "save_to_file": ["type": "boolean", "default": true],
                        "return_base64": ["type": "boolean", "default": false],
                        "max_dimension": [
                            "anyOf": [
                                ["type": "integer"],
                                ["type": "string"]
                            ],
                            "description": "0 or \"full\" for no resize; \"playwright\"(1120), \"safe\"(2000), \"max\"(8000), or an integer."
                        ],
                        "resize_mode": ["type": "string", "enum": ["scale", "crop"], "default": "scale"]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_mouse",
                "description": "Read the physical mouse at x/y and the separate virtual cursor at agent.x/agent.y when set.",
                "inputSchema": [
                    "type": "object",
                    "properties": ["screenshot_id": ["type": "string"]],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_displays",
                "description": "List active displays and their Quartz screen bounds.",
                "inputSchema": ["type": "object", "properties": [String: Any](), "additionalProperties": false]
            ],
            [
                "name": "anemll_windows",
                "description": "List visible windows and bounds.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "on_screen": ["type": "boolean", "default": true]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_capture",
                "description": "Capture a specific window by id/pid/app/title, optionally with inline PNG or OCR. Use cursor_source=agent to mark the agent position in that window.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "window_id": ["type": "integer"],
                        "pid": ["type": "integer"],
                        "app": ["type": "string"],
                        "title": ["type": "string"],
                        "cursor": ["type": "boolean", "default": true],
                        "cursor_source": ["type": "string", "enum": ["agent", "system"], "default": "agent"],
                        "save_to_file": ["type": "boolean", "default": true],
                        "return_base64": ["type": "boolean", "default": false],
                        "ocr": ["type": "boolean", "default": false],
                        "max_dimension": [
                            "anyOf": [
                                ["type": "integer"],
                                ["type": "string"]
                            ],
                            "description": "0 for no resize; \"playwright\"(1120), \"safe\"(2000), \"max\"(8000), or an integer."
                        ],
                        "resize_mode": ["type": "string", "enum": ["crop", "scale"], "default": "crop"]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_click",
                "description": "Press the accessible control at a screen point. Prefer click_window for covered targets.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "pointer": pointerSchema,
                        "expected_role": ["type": "string"],
                        "expected_title": ["type": "string"],
                        "x": ["type": "number"],
                        "y": ["type": "number"],
                        "space": ["type": "string", "enum": ["screen_points", "image_pixels"], "default": "screen_points"],
                        "screenshot_id": ["type": "string", "description": "The screenshot_id returned by screenshot when using image_pixels."]
                    ],
                    "required": ["x", "y"],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_double_click",
                "description": "Double-click. System input only. Requires local opt-in and affects the user.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "pointer": systemOnly,
                        "x": ["type": "number"],
                        "y": ["type": "number"],
                        "space": ["type": "string", "enum": ["screen_points", "image_pixels"], "default": "screen_points"],
                        "screenshot_id": ["type": "string", "description": "The screenshot_id returned by screenshot when using image_pixels."]
                    ],
                    "required": ["pointer", "x", "y"],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_right_click",
                "description": "Right-click. System input only. Requires local opt-in and affects the user.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "pointer": systemOnly,
                        "x": ["type": "number"],
                        "y": ["type": "number"],
                        "space": ["type": "string", "enum": ["screen_points", "image_pixels"], "default": "screen_points"],
                        "screenshot_id": ["type": "string", "description": "The screenshot_id returned by screenshot when using image_pixels."]
                    ],
                    "required": ["pointer", "x", "y"],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_move",
                "description": "Move the visible agent cursor to a screen point without generating mouse or hover events.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "pointer": pointerSchema,
                        "x": ["type": "number"],
                        "y": ["type": "number"],
                        "space": ["type": "string", "enum": ["screen_points", "image_pixels"], "default": "screen_points"],
                        "screenshot_id": ["type": "string", "description": "The screenshot_id returned by screenshot when using image_pixels."]
                    ],
                    "required": ["x", "y"],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_scroll",
                "description": "Scroll an accessible control at x/y or at the last agent position. Use unit=fraction with one axis from -1 to 1. Negative dy scrolls down.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "pointer": pointerSchema,
                        "unit": ["type": "string", "enum": ["fraction", "pixels"]],
                        "dx": ["type": "number", "default": 0],
                        "dy": ["type": "number"],
                        "x": ["type": "number"],
                        "y": ["type": "number"],
                        "space": ["type": "string", "enum": ["screen_points", "image_pixels"], "default": "screen_points"],
                        "screenshot_id": ["type": "string", "description": "The screenshot_id returned by screenshot when using image_pixels."]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_type",
                "description": "Type into the focused app. Prefer set_text_window for isolated text edits. System input only. Requires local opt-in and affects the user.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "pointer": systemOnly,
                        "text": ["type": "string"]
                    ],
                    "required": ["pointer", "text"],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_focus_window",
                "description": "Place the agent cursor relative to a window without raising it. Prefer window_id. Other selectors must match a single window.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "window_id": ["type": "integer"],
                        "pid": ["type": "integer"],
                        "app": ["type": "string"],
                        "title": ["type": "string"],
                        "offset_x": ["type": "number"],
                        "offset_y": ["type": "number"],
                        "space": ["type": "string", "enum": ["window_points", "image_pixels"], "default": "window_points"],
                        "capture_id": ["type": "string", "description": "The window capture_id when using image_pixels."],
                        "pointer": pointerSchema
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_click_window",
                "description": "Press an accessible control in a window without moving the physical mouse. With no offsets use that window’s stored position or center.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "window_id": ["type": "integer"],
                        "pid": ["type": "integer"],
                        "app": ["type": "string"],
                        "title": ["type": "string"],
                        "link_url": ["type": "string", "description": "Resolve one visible same-site HTTPS link by exact URL. Requires window_id and pid. Omit offsets."],
                        "offset_x": ["type": "number"],
                        "offset_y": ["type": "number"],
                        "space": ["type": "string", "enum": ["window_points", "image_pixels"], "default": "window_points"],
                        "capture_id": ["type": "string", "description": "The window capture_id when using image_pixels."],
                        "expected_role": ["type": "string", "description": "Optional exact Accessibility role in agent mode."],
                        "expected_title": ["type": "string", "description": "Optional exact Accessibility title or description in agent mode."],
                        "pointer": pointerSchema
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_scroll_window",
                "description": "Scroll one accessible axis by a fraction of its range. Use window_id, unit=fraction and e.g. dy=-0.25. Pixels require system input.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "window_id": ["type": "integer"],
                        "pid": ["type": "integer"],
                        "app": ["type": "string"],
                        "title": ["type": "string"],
                        "offset_x": ["type": "number"],
                        "offset_y": ["type": "number"],
                        "space": ["type": "string", "enum": ["window_points", "image_pixels"], "default": "window_points"],
                        "capture_id": ["type": "string", "description": "The window capture_id when using image_pixels."],
                        "dx": ["type": "number", "default": 0],
                        "dy": ["type": "number", "default": 0],
                        "pointer": pointerSchema,
                        "unit": ["type": "string", "enum": ["pixels", "fraction"]]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_set_text_window",
                "description": "Replace the text in an accessible, non-secure text field without using the keyboard focus or clipboard. Supply window_id and optional offsets or use that window's stored agent position.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "window_id": ["type": "integer", "minimum": 1],
                        "pid": ["type": "integer", "minimum": 1],
                        "offset_x": ["type": "number"],
                        "offset_y": ["type": "number"],
                        "space": ["type": "string", "enum": ["window_points", "image_pixels"], "default": "window_points"],
                        "capture_id": ["type": "string", "description": "The window capture_id when using image_pixels."],
                        "expected_value": ["type": "string", "description": "Require the current field value to match before writing."],
                        "text": ["type": "string", "maxLength": 100_000]
                    ],
                    "required": ["window_id", "text"],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "anemll_burst",
                "description": "Capture multiple frames rapidly (optionally from a window). Writes /tmp/anemll_burst_*.png.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "window_id": ["type": "integer"],
                        "pid": ["type": "integer"],
                        "app": ["type": "string"],
                        "title": ["type": "string"],
                        "count": ["type": "integer", "default": 10],
                        "interval_ms": ["type": "integer", "default": 100],
                        "max_dimension": [
                            "anyOf": [
                                ["type": "integer"],
                                ["type": "string"]
                            ]
                        ],
                        "resize_mode": ["type": "string", "enum": ["crop", "scale"], "default": "crop"]
                    ],
                    "additionalProperties": false
                ]
            ]
        ]
        for index in tools.indices {
            guard let name = tools[index]["name"] as? String,
                  let input = AutomationInput(toolName: name), input != .inspectWindow,
                  var schema = tools[index]["inputSchema"] as? [String: Any],
                  var properties = schema["properties"] as? [String: Any] else { continue }
            properties["request_id"] = [
                "type": "string", "format": "uuid",
                "description": "Optional unique ID per input. Reuse only for an identical retry in the same host session."
            ]
            schema["properties"] = properties
            tools[index]["inputSchema"] = schema
        }
        guard !ticket.isOwner else { return tools }
        return tools.compactMap { ticket.scopedTool($0) }
    }

    private func mcpToolsCall(params: [String: Any], ticket: ActionSession.Ticket) async throws -> [String: Any] {
        guard let toolName = params["name"] as? String else {
            throw MCPToolError("missing_tool_name")
        }
        let arguments = (params["arguments"] as? [String: Any]) ?? (params["args"] as? [String: Any]) ?? [:]

        if let input = AutomationInput(toolName: toolName) {
            do {
                return mcpToolResult(from: try await performInput(input, args: arguments, ticket: ticket))
            } catch let failure as AutomationInput.Failure {
                return mcpToolResult(from: failure.payload, isError: true)
            }
        }

        if let capture = CaptureOperation(toolName: toolName) {
            do {
                return mcpToolResult(from: try await performCapture(capture, args: arguments, ticket: ticket))
            } catch let failure as AutomationInput.Failure {
                return mcpToolResult(from: failure.payload, isError: true)
            }
        }

        switch toolName {
        case "anemll_displays":
            return mcpToolResult(from: displayInfo())

        case "anemll_mouse":
            if !ticket.isOwner, arguments["screenshot_id"] != nil {
                return mcpToolResult(from: Self.scopeDenied.payload, isError: true)
            }
            guard let info = mouseInfo(screenshotID: arguments["screenshot_id"] as? String) else {
                return mcpToolErrorResult("mouse_unavailable")
            }
            return mcpToolResult(from: ticket.visibleFields(info))

        case "anemll_windows":
            let onScreenOnly = (arguments["on_screen"] as? Bool) ?? true
            return mcpToolResult(from: windowInfo(onScreenOnly: onScreenOnly, ticket: ticket))

        default:
            throw MCPToolError("unknown_tool: \(toolName)")
        }
    }

    private func performCapture(
        _ operation: CaptureOperation, args arguments: [String: Any], ticket: ActionSession.Ticket
    ) async throws -> [String: Any] {
        guard inputSession.isCurrent(ticket) else {
            throw AutomationInput.Failure(503, "server_stopped", "The server stopped before the capture could run.")
        }
        let args = try ticket.captureOptions(operation, arguments: arguments)
        do {
            switch operation {
            case .screenshot:
                let info = try await ScreenAndInput.takeScreenshot(
                    path: capturePath(args, defaultPath: "/tmp/anemll_last.png"),
                    displayID: displayID(args),
                    cursor: captureCursor(args),
                    maxDimension: parseMaxDimension(args["max_dimension"], defaultValue: ScreenAndInput.defaultMaxDimension),
                    resizeMode: parseResizeMode(args["resize_mode"], defaultValue: .scale),
                    returnBase64: args["return_base64"] as? Bool ?? false,
                    shouldContinue: { self.inputSession.isCurrent(ticket) }
                )
                return ticket.visibleFields(info)
            case .capture:
                let target = try AutomationInput.WindowTarget(args)
                let info = try await ScreenAndInput.captureWindow(
                    windowID: target.id, pid: target.pid, app: target.app, title: target.title,
                    path: capturePath(args, defaultPath: "/tmp/anemll_window.png"),
                    cursor: captureCursor(args),
                    maxDimension: parseMaxDimension(args["max_dimension"], defaultValue: 0),
                    resizeMode: parseResizeMode(args["resize_mode"], defaultValue: .crop),
                    returnBase64: args["return_base64"] as? Bool ?? false,
                    runOCR: args["ocr"] as? Bool ?? false,
                    onRead: pointer.didRead,
                    shouldContinue: { self.inputSession.isCurrent(ticket) }
                )
                if info["path"] != nil { Self.bumpDebugCapture() }
                return ticket.visibleFields(info)
            case .burst:
                let target = try AutomationInput.WindowTarget(args, required: false)
                return try await ScreenAndInput.burstCapture(
                    windowID: target.id, pid: target.pid, app: target.app, title: target.title,
                    count: intValue(args["count"]) ?? 10,
                    intervalMs: intValue(args["interval_ms"]) ?? 100,
                    maxDimension: parseMaxDimension(args["max_dimension"], defaultValue: 0),
                    resizeMode: parseResizeMode(args["resize_mode"], defaultValue: .crop),
                    onRead: pointer.didRead,
                    shouldContinue: { self.inputSession.isCurrent(ticket) }
                )
            }
        } catch ScreenAndInput.Err.displayNotFound {
            throw AutomationInput.Failure(404, "display_not_found", "No active display matches display_id.")
        } catch ScreenAndInput.Err.windowChanged {
            throw AutomationInput.Failure(409, "window_changed", "The window changed while it was being read. Refresh its contents.")
        } catch ScreenAndInput.Err.windowNotFound {
            throw AutomationInput.Failure(404, "window_not_found", "No matching window was found.")
        } catch ScreenAndInput.Err.screenCaptureNotAllowed {
            throw AutomationInput.Failure(403, "screen_capture_not_allowed", "Screen Recording permission required.")
        } catch ScreenAndInput.Err.stopped {
            throw AutomationInput.Failure(503, "server_stopped", "The server stopped during the capture.")
        } catch let failure as AutomationInput.Failure {
            throw failure
        } catch where !ticket.isOwner {
            // Native error descriptions may contain paths or private window details.
            throw AutomationInput.Failure(500, "capture_failed", "Could not read the requested window.")
        }
    }

    // The pointer protects its position with a lock and publishes feedback on the main
    // queue. Carry the Swift task's cancellation state into blocking AX and CG calls.
    private final class InputWork: @unchecked Sendable {
        let pointer: AgentPointer
        private let lock = NSLock()
        private var cancelled = false

        init(pointer: AgentPointer) { self.pointer = pointer }
        func cancel() { lock.withLock { cancelled = true } }
        var active: Bool { lock.withLock { !cancelled } }
    }

    private func performInput(
        _ input: AutomationInput, args: [String: Any], ticket: ActionSession.Ticket
    ) async throws -> [String: Any] {
        let session = inputSession
        try ticket.validate(input, arguments: args)
        if args["pointer"] as? String == "system" && !session.canPost(ticket) {
            throw AutomationInput.Failure.systemLocked
        }
        if input == .inspectWindow, args["request_id"] != nil {
            throw AutomationInput.Failure.badRequest("request_id applies to input actions only.")
        }
        // Blocking AX/CG calls stay off both the main actor and Swift's cooperative pool.
        // The writer reservation covers the complete operation, including its read back.
        func execute() async throws -> [String: Any] {
            let work = InputWork(pointer: pointer)
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(with: Result {
                            guard work.active else { throw CancellationError() }
                            func run() throws -> [String: Any] {
                                let result = try input.perform(args, agentPointer: work.pointer,
                                                               systemInputAllowed: { session.canPost(ticket) },
                                                               isEnabled: { work.active && session.isCurrent(ticket) })
                                return ticket.visibleFields(result)
                            }
                            if input == .inspectWindow { return try run() }
                            return try session.dispatch(ticket, operation: input.rawValue, arguments: args, run: run)
                        })
                    }
                }
            } onCancel: {
                work.cancel()
            }
        }
        if input == .inspectWindow { return try await execute() }
        return try await performMutation(ticket, execute: execute)
    }

    /// This can load a new remote page. Scoped window actions do not confer
    /// permission to launch a browser. Pi separately checks the final page URL.
    private func navigate(_ args: [String: Any], ticket: ActionSession.Ticket) async throws -> [String: Any] {
        guard ticket.isOwner, let openBackgroundURL else { throw Self.scopeDenied }
        guard Set(args.keys) == ["url", "request_id"], let raw = args["url"] as? String,
              raw.utf8.count <= 2048, !raw.contains("\\"),
              raw.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              let parts = URLComponents(string: raw), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              let url = parts.url else {
            throw AutomationInput.Failure.badRequest("Provide request_id and an HTTPS URL without credentials.")
        }
        let session = inputSession
        return try await performMutation(ticket) {
            try await session.dispatchAsync(ticket, operation: "open_url", arguments: args) { @MainActor in
                try Task.checkCancellation()
                guard session.isCurrent(ticket) else { throw ActionSession.Failure.expired }
                try await openBackgroundURL(url)
                return ["ok": true, "action": "requested"]
            }
        }
    }

    private func performMutation(_ ticket: ActionSession.Ticket,
                                 execute: () async throws -> [String: Any]) async throws -> [String: Any] {
        let session = inputSession
        do {
            return try await ActionCoordinator.shared.perform {
                guard session.isCurrent(ticket) else { throw ActionSession.Failure.expired }
                await self.onWillAct?()
                return try await execute()
            }
        } catch ActionSession.Failure.expired {
            throw AutomationInput.Failure(401, "unauthorized", "The host session changed.")
        } catch ActionSession.Failure.denied {
            throw Self.scopeDenied
        } catch ActionSession.Failure.systemLocked {
            throw AutomationInput.Failure.systemLocked
        } catch ActionSession.Failure.invalidID {
            throw AutomationInput.Failure.badRequest("request_id must be a UUID.")
        } catch ActionSession.Failure.conflict {
            throw AutomationInput.Failure(409, "request_id_conflict", "This request_id already identifies another input.")
        } catch ActionSession.Failure.full {
            throw AutomationInput.Failure(503, "receipt_limit", "The host session has reached its input receipt limit.")
        }
    }

    private func captureCursor(_ args: [String: Any]) throws -> ScreenAndInput.CaptureCursor {
        if args["cursor"] as? Bool == false { return .hidden }
        if args["cursor_source"] == nil || args["cursor_source"] as? String == "agent" {
            return .agent(pointer.snapshot())
        }
        if args["cursor_source"] as? String == "system" { return .physical }
        throw AutomationInput.Failure.badRequest("cursor_source must be system or agent.")
    }

    private func capturePath(_ args: [String: Any], defaultPath: String) -> String? {
        args["save_to_file"] as? Bool == false ? nil : defaultPath
    }

    private func displayID(_ args: [String: Any]) throws -> CGDirectDisplayID? {
        guard let raw = args["display_id"] else { return nil }
        guard let number = AutomationInput.number(raw), let id = CGDirectDisplayID(exactly: number), id != 0 else {
            throw AutomationInput.Failure.badRequest("display_id must be a positive display ID.")
        }
        return id
    }

    private func displayInfo() -> [String: Any] {
        let displays = ScreenAndInput.listDisplays()
        return ["ok": true, "count": displays.count, "displays": displays]
    }

    private func windowInfo(onScreenOnly: Bool, ticket: ActionSession.Ticket) -> [String: Any] {
        let windows = ScreenAndInput.listWindows(onScreenOnly: onScreenOnly)
            .filter { ticket.isOwner || $0["pid"] as? Int != Int(getpid()) }
            .map(ticket.visibleFields)
        return ["ok": true, "count": windows.count, "windows": windows]
    }

    private func mouseInfo(screenshotID: String?) -> [String: Any]? {
        guard let point = ScreenAndInput.mouseLocation() else { return nil }
        var info: [String: Any] = ["x": point.x, "y": point.y, "space": "screen_points"]
        info["overlay"] = pointer.overlayInfo()
        let id = screenshotID.flatMap { UUID(uuidString: $0)?.uuidString } ?? screenshotID
        if let imagePoint = ScreenAndInput.imageLocation(fromScreen: point, screenshotID: id) {
            info["image_x"] = imagePoint.x
            info["image_y"] = imagePoint.y
            info["image_space"] = "image_pixels"
        }
        if var agent = pointer.location() {
            if let x = agent["x"] as? CGFloat, let y = agent["y"] as? CGFloat,
               let imagePoint = ScreenAndInput.imageLocation(fromScreen: CGPoint(x: x, y: y), screenshotID: id) {
                agent["image_x"] = imagePoint.x
                agent["image_y"] = imagePoint.y
                agent["image_space"] = "image_pixels"
            }
            info["agent"] = agent
        }
        return info
    }

    private func mcpToolResult(from info: [String: Any], isError: Bool = false) -> [String: Any] {
        var content: [[String: Any]] = []

        var textInfo = info
        let maybeBase64 = textInfo.removeValue(forKey: "image_base64") as? String

        if let json = jsonString(textInfo) {
            content.append(["type": "text", "text": json])
        } else {
            content.append(["type": "text", "text": "\(textInfo)"])
        }

        if let base64 = maybeBase64 {
            content.append(["type": "image", "data": base64, "mimeType": "image/png"])
        }

        if isError { return ["content": content, "isError": true] }
        return ["content": content]
    }

    private func mcpToolErrorResult(_ message: String) -> [String: Any] {
        return [
            "isError": true,
            "content": [
                ["type": "text", "text": message]
            ]
        ]
    }

    private func jsonString(_ obj: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]),
              let s = String(data: data, encoding: .utf8)
        else { return nil }
        return s
    }

    private func jsonrpcResult(id: Any?, result: Any) -> [String: Any] {
        var resp: [String: Any] = ["jsonrpc": "2.0", "result": result]
        resp["id"] = id ?? NSNull()
        return resp
    }

    private func jsonrpcError(id: Any?, code: Int, message: String, data: Any? = nil) -> [String: Any] {
        var err: [String: Any] = ["code": code, "message": message]
        if let data { err["data"] = data }
        var resp: [String: Any] = ["jsonrpc": "2.0", "error": err]
        resp["id"] = id ?? NSNull()
        return resp
    }

    private func parseMaxDimension(_ raw: Any?, defaultValue: Int) -> Int {
        guard let raw else { return defaultValue }
        if let intVal = raw as? Int { return intVal }
        if let strVal = raw as? String {
            switch strVal.lowercased() {
            case "playwright", "default", "claude", "claudecode", "optimal", "recommended":
                return ScreenAndInput.defaultMaxDimension
            case "safe", "2000":
                return ScreenAndInput.safeMaxDimension
            case "max", "hard", "limit":
                return ScreenAndInput.hardMaxDimension
            case "full", "none", "0":
                return 0
            default:
                return Int(strVal) ?? defaultValue
            }
        }
        return defaultValue
    }

    private func parseResizeMode(_ raw: Any?, defaultValue: ScreenAndInput.ResizeMode) -> ScreenAndInput.ResizeMode {
        guard let s = raw as? String else { return defaultValue }
        switch s.lowercased() {
        case "crop":
            return .crop
        case "scale":
            return .scale
        default:
            return defaultValue
        }
    }

    private func intValue(_ raw: Any?) -> Int? {
        AutomationInput.number(raw).flatMap(Int.init(exactly:))
    }

    private struct MCPToolError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }
}

// MARK: - Local client grants

// REST and MCP dispatch through the same checks. The tool list is a description of
// the grant, never a substitute for authorization at execution time.
extension ActionSession.Ticket {
    private static let textSelectors: Set<String> = [
        "title", "expected_title", "expected_value", "link_url", "expected_url"
    ]
    private static let windowCaptureFields: Set<String> = [
        "window_id", "pid", "cursor", "cursor_source", "save_to_file", "ocr",
        "return_base64", "max_dimension", "resize_mode"
    ]

    private func allows(_ input: AutomationInput) -> Bool {
        switch input {
        case .inspectWindow:
            return scopes.contains(.text)
        case .setTextWindow:
            return scopes.isSuperset(of: [.text, .actions])
        case .focus, .clickWindow, .scrollWindow:
            return scopes.contains(.actions)
        case .type, .rightClick, .doubleClick, .move, .click, .scroll:
            // No system events, screen points, or implicit targets for scoped clients.
            return false
        }
    }

    private func validateTarget(_ args: [String: Any]) throws {
        // Require both identifiers. AgentPointer and ScreenAndInput verify the actual
        // owner against pid again when resolving the window, including for OCR.
        guard args["screenshot_id"] == nil, args["display_id"] == nil,
              scopes.contains(.text) || Self.textSelectors.isDisjoint(with: args.keys)
        else { throw LocalHTTPServer.scopeDenied }
        let target = try AutomationInput.WindowTarget(args, required: false)
        guard let pid = target.pid, target.id != nil else {
            throw AutomationInput.Failure.badRequest("This client requires both window_id and pid.")
        }
        guard pid != getpid() else { throw LocalHTTPServer.scopeDenied }
    }

    func validate(_ input: AutomationInput, arguments: [String: Any]) throws {
        guard !isOwner else { return }
        guard allows(input), arguments["pointer"] == nil || arguments["pointer"] as? String == "agent"
        else { throw LocalHTTPServer.scopeDenied }
        try validateTarget(arguments)
    }

    func captureOptions(
        _ operation: LocalHTTPServer.CaptureOperation, arguments: [String: Any]
    ) throws -> [String: Any] {
        guard !isOwner else { return arguments }
        // No whole displays (which can contain the grant UI), debug files or bursts.
        guard operation == .capture, !scopes.isDisjoint(with: [.text, .pixels]),
              Self.windowCaptureFields.isSuperset(of: arguments.keys)
        else { throw LocalHTTPServer.scopeDenied }
        for name in ["save_to_file", "ocr", "return_base64"] {
            guard let value = arguments[name] else { continue }
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw AutomationInput.Failure.badRequest("\(name) must be a boolean.")
            }
        }
        let ocr = arguments["ocr"] as? Bool ?? false
        let png = arguments["return_base64"] as? Bool ?? !ocr
        guard arguments["save_to_file"] as? Bool != true,
              !ocr || scopes.contains(.text), !png || scopes.contains(.pixels)
        else { throw LocalHTTPServer.scopeDenied }
        guard ocr || png else {
            throw AutomationInput.Failure.badRequest("Request OCR or an inline image.")
        }
        try validateTarget(arguments)
        var options = arguments
        options["save_to_file"] = false
        options["return_base64"] = png
        return options
    }

    // Project replies before caching them or separating MCP images. New backend
    // fields must be explicitly reviewed before being exposed to scoped clients.
    private static let metadataKeys: Set<String> = [
        "ok", "id", "window_id", "pid", "app", "on_screen", "layer", "alpha",
        "pointer", "x", "y", "space", "cursor_x", "cursor_y", "offset_x", "offset_y",
        "click_x", "click_y", "action", "role", "axis", "fraction", "previous_value",
        "requested_value", "capture_id", "w", "h", "ts", "resized", "original_w",
        "original_h", "resize_mode", "trim_x", "trim_y", "scale", "request_id", "request_replay",
        "capture_ms", "resize_ms", "encode_ms", "total_ms", "ocr_input_w", "ocr_input_h"
    ]
    private static let textKeys: Set<String> = [
        "title", "page", "matches_page", "controls", "partial", "ocr", "ocr_error",
        "ocr_ms", "ocr_count", "ocr_scale"
    ]

    func visibleFields(_ raw: [String: Any]) -> [String: Any] {
        guard !isOwner else { return raw }
        guard raw["pid"] as? Int != Int(getpid()) else { return [:] }
        var info = raw.filter { key, _ in
            Self.metadataKeys.contains(key) ||
            (scopes.contains(.text) && Self.textKeys.contains(key)) ||
            (scopes.contains(.pixels) && key == "image_base64")
        }
        if let bounds = raw["bounds"] as? [String: Any] {
            info["bounds"] = bounds.filter { ["x", "y", "w", "h"].contains($0.key) }
        }
        if let overlay = raw["overlay"] as? [String: Any] {
            info["overlay"] = overlay.filter { ["state", "action"].contains($0.key) }
        }
        if let agent = raw["agent"] as? [String: Any] {
            info["agent"] = visibleFields(agent)
        }
        return info
    }

    func scopedTool(_ original: [String: Any]) -> [String: Any]? {
        guard let name = original["name"] as? String,
              var schema = original["inputSchema"] as? [String: Any],
              var fields = schema["properties"] as? [String: Any] else { return nil }
        var tool = original
        var required = schema["required"] as? [String] ?? []
        switch name {
        case "anemll_displays", "anemll_windows":
            return tool
        case "anemll_mouse":
            fields.removeValue(forKey: "screenshot_id")
        case "anemll_capture":
            guard !scopes.isDisjoint(with: [.text, .pixels]) else { return nil }
            fields.removeValue(forKey: "app")
            fields.removeValue(forKey: "title")
            fields["save_to_file"] = ["type": "boolean", "enum": [false], "default": false]
            if !scopes.contains(.text) {
                fields.removeValue(forKey: "ocr")
            }
            if scopes.contains(.pixels) {
                fields["return_base64"] = ["type": "boolean", "description": "Return inline PNG. Defaults to true unless OCR is requested."]
                tool["description"] = "Capture one window in memory. No image is saved to disk."
            } else {
                fields["return_base64"] = ["type": "boolean", "enum": [false], "default": false]
                fields["ocr"] = ["type": "boolean", "enum": [true]]
                required.append("ocr")
                tool["description"] = "Read one window using OCR. Set ocr to true."
            }
        default:
            guard let input = AutomationInput(toolName: name), allows(input) else { return nil }
            if !scopes.contains(.text) {
                for key in Self.textSelectors { fields.removeValue(forKey: key) }
            }
            if fields["pointer"] != nil {
                fields["pointer"] = ["type": "string", "enum": ["agent"], "default": "agent"]
            }
            if input == .scrollWindow {
                fields["unit"] = ["type": "string", "enum": ["fraction"]]
                required.append("unit")
                tool["description"] = "Scroll one accessible axis by a fraction of its range. Negative dy scrolls down."
            } else if input == .focus {
                tool["description"] = "Place the agent cursor in a window without raising it."
            }
        }
        if fields["window_id"] != nil {
            for key in ["window_id", "pid"] where !required.contains(key) { required.append(key) }
        }
        schema["properties"] = fields
        if !required.isEmpty { schema["required"] = required }
        tool["inputSchema"] = schema
        return tool
    }
}

// MARK: - HTTP parsing (minimal)

struct HTTPRequest: Sendable {
    private static let maximumHeaderBytes = 32 * 1024
    private static let maximumRequestBodyBytes = 2 * 1024 * 1024

    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    var jsonBody: [String: Any]? {
        guard !body.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    var pathOnly: String {
        guard let components = URLComponents(string: path) else {
            return path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        }
        return components.path
    }

    func queryParam(_ key: String) -> String? {
        URLComponents(string: path)?.queryItems?.first(where: { $0.name == key })?.value
    }

    static func tryParse(data: Data) throws -> HTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let separatorRange = data.range(of: separator) else {
            if data.count > maximumHeaderBytes {
                throw HTTPParseError.headersTooLarge
            }
            return nil
        }

        guard separatorRange.lowerBound <= maximumHeaderBytes else {
            throw HTTPParseError.headersTooLarge
        }

        let headerData = data.subdata(in: data.startIndex..<separatorRange.lowerBound)
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            throw HTTPParseError.invalidEncoding
        }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { throw HTTPParseError.invalidRequestLine }
        let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard requestParts.count == 3,
              requestParts[2].hasPrefix("HTTP/1.")
        else {
            throw HTTPParseError.invalidRequestLine
        }

        let method = String(requestParts[0]).uppercased()
        let path = String(requestParts[1])
        guard !method.isEmpty, path.hasPrefix("/") else {
            throw HTTPParseError.invalidRequestLine
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let separator = line.firstIndex(of: ":") else {
                throw HTTPParseError.invalidHeader
            }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { throw HTTPParseError.invalidHeader }
            guard headers[key] == nil else { throw HTTPParseError.invalidHeader }
            headers[key] = value
        }

        if headers["transfer-encoding"] != nil {
            throw HTTPParseError.unsupportedTransferEncoding
        }
        guard let contentLength = Int(headers["content-length"] ?? "0"), contentLength >= 0 else {
            throw HTTPParseError.invalidContentLength
        }
        guard contentLength <= maximumRequestBodyBytes else {
            throw HTTPParseError.bodyTooLarge
        }

        let bodyStart = separatorRange.upperBound
        let totalLength = bodyStart + contentLength
        guard data.count >= totalLength else { return nil }
        let body = data.subdata(in: bodyStart..<totalLength)
        return HTTPRequest(method: method, path: path, headers: headers, body: body)
    }
}

enum HTTPParseError: Error, LocalizedError, Sendable {
    case headersTooLarge
    case bodyTooLarge
    case invalidEncoding
    case invalidRequestLine
    case invalidHeader
    case invalidContentLength
    case unsupportedTransferEncoding

    var errorDescription: String? {
        switch self {
        case .headersTooLarge: "request headers too large"
        case .bodyTooLarge: "request body too large"
        case .invalidEncoding: "request is not valid UTF-8"
        case .invalidRequestLine: "invalid HTTP request line"
        case .invalidHeader: "invalid HTTP header"
        case .invalidContentLength: "invalid Content-Length"
        case .unsupportedTransferEncoding: "Transfer-Encoding is not supported"
        }
    }

    var status: Int {
        switch self {
        case .headersTooLarge, .bodyTooLarge: 413
        case .unsupportedTransferEncoding: 501
        default: 400
        }
    }
}

struct HTTPResponse {
    let status: Int
    let headers: [String: String]
    let body: Data

    func serialize() -> Data {
        var lines: [String] = []
        lines.append("HTTP/1.1 \(status) \(statusText(status))")
        var hdrs = headers
        hdrs["Content-Length"] = "\(body.count)"
        hdrs["Connection"] = "close"
        for (k, v) in hdrs {
            lines.append("\(k): \(v)")
        }
        lines.append("")
        let head = lines.joined(separator: "\r\n")
        var out = Data(head.utf8)
        out.append(Data("\r\n".utf8))
        out.append(body)
        return out
    }

    static func json(_ status: Int, _ obj: [String: Any]) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data()
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: data)
    }

    static func jsonAny(_ status: Int, _ obj: Any) -> HTTPResponse {
        let data: Data
        if JSONSerialization.isValidJSONObject(obj) {
            data = (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data()
        } else {
            data = Data()
        }
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: data)
    }

    static func text(_ status: Int, _ text: String) -> HTTPResponse {
        return HTTPResponse(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(text.utf8))
    }

    static func html(_ status: Int, _ html: String) -> HTTPResponse {
        return HTTPResponse(status: status, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(html.utf8))
    }
}

private func statusText(_ code: Int) -> String {
    switch code {
    case 200: return "OK"
    case 202: return "Accepted"
    case 204: return "No Content"
    case 400: return "Bad Request"
    case 401: return "Unauthorized"
    case 403: return "Forbidden"
    case 404: return "Not Found"
    case 409: return "Conflict"
    case 405: return "Method Not Allowed"
    case 413: return "Payload Too Large"
    case 501: return "Not Implemented"
    case 503: return "Service Unavailable"
    default: return "Error"
    }
}
