import CoreGraphics
import Foundation
import ImageIO

#if canImport(CoreAI) && !COMMAND_PANEL_TESTS
import CoreAI

@_cdecl("forge_log_gemma_coreai")
public func forge_log_gemma_coreai(_ msg: UnsafePointer<CChar>?) {}

@_cdecl("forge_rebuild_gemma_cache")
public func forge_rebuild_gemma_cache(_ path: UnsafePointer<CChar>?, _ reason: UnsafePointer<CChar>?) -> Int32 { 0 }

/// Direct in-process Gemma 4 E2B Vision grounder running on Apple Core AI (ANE)
/// + native C/Accelerate visual encoder (`vision.g4`). Zero LiteRT, zero Python,
/// zero child helper subprocess.
@available(macOS 27, *)
final class InProcessGemmaVision: @unchecked Sendable {
    private static let sharedLock = NSLock()
    private static var cachedShared: InProcessGemmaVision?
    static var shared: InProcessGemmaVision? {
        sharedLock.withLock {
            if let cachedShared { return cachedShared }
            let loaded = InProcessGemmaVision.available()
            cachedShared = loaded
            return loaded
        }
    }

    private let root: URL
    private let visionPath: String?
    private let gate = AsyncSerialGate()
    private let stateLock = NSLock()
    private var engine: OpaquePointer?
    private var tokenizer: GemmaSentencePieceBPE?
    private var idleTask: Task<Void, Never>?

    var hasVision: Bool { visionPath != nil }
    var isLoaded: Bool { stateLock.withLock { engine != nil } }

    private static let visualBudget = 140
    private static let describeVisualBudget = 280
    private static let expectedVisionBytes = 164_094_920

    private static let describeSystemPrompt = """
    You objectively describe what is literally visible inside the main content or video player area of a macOS screenshot.
    Ignore the browser tab bar, address bar, and sidebar video recommendations.
    Reply with ONE short JSON object and nothing else:
    {"reason":"2-3 concrete, factual sentences naming the exact visible application or website, readable on-screen text, UI layout, and any people or scenes inside the main video or content area"}
    Never guess or invent elements not clearly visible.
    """

    private static let systemPrompt = """
    You inspect a macOS window screenshot overlaid with a coordinate guide (x20..x80 left-to-right, y10..y90 top-to-bottom).
    Reply with ONE short JSON object and nothing else:
    - To locate a UI element, icon, link, or graphic point (e.g. a button, video player, or 50% midpoint of a progress bar):
      {"found":true,"label":"verbatim text or empty string if unlabeled","x_pct":50,"y_pct":50,"reason":"brief description of what is visible"}
    - To answer a visual scene check (e.g. whether something is shown on screen):
      {"found":true,"label":"","reason":"concise description of what is actually shown"}
    - If NOT visible in the image:
      {"found":false,"label":"","reason":"concise description of what IS actually shown"}
    Never invent text or objects not visible in the image, and never mention the coordinate grid in "reason".
    """

    static func defaultRoot() -> URL {
        VoiceModelPaths.resolveGemmaVisionRoot()
    }

    static func available(root: URL = defaultRoot()) -> InProcessGemmaVision? {
        let fm = FileManager.default
        let required = [
            "tokenizer.model",
            "layers.npy",
            "tree8.aimodel/main.mlirb",
            "drafter.aimodel/main.mlirb",
        ]
        guard required.allSatisfy({ fm.isReadableFile(atPath: root.appendingPathComponent($0).path) }) else {
            return nil
        }
        let visionURL = root.appendingPathComponent("vision.g4")
        let validVision: String?
        if let values = try? visionURL.resourceValues(forKeys: [.fileSizeKey, .isReadableKey]),
           values.fileSize == expectedVisionBytes, values.isReadable == true {
            validVision = visionURL.path
        } else {
            validVision = nil
        }
        return InProcessGemmaVision(root: root, visionPath: validVision)
    }

    private init(root: URL, visionPath: String?) {
        self.root = root
        self.visionPath = visionPath
    }

    deinit {
        if let eng = stateLock.withLock({ let e = engine; engine = nil; return e }) {
            g4_close(eng)
        }
    }

    func warm() {
        Task.detached(priority: .utility) { [self] in
            await warmAndWait()
        }
    }

    func warmAndWait() async {
        await gate.acquire()
        defer { gate.release() }
        _ = try? ensureLoadedLocked()
        scheduleIdleUnload()
    }

    func unload() {
        stateLock.withLock {
            idleTask?.cancel()
            idleTask = nil
        }
        Task.detached(priority: .utility) { [self] in
            await gate.acquire()
            defer { gate.release() }
            if let eng = stateLock.withLock({ let e = engine; engine = nil; return e }) {
                g4_close(eng)
            }
        }
    }

    private final class BraceStopper {
        let tok: GemmaSentencePieceBPE
        var seenCount = 0
        var depth = 1
        var inString = false
        var escaped = false
        init(_ tok: GemmaSentencePieceBPE) { self.tok = tok }
        func shouldStop(tokens: UnsafePointer<Int32>?, totalCount: Int) -> Bool {
            if Task.isCancelled { return true }
            guard let tokens, totalCount > seenCount else { return false }
            let delta = Array(UnsafeBufferPointer(start: tokens.advanced(by: seenCount), count: totalCount - seenCount))
            seenCount = totalCount
            let chunk = tok.decode(delta)
            for ch in chunk {
                if escaped { escaped = false; continue }
                if ch == "\\" && inString { escaped = true; continue }
                if ch == "\"" { inString.toggle(); continue }
                if !inString {
                    if ch == "{" { depth += 1 }
                    else if ch == "}" {
                        depth -= 1
                        if depth == 0 { return true }
                    }
                }
            }
            return false
        }
    }

    /// Pure-text Core AI ANE JSON tool planner using the already-loaded Gemma 4 E2B engine
    /// (`g4_stream`, `G4_TREE8`, 0 MB extra RAM). Powers offline / Qwen-unavailable fallback
    /// inside `VoiceAgentLoop` so websites ("Open X"), apps ("Open Safari"), clicks, typing,
    /// and screen queries work locally without Qwen.
    func planJSON(messages: [[String: String]], maxTokens: Int = 180) async throws -> String {
        try Task.checkCancellation()
        await gate.acquire()
        defer {
            scheduleIdleUnload()
            gate.release()
        }
        try Task.checkCancellation()

        let (eng, tok) = try ensureLoadedLocked()
        let tStart = ContinuousClock.now

        var prompt = ""
        for msg in messages {
            let role = (msg["role"] ?? "user").lowercased()
            let content = msg["content"] ?? ""
            if role == "system" {
                prompt += "<|turn>system\n\(content)<turn|>\n"
            } else if role == "assistant" {
                prompt += "<|turn>model\n<|channel>thought\n<channel|>\(content)<turn|>\n"
            } else {
                prompt += "<|turn>user\n\(content)<turn|>\n"
            }
        }
        prompt += "<|turn>model\n<|channel>thought\n<channel|>{"

        var ids = try tok.encodeChat(prompt, maxTokens: 3600)
        guard !ids.isEmpty else { throw CoreAIEngineError("empty Gemma planner prompt") }

        let limit = max(32, min(maxTokens, 320))
        var out = [Int32](repeating: 0, count: limit)
        var stats = G4Stats()
        var errBuf = [CChar](repeating: 0, count: 4096)
        let stopper = BraceStopper(tok)
        let ctxPtr = Unmanaged.passUnretained(stopper).toOpaque()

        let generated = Int(g4_stream(
            eng, &ids, Int32(ids.count), Int32(limit), Int32(G4_TREE8),
            &out, &stats, &errBuf,
            { ctx, prefilled, tokens, count, _ in
                guard prefilled != 0, let ctx else { return 0 }
                let s = Unmanaged<BraceStopper>.fromOpaque(ctx).takeUnretainedValue()
                return s.shouldStop(tokens: tokens, totalCount: Int(count)) ? 1 : 0
            },
            ctxPtr
        ))
        try Task.checkCancellation()
        guard generated > 0 else {
            let msg = String(cString: errBuf)
            throw CoreAIEngineError(msg.isEmpty ? "g4_stream returned \(generated)" : msg)
        }

        let rawJSON = "{" + tok.decode(Array(out.prefix(generated)))
        let totalMs = CCTrace.milliseconds(since: tStart)
        CCTrace.event("agent.gemma_plan", [
            "ms": totalMs,
            "prompt_tok": ids.count,
            "gen_tok": generated,
            "prefill_ms": Int(stats.prefill_ms.rounded()),
            "decode_ms": Int(stats.decode_ms.rounded()),
        ])
        return rawJSON
    }

    func inspect(frame: AgentVisualFrame, query: String, region: String, describeMode: Bool = false) async throws -> AgentVisualFinding {
        guard let visionPath else { throw CoreAIEngineError("vision.g4 unavailable") }
        try Task.checkCancellation()
        await gate.acquire()
        defer {
            scheduleIdleUnload()
            gate.release()
        }
        try Task.checkCancellation()

        let (eng, tok) = try ensureLoadedLocked()
        let tStart = ContinuousClock.now

        // 1. Decode frame JPEG and run native Accelerate INT8 visual encoder (vision.g4).
        // In describe mode, use the clean un-gridded frame at 2x resolution (280 visual tokens)
        // so video frames and app layouts are clearly readable without UI-grid clutter.
        let tVis0 = ContinuousClock.now
        let sourceJPEG = describeMode ? (frame.cleanJpegData ?? frame.jpegData) : frame.jpegData
        let budget = describeMode ? Self.describeVisualBudget : Self.visualBudget
        let encoded = try encodeVisual(jpeg: sourceJPEG, budget: budget, visionPath: visionPath)
        let visionMs = CCTrace.milliseconds(since: tVis0)
        try Task.checkCancellation()

        // 2. Build Gemma 4 E2B multimodal prompt with empty thought channel + leading `{`.
        // In describe mode, intentionally withhold the caller's target `query` from the 2B VLM
        // (blind objective description) so the small VLM cannot sycophantically echo the queried
        // concept onto unrelated apps (e.g. calling Gmail/Codex a "video editor"). The 35B planner
        // evaluates the unbiased description against the user's goal.
        let sysPrompt = describeMode ? Self.describeSystemPrompt : Self.systemPrompt
        let userText = describeMode
            ? "Describe literally what is shown inside the main content or video player area (\(region))."
            : "Window view (\(region)): \(query)"
        let prompt = "<|turn>system\n\(sysPrompt)<turn|>\n<|turn>user\n\n\n<|image|>\n\n\(userText)<turn|>\n<|turn>model\n<|channel>thought\n<channel|>{"
        let baseIDs = try tok.encodeChat(prompt, maxTokens: 3600)
        var ids = [Int32]()
        ids.reserveCapacity(baseIDs.count + encoded.rows)
        for id in baseIDs {
            if id == 258_880 {
                ids.append(255_999)
                for r in 0..<encoded.rows { ids.append(-1 - Int32(r)) }
            } else {
                ids.append(id)
            }
        }

        // 3. Stream Core AI ANE decode and stop immediately at the first balanced `}` or cancellation.
        let limit = describeMode ? 180 : 120
        var out = [Int32](repeating: 0, count: limit)
        var stats = G4Stats()
        var errBuf = [CChar](repeating: 0, count: 4096)
        let stopper = BraceStopper(tok)
        let ctxPtr = Unmanaged.passUnretained(stopper).toOpaque()

        let generated = Int(g4_stream_vision(
            eng, &ids, Int32(ids.count), Int32(limit), Int32(G4_TREE8),
            &out, &stats, &errBuf,
            { ctx, prefilled, tokens, count, _ in
                guard prefilled != 0, let ctx else { return 0 }
                let s = Unmanaged<BraceStopper>.fromOpaque(ctx).takeUnretainedValue()
                return s.shouldStop(tokens: tokens, totalCount: Int(count)) ? 1 : 0
            },
            ctxPtr, encoded.buffer, Int32(encoded.rows)
        ))
        try Task.checkCancellation()
        guard generated > 0 else {
            let msg = String(cString: errBuf)
            throw CoreAIEngineError(msg.isEmpty ? "g4_stream_vision returned \(generated)" : msg)
        }

        let rawJSON = "{" + tok.decode(Array(out.prefix(generated)))
        let totalMs = CCTrace.milliseconds(since: tStart)
        guard let parsed = AgentVisualFinding.parse(raw: rawJSON) else {
            CCTrace.event("agent.vision_local_malformed", ["ms": totalMs, "chars": rawJSON.count])
            throw QwenAdvisor.Failure.malformedOutput
        }
        let finding = describeMode
            ? AgentVisualFinding(found: !parsed.reason.isEmpty, label: "", xPct: nil, yPct: nil, reason: parsed.reason)
            : parsed
        CCTrace.event("agent.vision_local", [
            "ms": totalMs,
            "vision_ms": visionMs,
            "prefill_ms": Int(stats.prefill_ms.rounded()),
            "decode_ms": Int(stats.decode_ms.rounded()),
            "rows": encoded.rows,
            "describe": describeMode ? 1 : 0,
            "found": finding.found ? 1 : 0,
        ])
        return finding
    }

    private func encodeVisual(jpeg: Data, budget: Int, visionPath: String) throws -> (buffer: [Float], rows: Int) {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var sw = info[kCGImagePropertyPixelWidth] as? Int,
              var sh = info[kCGImagePropertyPixelHeight] as? Int,
              sw > 0, sh > 0 else {
            throw CoreAIEngineError("invalid visual frame JPEG")
        }
        if (info[kCGImagePropertyOrientation] as? Int ?? 1) >= 5 { swap(&sw, &sh) }
        let factor = sqrt(Double(budget) / Double(sw * sh))
        var gx = Int(Double(sw) * factor), gy = Int(Double(sh) * factor)
        if gx == 0 { gx = 1; gy = min(budget, max(1, sh / max(1, sw))) }
        if gy == 0 { gy = 1; gx = min(budget, max(1, sw / max(1, sh))) }
        let w = 48 * gx, h = 48 * gy
        let rowCount = gx * gy + 1
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(w, h),
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let rgba = ctx.data?.assumingMemoryBound(to: UInt8.self) else {
            throw CoreAIEngineError("failed to render image for Gemma Vision")
        }
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(rect)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: rect)

        var output = [Float](repeating: 0, count: rowCount * 1536)
        let got = withExtendedLifetime(ctx) {
            g4_vision(visionPath, rgba, Int32(w), Int32(h), &output)
        }
        guard got == rowCount, output.allSatisfy({ $0.isFinite }) else {
            throw CoreAIEngineError("g4_vision failed (\(got) != \(rowCount))")
        }
        return (output, rowCount)
    }

    private func ensureLoadedLocked() throws -> (OpaquePointer, GemmaSentencePieceBPE) {
        if let eng = stateLock.withLock({ engine }), let tok = stateLock.withLock({ tokenizer }) {
            return (eng, tok)
        }
        let warmupToken = CoreAIWarmupMonitor.begin("Gemma 4 E2B")
        defer { CoreAIWarmupMonitor.end(warmupToken) }
        let start = ContinuousClock.now
        let tok: GemmaSentencePieceBPE
        if let existingTok = stateLock.withLock({ tokenizer }) {
            tok = existingTok
        } else {
            tok = try GemmaSentencePieceBPE(modelURL: root.appendingPathComponent("tokenizer.model"))
            stateLock.withLock { tokenizer = tok }
        }
        var err = [CChar](repeating: 0, count: 4096)
        guard let eng = g4_open(root.path, &err) else {
            throw CoreAIEngineError("g4_open failed: \(String(cString: err))")
        }
        let ms = CCTrace.milliseconds(since: start)
        stateLock.withLock { engine = eng }
        CCTrace.event("gemma_vision.ane_ready", ["ms": ms])
        return (eng, tok)
    }

    private func scheduleIdleUnload() {
        stateLock.withLock {
            idleTask?.cancel()
            idleTask = Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .seconds(180))
                guard !Task.isCancelled else { return }
                self?.unload()
            }
        }
    }
}
#endif
