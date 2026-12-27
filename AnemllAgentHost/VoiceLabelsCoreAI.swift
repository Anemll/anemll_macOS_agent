import Accelerate
import Foundation

/// Pure-Swift SentencePiece BPE tokenizer for Gemma / EmbeddingGemma 2 (`tokenizer.model`).
/// Parses the 4.6 MB protobuf directly in-process with zero C++ SentencePiece dependency.
final class GemmaSentencePieceBPE: @unchecked Sendable {
    enum Failure: Error { case invalidModel, invalidInput }

    private struct Piece {
        let id: Int32
        let score: Float
    }

    private let vocab: [String: Piece]
    private let idToPiece: [String]
    private let specialTokens: [(token: String, id: Int32)]
    private let byteTokens: [Int32]
    let bosID: Int32 = 2
    let eosID: Int32 = 1

    init(modelURL: URL) throws {
        let data = try Data(contentsOf: modelURL, options: .mappedIfSafe)
        var map = [String: Piece]()
        map.reserveCapacity(262_144)
        var piecesByID = [String]()
        piecesByID.reserveCapacity(262_144)
        var specials = [(token: String, id: Int32)]()
        var bytes = [Int32](repeating: 3, count: 256)
        var count = 0

        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                throw Failure.invalidModel
            }
            let len = raw.count
            var pos = 0

            @inline(__always)
            func readVarint(_ p: inout Int, limit: Int) throws -> UInt64 {
                var val: UInt64 = 0
                var shift: UInt64 = 0
                while p < limit {
                    let b = base[p]
                    p += 1
                    val |= UInt64(b & 0x7F) << shift
                    if (b & 0x80) == 0 { return val }
                    shift += 7
                    if shift >= 64 { throw Failure.invalidModel }
                }
                throw Failure.invalidModel
            }

            while pos < len {
                let tag = try readVarint(&pos, limit: len)
                let field = tag >> 3
                let wire = tag & 7
                switch wire {
                case 0:
                    _ = try readVarint(&pos, limit: len)
                case 1:
                    pos += 8
                case 5:
                    pos += 4
                case 2:
                    let chunkLen = Int(try readVarint(&pos, limit: len))
                    guard chunkLen >= 0, pos + chunkLen <= len else { throw Failure.invalidModel }
                    let end = pos + chunkLen
                    if field == 1 {
                        var p = pos
                        var pieceStr = ""
                        var score: Float = 0
                        var pType: UInt64 = 1
                        while p < end {
                            let pt = try readVarint(&p, limit: end)
                            let pf = pt >> 3
                            let pw = pt & 7
                            switch pw {
                            case 0:
                                let v = try readVarint(&p, limit: end)
                                if pf == 3 { pType = v }
                            case 1:
                                p += 8
                            case 5:
                                guard p + 4 <= end else { throw Failure.invalidModel }
                                if pf == 2 {
                                    let bits = UInt32(base[p])
                                        | (UInt32(base[p + 1]) << 8)
                                        | (UInt32(base[p + 2]) << 16)
                                        | (UInt32(base[p + 3]) << 24)
                                    score = Float(bitPattern: bits)
                                }
                                p += 4
                            case 2:
                                let slen = Int(try readVarint(&p, limit: end))
                                guard slen >= 0, p + slen <= end else { throw Failure.invalidModel }
                                if pf == 1 {
                                    pieceStr = String(
                                        decoding: UnsafeBufferPointer(start: base.advanced(by: p), count: slen),
                                        as: UTF8.self
                                    )
                                }
                                p += slen
                            default:
                                throw Failure.invalidModel
                            }
                        }
                        let id = Int32(count)
                        piecesByID.append(pieceStr)
                        if pType == 1 {
                            map[pieceStr] = Piece(id: id, score: score)
                        } else if pType == 4, !pieceStr.hasPrefix("<unused"), !pieceStr.isEmpty {
                            // Include newline/tab user-defined pieces with highest merge priority,
                            // and record Gemma 4 chat/multimodal control tokens for encodeChat().
                            if pieceStr.allSatisfy({ $0 == "\n" || $0 == "\t" }) {
                                map[pieceStr] = Piece(id: id, score: 0)
                            } else if pieceStr.hasPrefix("<|") || pieceStr.hasSuffix("|>") {
                                specials.append((pieceStr, id))
                            }
                        } else if pType == 6, pieceStr.count == 6,
                                  pieceStr.hasPrefix("<0x"), pieceStr.hasSuffix(">") {
                            let hex = pieceStr.dropFirst(3).dropLast()
                            if let b = Int(hex, radix: 16), (0..<256).contains(b) {
                                bytes[b] = id
                            }
                        }
                        count += 1
                    }
                    pos = end
                default:
                    throw Failure.invalidModel
                }
            }
        }

        guard count == 262_144 else { throw Failure.invalidModel }
        self.vocab = map
        self.idToPiece = piecesByID
        // Match longer special tokens first (e.g. <|image|> before <|image>).
        self.specialTokens = specials.sorted { $0.token.count > $1.token.count }
        self.byteTokens = bytes
    }

    private func encodeSegment(_ text: String, into ids: inout [Int32]) {
        guard !text.isEmpty else { return }
        // SentencePiece normalizer: identity + replace ASCII space with U+2581 (no dummy prefix).
        let normalized = text.replacingOccurrences(of: " ", with: "\u{2581}")
        var syms = normalized.unicodeScalars.map(String.init)
        while syms.count > 1 {
            var bestScore: Float = -Float.infinity
            var bestIndex = -1
            for i in 0..<(syms.count - 1) {
                if let hit = vocab[syms[i] + syms[i + 1]], hit.score > bestScore {
                    bestScore = hit.score
                    bestIndex = i
                }
            }
            if bestIndex < 0 { break }
            syms[bestIndex] += syms[bestIndex + 1]
            syms.remove(at: bestIndex + 1)
        }
        for s in syms {
            if let hit = vocab[s] {
                ids.append(hit.id)
            } else {
                for b in s.utf8 {
                    ids.append(byteTokens[Int(b)])
                }
            }
        }
    }

    func encode(_ text: String, maxTokens: Int = 320) throws -> [Int32] {
        guard !text.isEmpty, text.utf8.count <= 512, !text.contains("\0") else {
            throw Failure.invalidInput
        }
        var ids = [Int32]()
        ids.reserveCapacity(text.count / 2 + 4)
        ids.append(bosID)
        encodeSegment(text, into: &ids)
        ids.append(eosID)
        guard ids.count > 2, ids.count <= maxTokens else { throw Failure.invalidInput }
        return ids
    }

    /// Encodes a Gemma 4 chat/multimodal prompt containing special markers (`<|turn>`,
    /// `<turn|>`, `<|channel>`, `<channel|>`, `<|image|>`) without appending `<eos>`.
    func encodeChat(_ text: String, maxTokens: Int = 4096) throws -> [Int32] {
        guard !text.isEmpty, !text.contains("\0") else { throw Failure.invalidInput }
        var ids = [Int32]()
        ids.reserveCapacity(text.count / 2 + 8)
        ids.append(bosID)
        var cursor = text.startIndex
        var plainStart = cursor
        while cursor < text.endIndex {
            var matched: (token: String, id: Int32)? = nil
            if text[cursor] == "<" {
                for sp in specialTokens {
                    if text[cursor...].hasPrefix(sp.token) {
                        matched = sp
                        break
                    }
                }
            }
            if let sp = matched {
                if plainStart < cursor {
                    encodeSegment(String(text[plainStart..<cursor]), into: &ids)
                }
                ids.append(sp.id)
                cursor = text.index(cursor, offsetBy: sp.token.count)
                plainStart = cursor
            } else {
                cursor = text.index(after: cursor)
            }
        }
        if plainStart < text.endIndex {
            encodeSegment(String(text[plainStart..<text.endIndex]), into: &ids)
        }
        guard ids.count > 1, ids.count <= maxTokens else { throw Failure.invalidInput }
        return ids
    }

    /// Decodes Gemma 4 token IDs back to UTF-8 text (handling `<0xXX>` byte fallback and `▁`).
    func decode(_ ids: [Int32]) -> String {
        var rawBytes = [UInt8]()
        rawBytes.reserveCapacity(ids.count * 4)
        for rawID in ids {
            let idx = Int(rawID)
            guard idx >= 0, idx < idToPiece.count else { continue }
            if idx == Int(bosID) || idx == Int(eosID) || idx == 0 { continue }
            let piece = idToPiece[idx]
            if piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">"),
               let b = UInt8(piece.dropFirst(3).dropLast(), radix: 16) {
                rawBytes.append(b)
            } else if piece.hasPrefix("<|") && piece.hasSuffix("|>") {
                continue
            } else {
                rawBytes.append(contentsOf: piece.replacingOccurrences(of: "\u{2581}", with: " ").utf8)
            }
        }
        return String(decoding: rawBytes, as: UTF8.self)
    }
}

/// Persistent thread-safe LRU cache for 768-dim L2-normalized EmbeddingGemma 2 document vectors.
/// Capacity 2,048 entries (~6 MB RAM) survives engine idle unloads so pre-embedded apps,
/// controls, tabs, and menus remain instantaneously scoreable via Accelerate `vDSP_dotpr`.
final class SemanticVectorCache: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var vectors = [String: [Float]]()
    private var order = [String]()

    init(capacity: Int = 2048) {
        self.capacity = max(64, capacity)
    }

    func get(_ key: String) -> [Float]? {
        lock.withLock {
            guard let vec = vectors[key] else { return nil }
            return vec
        }
    }

    func contains(_ key: String) -> Bool {
        lock.withLock { vectors[key] != nil }
    }

    func set(_ key: String, vector: [Float]) {
        lock.withLock {
            if vectors[key] != nil {
                vectors[key] = vector
                return
            }
            if order.count >= capacity {
                let evicted = order.removeFirst()
                vectors.removeValue(forKey: evicted)
            }
            vectors[key] = vector
            order.append(key)
        }
    }

    var count: Int { lock.withLock { vectors.count } }

    /// Fast SIMD cosine similarity between two L2-normalized 768-dim vectors (<0.0001 ms).
    static func dot(_ a: [Float], _ b: [Float]) -> Double {
        let n = min(a.count, b.count)
        guard n > 0 else { return 0 }
        var result: Float = 0
        vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(n))
        return Double(result)
    }
}

#if canImport(CoreAI) && !COMMAND_PANEL_TESTS
import CoreAI
import IOSurface

/// Direct in-process Core AI EmbeddingGemma 2 engine on the Apple Neural Engine.
/// Eliminates the `AgentLabels` helper subprocess and C++ SentencePiece dependency.
@available(macOS 27, *)
private final class LabelsCoreAIEngine: @unchecked Sendable {
    enum Failure: Error { case invalidTable, invalidModel, invalidInput, invalidVector }
    enum Role { case query, document }

    private struct TensorSpec: Decodable {
        let shape: [Int]
        let dtype: String
        let data_offsets: [Int]
    }
    private struct TableHeader: Decodable {
        let weight: TensorSpec
        let scale: TensorSpec
        enum CodingKeys: String, CodingKey {
            case weight = "embed_tokens.weight"
            case scale = "embed_scale"
        }
    }
    private struct EmbeddingTable {
        let bytes: Data
        let start: Int
        let scale: Float

        init(url: URL) throws {
            bytes = try Data(contentsOf: url, options: .alwaysMapped)
            guard bytes.count >= 8 else { throw Failure.invalidTable }
            let length = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
            guard length > 0, length <= 65_536, bytes.count == 8 + Int(length) + 268_435_460 else {
                throw Failure.invalidTable
            }
            start = 8 + Int(length)
            let header = try JSONDecoder().decode(TableHeader.self, from: bytes[8..<start])
            guard header.weight.dtype == "BF16", header.weight.shape == [262_144, 512],
                  header.weight.data_offsets == [0, 268_435_456],
                  header.scale.dtype == "F32", header.scale.shape == [1],
                  header.scale.data_offsets == [268_435_456, 268_435_460] else {
                throw Failure.invalidTable
            }
            scale = bytes.suffix(4).withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
            guard scale.isFinite, abs(scale - sqrt(512)) < 0.001 else { throw Failure.invalidTable }
        }

        func fill(_ ids: [Int32], input: CoreAIBuffer, mask: CoreAIBuffer) throws {
            guard ids.count <= 320, ids.allSatisfy({ $0 >= 0 && $0 < 262_144 }) else {
                throw Failure.invalidInput
            }
            let values = input.surface
            let visible = mask.surface
            values.lock(options: [], seed: nil)
            visible.lock(options: [], seed: nil)
            defer {
                visible.unlock(options: [], seed: nil)
                values.unlock(options: [], seed: nil)
            }
            memset(values.baseAddress, 0, values.allocationSize)
            memset(visible.baseAddress, 0, visible.allocationSize)
            let output = values.baseAddress.assumingMemoryBound(to: Float16.self)
            let flags = visible.baseAddress.assumingMemoryBound(to: Float16.self)
            bytes.withUnsafeBytes { data in
                for (i, id) in ids.enumerated() {
                    let offset = start + Int(id) * 1024
                    flags[i] = 1
                    for j in 0..<512 {
                        let bits = data.loadUnaligned(fromByteOffset: offset + 2 * j, as: UInt16.self)
                        output[i * 512 + j] = Float16(Float(bitPattern: UInt32(bits) << 16) * scale)
                    }
                }
            }
        }
    }

    private let table: EmbeddingTable
    private let tokenizer: GemmaSentencePieceBPE
    private let input: CoreAIBuffer
    private let mask: CoreAIBuffer
    private let output: CoreAIBuffer
    private let binding: CoreAIBinding
    private let vectorCache: SemanticVectorCache

    init(root: URL, cache: SemanticVectorCache) async throws {
        self.vectorCache = cache
        let host = root.appendingPathComponent("ane/host")
        table = try EmbeddingTable(url: host.appendingPathComponent("embed_tokens.safetensors"))
        tokenizer = try GemmaSentencePieceBPE(modelURL: host.appendingPathComponent("tokenizer.model"))
        let package = root.appendingPathComponent("ane/text_embeds_s320/text_embeds_s320.aimodel")
        let options = SpecializationOptions(preferredComputeUnitKind: .neuralEngine)
        let model = try await AIModel(contentsOf: package, options: options)
        let name = "text_embeds_s320"
        guard let fn = try model.loadFunction(named: name) else { throw Failure.invalidModel }
        let function = CoreAIFunction(fn: fn, model: CoreAIModelBox(model: model, path: package.path), name: name)
        guard function.outputOrder.count == 1,
              let spec = function.outputs[function.outputOrder[0]], !spec.dynamic,
              spec.shape == [1, 768] || spec.shape == [768],
              spec.type == .float16 || spec.type == .float32 else {
            throw Failure.invalidModel
        }
        input = try CoreAIBuffer(type: .float16, shape: [1, 320, 512])
        mask = try CoreAIBuffer(type: .float16, shape: [1, 320])
        output = try CoreAIBuffer(type: spec.type, shape: spec.shape)
        binding = try CoreAIBinding(
            function: function,
            inNames: ["inputs_embeds", "attention_mask"],
            ins: [input, mask],
            outNames: function.outputOrder,
            outs: [output]
        )
    }

    func embed(_ text: String, role: Role) async throws -> [Float] {
        try Task.checkCancellation()
        if role == .document, let cached = vectorCache.get(text) {
            return cached
        }
        let prefix = role == .query ? "task: search result | query: " : "title: none | text: "
        let prefixed = text.hasPrefix(prefix) ? text : prefix + text
        let ids = try tokenizer.encode(prefixed, maxTokens: 320)
        try table.fill(ids, input: input, mask: mask)
        try await binding.run()
        try Task.checkCancellation()

        let surface = output.surface
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let vector: [Float]
        if output.type == .float16 {
            let p = surface.baseAddress.assumingMemoryBound(to: Float16.self)
            vector = (0..<768).map { Float(p[$0]) }
        } else {
            let p = surface.baseAddress.assumingMemoryBound(to: Float.self)
            vector = Array(UnsafeBufferPointer(start: p, count: 768))
        }
        let norm = sqrt(vector.reduce(Float(0)) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 0 else { throw Failure.invalidVector }
        let normalized = vector.map { $0 / norm }
        if role == .document {
            vectorCache.set(text, vector: normalized)
        }
        return normalized
    }
}

/// Thread-safe in-process EmbeddingGemma 2 label matcher & shared semantic index on ANE.
@available(macOS 27, *)
final class InProcessLabels: LabelIndexing, @unchecked Sendable {
    private static let sharedLock = NSLock()
    private static var cachedShared: InProcessLabels?
    static var shared: InProcessLabels? {
        sharedLock.withLock {
            if let cachedShared { return cachedShared }
            let loaded = InProcessLabels.available()
            cachedShared = loaded
            return loaded
        }
    }

    private let root: URL
    private let vectorCache = SemanticVectorCache(capacity: 2048)
    private let gate = AsyncSerialGate()
    private let stateLock = NSLock()
    private var engine: LabelsCoreAIEngine?
    private var idleTask: Task<Void, Never>?
    private var backgroundTask: Task<Void, Never>?

    var isReady: Bool {
        stateLock.withLock { engine != nil }
    }

    static func defaultRoot() -> URL {
        VoiceModelPaths.resolveEmbeddingsRoot()
    }

    static func available(root: URL = defaultRoot()) -> InProcessLabels? {
        let fm = FileManager.default
        let ane = root.appendingPathComponent("ane")
        let required = [
            "host/tokenizer.model",
            "host/embed_tokens.safetensors",
            "text_embeds_s320/text_embeds_s320.aimodel/main.mlirb"
        ]
        guard required.allSatisfy({ fm.isReadableFile(atPath: ane.appendingPathComponent($0).path) }) else {
            return nil
        }
        return InProcessLabels(root: root)
    }

    init(root: URL) { self.root = root }

    func warm() {
        Task.detached(priority: .utility) { [self] in
            await warmAndWait()
        }
    }

    func warmAndWait() async {
        await gate.acquire()
        defer { gate.release() }
        _ = try? await ensureLoadedLocked()
        scheduleIdleUnload()
    }

    func unload() {
        stateLock.withLock {
            idleTask?.cancel()
            idleTask = nil
            backgroundTask?.cancel()
            backgroundTask = nil
        }
        Task.detached(priority: .utility) { [self] in
            await gate.acquire()
            defer { gate.release() }
            stateLock.withLock { engine = nil }
        }
    }

    /// Pre-embeds uncached labels asynchronously in small preemptible slices (zero turn-time blocking).
    /// Vectors persist in the 2,048-entry `SemanticVectorCache` even across engine idle unloads.
    func indexInBackground(_ rawLabels: [String]) {
        let missing = Array(Set(rawLabels.compactMap { raw -> String? in
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...180).contains(t.utf8.count), !vectorCache.contains(t) else { return nil }
            return t
        })).prefix(220)
        guard !missing.isEmpty else { return }
        let list = Array(missing)
        let task = Task.detached(priority: .utility) { [self] in
            for start in stride(from: 0, to: list.count, by: 4) {
                guard !Task.isCancelled else { return }
                let batch = list[start..<min(start + 4, list.count)]
                await gate.acquire()
                do {
                    let loaded = try await ensureLoadedLocked()
                    for label in batch where !Task.isCancelled && !vectorCache.contains(label) {
                        _ = try? await loaded.embed(label, role: .document)
                    }
                } catch {}
                scheduleIdleUnload()
                gate.release()
                await Task.yield()
            }
        }
        stateLock.withLock {
            backgroundTask?.cancel()
            backgroundTask = task
        }
    }

    /// Fast semantic similarity scoring for the agentic loop, Jeff v4 shortlist, and world snapshot.
    /// Runs 1 ANE query pass (~8–12 ms), scores ALL cached candidates via `vDSP_dotpr` (<0.1 ms),
    /// and embeds at most `maxUncached` uncached candidates so foreground turns are never stalled.
    func semanticScores(query: String, candidates: [String], maxUncached: Int = 8) async -> [Double]? {
        let cleanQuery = String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(480))
        guard !cleanQuery.isEmpty, !candidates.isEmpty else { return nil }
        await gate.acquire()
        defer {
            scheduleIdleUnload()
            gate.release()
        }
        guard !Task.isCancelled, let loaded = try? await ensureLoadedLocked(),
              let qVec = try? await loaded.embed(cleanQuery, role: .query) else { return nil }
        var uncachedUsed = 0
        var scores = [Double]()
        scores.reserveCapacity(candidates.count)
        for raw in candidates {
            let key = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180))
            guard !key.isEmpty else { scores.append(0); continue }
            if let cached = vectorCache.get(key) {
                scores.append(SemanticVectorCache.dot(cached, qVec))
            } else if uncachedUsed < maxUncached, !Task.isCancelled,
                      let vec = try? await loaded.embed(key, role: .document) {
                uncachedUsed += 1
                scores.append(SemanticVectorCache.dot(vec, qVec))
            } else {
                scores.append(0)
            }
        }
        return scores
    }

    func prepare(_ names: [String]) async throws {
        guard (1...ScreenLabels.maxLabels).contains(names.count) else {
            throw VoiceFailure("Native label matching is unavailable.")
        }
        // Small slices let foreground match requests preempt background indexing.
        for start in stride(from: 0, to: names.count, by: 4) {
            try Task.checkCancellation()
            let batch = Array(names[start..<min(start + 4, names.count)])
            await gate.acquire()
            defer {
                scheduleIdleUnload()
                gate.release()
            }
            try Task.checkCancellation()
            let loaded = try await ensureLoadedLocked()
            for label in batch where (1...180).contains(label.utf8.count) {
                try Task.checkCancellation()
                _ = try await loaded.embed(label, role: .document)
            }
        }
    }

    func match(_ query: String, labels: [String], clip: SpeechClip?) async throws -> SpeechReading {
        guard ScreenLabels.accepts(query),
              (1...ScreenLabels.maxLabels).contains(labels.count),
              labels.allSatisfy({ (1...180).contains($0.utf8.count) }) else {
            throw VoiceFailure("Native label matching is unavailable.")
        }
        try Task.checkCancellation()
        await gate.acquire()
        defer {
            scheduleIdleUnload()
            gate.release()
        }
        try Task.checkCancellation()
        let loaded = try await ensureLoadedLocked()
        let qVec = try await loaded.embed(query, role: .query)
        var scores = [Double]()
        scores.reserveCapacity(labels.count)
        for label in labels {
            try Task.checkCancellation()
            let dVec = try await loaded.embed(label, role: .document)
            scores.append(SemanticVectorCache.dot(dVec, qVec))
        }
        return SpeechReading(id: UUID().uuidString, gemma: "", scores: scores, audio: nil)
    }

    private func ensureLoadedLocked() async throws -> LabelsCoreAIEngine {
        if let existing = stateLock.withLock({ engine }) { return existing }
        let warmupToken = CoreAIWarmupMonitor.begin("EmbeddingGemma 2")
        defer { CoreAIWarmupMonitor.end(warmupToken) }
        let start = ContinuousClock.now
        let created = try await LabelsCoreAIEngine(root: root, cache: vectorCache)
        _ = try await created.embed("warm", role: .query)
        let ms = CCTrace.milliseconds(since: start)
        stateLock.withLock { engine = created }
        CCTrace.event("labels.ane_ready", ["ms": ms, "cached": vectorCache.count])
        return created
    }

    private func scheduleIdleUnload() {
        stateLock.withLock {
            idleTask?.cancel()
            idleTask = Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .seconds(300))
                guard !Task.isCancelled else { return }
                self?.unload()
            }
        }
    }
}
#endif
