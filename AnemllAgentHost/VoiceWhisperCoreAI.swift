import Accelerate
import Foundation

/// Whisper small.en log-mel frontend (mono 16 kHz Int16 PCM -> [1, 80, 3000] Float16).
final class WhisperMelEngine: @unchecked Sendable {
    enum Failure: Error { case invalidFilters, invalidPCM }
    private let filters: [Float]
    private let basis: [Float]

    init(filters: Data) throws {
        guard filters.count == 80 * 201 * 4 else { throw Failure.invalidFilters }
        let bank = filters.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 4).map {
                Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self)))
            }
        }
        guard bank.allSatisfy({ (0...1).contains($0) }),
              (0..<80).allSatisfy({ bank[($0 * 201)..<(($0 + 1) * 201)].contains { $0 > 0 } })
        else { throw Failure.invalidFilters }
        self.filters = bank

        var matrix = [Float](repeating: 0, count: 400 * 402)
        for t in 0..<400 {
            let angle = Double(t) * (2 * Double.pi / 400)
            let scale = (1 - cos(angle)) / 65536
            for bin in 0...200 {
                let phase = angle * Double(bin)
                let i = t * 402 + bin * 2
                matrix[i] = Float(scale * cos(phase))
                matrix[i + 1] = Float(-scale * sin(phase))
            }
        }
        basis = matrix
    }

    func compute(pcm: Data) throws -> [Float16] {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2), pcm.count <= 24 * 16000 * 2
        else { throw Failure.invalidPCM }
        let length = pcm.count / 2
        let frames = min(3000, (length + 200 + 159) / 160)
        var padded = [Float](repeating: 0, count: length + 600)
        pcm.withUnsafeBytes { bytes in
            for i in 0..<length {
                padded[200 + i] = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: 2 * i, as: Int16.self)))
            }
        }
        for j in 1...200 { padded[200 - j] = padded[200 + j] }
        var windows = [Float](repeating: 0, count: frames * 400)
        windows.withUnsafeMutableBufferPointer { destination in
            padded.withUnsafeBufferPointer { source in
                for i in 0..<frames {
                    (destination.baseAddress! + i * 400).update(from: source.baseAddress! + i * 160, count: 400)
                }
            }
        }
        var spectrum = [Float](repeating: 0, count: frames * 402)
        cblas_sgemm(
            CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(frames), 402, 400,
            1, windows, 400, basis, 402, 0, &spectrum, 402
        )
        var power = [Float](repeating: 0, count: frames * 201)
        for i in power.indices {
            let real = spectrum[2 * i], imag = spectrum[2 * i + 1]
            power[i] = real * real + imag * imag
        }
        var mel = [Float](repeating: 0, count: 80 * 3000)
        cblas_sgemm(
            CblasRowMajor, CblasNoTrans, CblasTrans, 80, Int32(frames), 201,
            1, filters, 201, power, 201, 0, &mel, 3000
        )
        var floor: Float = 1e-10
        var count = Int32(mel.count)
        mel.withUnsafeMutableBufferPointer { buffer in
            let x = buffer.baseAddress!
            vDSP_vthr(x, 1, &floor, x, 1, vDSP_Length(buffer.count))
            vvlog10f(x, x, &count)
            vDSP_maxv(x, 1, &floor, vDSP_Length(buffer.count))
        }
        floor -= 8
        return mel.map { Float16((max(floor, $0) + 4) * 0.25) }
    }
}

#if canImport(CoreAI) && !COMMAND_PANEL_TESTS
import CoreAI
import IOSurface

/// Direct in-process Core AI Whisper small.en engine (encoder on ANE, decoder +
/// batched hint prefill on GPU). Eliminates the `AgentWhisper` helper subprocess.
@available(macOS 27, *)
private final class WhisperCoreAIEngine: @unchecked Sendable {
    let encoder: CoreAIBinding
    let decoder: CoreAIBinding
    let prefill: CoreAIBinding?
    let mel: WhisperMelEngine
    let vocabulary: [Data]
    let pieces: [Data: Int]
    let suppressed: [Bool]
    let audio, token, position, history, mask, logits, delta: CoreAIBuffer
    let audioRowStride: Int
    let historyLayerBytes: Int
    let historySlotBytes: Int
    let deltaLayerBytes: Int

    private static let nonSpeechTokens = [
        "\"", "#", "(", ")", "*", "+", "/", ":", ";", "<", "=", ">", "@", "[", "\\", "]", "^",
        "_", "`", "{", "|", "}", "~", "「", "」", "『", "』", "<<", ">>", "<<<", ">>>", "--",
        "---", "-(", "-[", "('", "(\"", "((", "))", "(((", ")))", "[[", "]]", "{{", "}}", "♪♪",
        "♪♪♪", "♩", "♪", "♫", "♬", "♭", "♮", "♯",
    ]

    init(root: URL) async throws {
        func loadFunction(_ name: String, compute: ComputeUnitKind) async throws -> CoreAIFunction {
            let url = root.appendingPathComponent(name + ".aimodel")
            let m = try await AIModel(contentsOf: url, options: SpecializationOptions(preferredComputeUnitKind: compute))
            guard let fn = try m.loadFunction(named: name) else { throw CoreAIEngineError(name) }
            return CoreAIFunction(fn: fn, model: CoreAIModelBox(model: m, path: url.path), name: name)
        }
        func half(_ shape: [Int], strides: [Int]? = nil) throws -> CoreAIBuffer {
            try CoreAIBuffer(type: .float16, shape: shape, strides: strides)
        }

        let enc = try await loadFunction("encode", compute: .neuralEngine)
        let dec = try await loadFunction("decode", compute: .gpu)
        mel = try WhisperMelEngine(filters: Data(contentsOf: root.appendingPathComponent("mel.bin")))
        vocabulary = try JSONDecoder().decode([Data].self, from: Data(contentsOf: root.appendingPathComponent("vocabulary.json")))
        guard vocabulary.count == 50257 else { throw CoreAIEngineError("vocabulary") }
        // Exclude 50256 (<|endoftext|>) so untrusted hints can never inject EOT.
        let pieceMap = Dictionary(vocabulary.prefix(50256).enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        guard (0..<256).allSatisfy({ pieceMap[Data([UInt8($0)])] != nil }) else { throw CoreAIEngineError("vocabulary") }
        pieces = pieceMap

        var nst = [Bool](repeating: false, count: 50257)
        for symbol in Self.nonSpeechTokens {
            for variant in [symbol, " " + symbol] {
                if let id = pieceMap[Data(variant.utf8)] { nst[id] = true }
            }
        }
        for variant in [" -", " '"] {
            if let id = pieceMap[Data(variant.utf8)] { nst[id] = true }
        }
        suppressed = nst

        audio = try half([1, 80, 3000], strides: enc.inputs["mel"]?.strides)
        let cross = try half([24, 1500, 768], strides: enc.outputs["cross"]?.strides)
        encoder = try CoreAIBinding(function: enc, inNames: ["mel"], ins: [audio], outNames: ["cross"], outs: [cross])

        token = try CoreAIBuffer(type: .int32, shape: [1, 1])
        position = try CoreAIBuffer(type: .int32, shape: [1, 1])
        history = try half([24, 127, 768], strides: dec.inputs["history"]?.strides)
        mask = try half([1, 1, 1, 128], strides: dec.inputs["mask"]?.strides)
        logits = try half([1, 1, 51864], strides: dec.outputs["logits"]?.strides)
        delta = try half([24, 1, 768], strides: dec.outputs["delta"]?.strides)

        guard audio.strides.count == 3, audio.strides[2] == 1, audio.strides[1] >= 3000,
              history.strides.count == 3, history.strides[2] == 1, history.strides[1] >= 768,
              delta.strides.count == 3, delta.strides[2] == 1, delta.strides[0] >= 768,
              mask.strides.last == 1, logits.strides.last == 1 else {
            throw CoreAIEngineError("whisper strides")
        }
        audioRowStride = audio.strides[1]
        historyLayerBytes = history.strides[0] * 2
        historySlotBytes = history.strides[1] * 2
        deltaLayerBytes = delta.strides[0] * 2

        decoder = try CoreAIBinding(
            function: dec,
            inNames: ["token", "position", "cross", "history", "mask"],
            ins: [token, position, cross, history, mask],
            outNames: ["logits", "delta"],
            outs: [logits, delta]
        )

        if let fn = try dec.model.model.loadFunction(named: "prefill") {
            let f = CoreAIFunction(fn: fn, model: dec.model, name: "prefill")
            let ids = try CoreAIBuffer(type: .int32, shape: [1, 33], strides: f.inputs["token"]?.strides)
            let positions = try CoreAIBuffer(type: .int32, shape: [1, 33], strides: f.inputs["position"]?.strides)
            let causal = try half([1, 1, 33, 33], strides: f.inputs["causal"]?.strides)
            let values = try half([24, 33, 768], strides: f.outputs["delta"]?.strides)
            positions.surface.lock(options: [], seed: nil)
            causal.surface.lock(options: [], seed: nil)
            for row in 0..<33 {
                positions.surface.baseAddress.assumingMemoryBound(to: Int32.self)[row] = Int32(row)
                for col in 0..<33 {
                    causal.surface.baseAddress.assumingMemoryBound(to: Float16.self)[row * causal.strides[2] + col] =
                        col > row ? -10000 : 0
                }
            }
            causal.surface.unlock(options: [], seed: nil)
            positions.surface.unlock(options: [], seed: nil)
            prefill = try CoreAIBinding(
                function: f,
                inNames: ["token", "position", "cross", "causal"],
                ins: [ids, positions, cross, causal],
                outNames: ["delta"],
                outs: [values]
            )
        } else {
            prefill = nil
        }
    }

    func warmUp() async throws {
        loadFeatures([Float16](repeating: -1.5, count: 80 * 3000))
        try await encoder.run()
        _ = try await warmHints([50360, 220, 220, 220])
        try await step(50257, at: 0)
    }

    func warmHints(_ ids: ArraySlice<Int>) async throws -> Int {
        guard let prefill, ids.count >= 4, ids.count <= 33 else { return 0 }
        let tokens = prefill.ins[0], values = prefill.outs[0]
        tokens.surface.lock(options: [], seed: nil)
        let buffer = tokens.surface.baseAddress.assumingMemoryBound(to: Int32.self)
        buffer.update(repeating: 0, count: 33)
        for (i, id) in ids.enumerated() { buffer[i] = Int32(id) }
        tokens.surface.unlock(options: [], seed: nil)
        try await prefill.run()
        history.surface.lock(options: [], seed: nil)
        values.surface.lock(options: .readOnly, seed: nil)
        for layer in 0..<24 {
            for slot in 0..<ids.count {
                memcpy(
                    history.surface.baseAddress.advanced(by: layer * historyLayerBytes + slot * historySlotBytes),
                    values.surface.baseAddress.advanced(by: (layer * values.strides[0] + slot * values.strides[1]) * 2),
                    1536
                )
            }
        }
        values.surface.unlock(options: .readOnly, seed: nil)
        history.surface.unlock(options: [], seed: nil)
        return ids.count
    }

    func prompt(_ hints: [String]) -> [Int] {
        var result = [Int]()
        for hint in hints {
            guard !hint.isEmpty, hint.utf8.count <= 64 else { continue }
            let text = (result.isEmpty ? " " : ", ") + hint
            var ids = [Int]()
            for match in text.matches(of: #/ ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+/#) {
                var fragments = match.0.utf8.map { Data([$0]) }
                while fragments.count > 1 {
                    var best = Int.max, index = 0
                    for i in 1..<fragments.count {
                        if let id = pieces[fragments[i - 1] + fragments[i]], id < best { best = id; index = i }
                    }
                    if best == Int.max { break }
                    let tail = fragments.remove(at: index)
                    fragments[index - 1] += tail
                }
                ids += fragments.compactMap { pieces[$0] }
            }
            if result.count + ids.count > 32 { break }
            result += ids
        }
        return (result.isEmpty ? [] : [50360] + result) + [50257, 50362]
    }

    func step(_ id: Int, at p: Int) async throws {
        for (buffer, value) in [(token, id), (position, p)] {
            buffer.surface.lock(options: [], seed: nil)
            buffer.surface.baseAddress.storeBytes(of: Int32(value), as: Int32.self)
            buffer.surface.unlock(options: [], seed: nil)
        }
        mask.surface.lock(options: [], seed: nil)
        let m = mask.surface.baseAddress.assumingMemoryBound(to: Float16.self)
        for i in 0..<128 { m[i] = i < p || i == 127 ? 0 : -10000 }
        mask.surface.unlock(options: [], seed: nil)
        try await decoder.run()
        if p >= 127 { return }
        history.surface.lock(options: [], seed: nil)
        delta.surface.lock(options: .readOnly, seed: nil)
        for layer in 0..<24 {
            memcpy(
                history.surface.baseAddress.advanced(by: layer * historyLayerBytes + p * historySlotBytes),
                delta.surface.baseAddress.advanced(by: layer * deltaLayerBytes),
                1536
            )
        }
        delta.surface.unlock(options: .readOnly, seed: nil)
        history.surface.unlock(options: [], seed: nil)
    }

    func sample(first: Bool, raw: Bool) throws -> (Int, Float) {
        logits.surface.lock(options: .readOnly, seed: nil)
        defer { logits.surface.unlock(options: .readOnly, seed: nil) }
        let scores = logits.surface.baseAddress.assumingMemoryBound(to: Float16.self)
        var winner = 0, best = -Float.infinity, sum: Float = 0
        let n = raw ? 51864 : 50257
        for i in 0..<n {
            let score = Float(scores[i])
            guard score.isFinite else { throw CoreAIEngineError("nonfinite logits") }
            guard raw || (!suppressed[i] && (!first || (i != 50256 && i != 220))) else { continue }
            if score > best { best = score; winner = i }
        }
        guard best.isFinite else { throw CoreAIEngineError("nonfinite logits") }
        for i in 0..<n where raw || (!suppressed[i] && (!first || (i != 50256 && i != 220))) {
            let d = Float(scores[i]) - best
            if d > -18 { sum += expf(d) }
        }
        let prob = (raw ? expf(Float(scores[50361]) - best) : 1) / sum
        guard sum.isFinite, sum > 0, prob.isFinite else { throw CoreAIEngineError("nonfinite logits") }
        return (winner, prob)
    }

    private static func isLooping(_ tokens: [Int]) -> Bool {
        let n = tokens.count
        if n >= 4 && tokens[n - 1] == tokens[n - 2] && tokens[n - 2] == tokens[n - 3] && tokens[n - 3] == tokens[n - 4] {
            return true
        }
        for k in 2...12 where n >= 3 * k {
            if tokens[(n - k)..<n].elementsEqual(tokens[(n - 2 * k)..<(n - k)]) &&
               tokens[(n - 2 * k)..<(n - k)].elementsEqual(tokens[(n - 3 * k)..<(n - 2 * k)]) {
                return true
            }
        }
        return false
    }

    private static func plausible(_ pcm: Data) -> Bool {
        pcm.withUnsafeBytes { bytes in
            let samples = bytes.count / 2
            var clipped = 0, crossings = 0, peak = 0, previous = 0
            var energy = 0, voiced = 0
            for i in 0..<samples {
                let v = Int(bytes.loadUnaligned(fromByteOffset: 2 * i, as: Int16.self))
                energy += v * v
                if i % 320 == 319 {
                    if energy >= 320 * 164 * 164 { voiced += 1 }
                    energy = 0
                }
                if abs(v) >= 32760 { clipped += 1 }
                if (v < 0) != (previous < 0) { crossings += 1 }
                previous = v
                peak = max(peak, abs(v))
            }
            return voiced >= 3 && peak >= 128 && clipped * 10 < samples && crossings * 100 < samples * 42
        }
    }

    func loadFeatures(_ features: [Float16]) {
        precondition(features.count == 80 * 3000)
        audio.surface.lock(options: [], seed: nil)
        features.withUnsafeBytes { data in
            let src = data.baseAddress!
            let dst = audio.surface.baseAddress
            let rowBytes = 3000 * 2
            let strideBytes = audioRowStride * 2
            if strideBytes == rowBytes {
                dst.copyMemory(from: src, byteCount: data.count)
            } else {
                memset(dst, 0, audio.surface.allocationSize)
                for row in 0..<80 {
                    dst.advanced(by: row * strideBytes).copyMemory(from: src.advanced(by: row * rowBytes), byteCount: rowBytes)
                }
            }
        }
        audio.surface.unlock(options: [], seed: nil)
        history.surface.lock(options: [], seed: nil)
        memset(history.surface.baseAddress, 0, history.surface.allocationSize)
        history.surface.unlock(options: [], seed: nil)
    }

    func transcribe(id: String, pcm: Data, hints: [String]) async throws -> WhisperReading {
        guard !Task.isCancelled else { throw CancellationError() }
        guard (2560...768000).contains(pcm.count), pcm.count.isMultiple(of: 2), Self.plausible(pcm) else {
            return WhisperReading(id: id, transcript: "", confidence: 0, silence: 1)
        }
        let features = try mel.compute(pcm: pcm)
        guard !Task.isCancelled else { throw CancellationError() }
        loadFeatures(features)
        try await encoder.run()
        guard !Task.isCancelled else { throw CancellationError() }

        var prefix = prompt(hints)
        let prefixCount = prefix.count
        var emitted = [Int]()
        var bytes = Data()
        var total: Float = 0, silence: Float = 0, count = 0
        let firstStep = try await warmHints(prefix.dropLast(2))
        for p in firstStep..<128 {
            guard !Task.isCancelled else { throw CancellationError() }
            let tok = prefix[p]
            try await step(tok, at: p)
            if tok == 50257 { silence = try sample(first: false, raw: true).1 }
            if p + 1 < prefixCount { continue }
            let (selected, probability) = try sample(first: count == 0, raw: false)
            if selected == 50256 {
                guard let text = String(data: bytes, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) else {
                    return WhisperReading(id: id, transcript: "", confidence: 0, silence: silence)
                }
                return WhisperReading(id: id, transcript: text, confidence: total / Float(max(count, 1)), silence: silence)
            }
            bytes += vocabulary[selected]
            prefix.append(selected)
            emitted.append(selected)
            total += probability
            count += 1
            if Self.isLooping(emitted) {
                return WhisperReading(id: id, transcript: "", confidence: 0, silence: max(silence, 1))
            }
        }
        return WhisperReading(id: id, transcript: "", confidence: 0, silence: 1)
    }
}

/// Thread-safe in-process Whisper transcriber conforming directly to `SpeechTranscribing`.
/// Serializes Core AI IOSurface access via `AsyncSerialGate` and unloads after 120 s idle.
@available(macOS 27, *)
final class InProcessWhisper: SpeechTranscribing, @unchecked Sendable {
    private static let sharedLock = NSLock()
    private static var cachedShared: InProcessWhisper?
    static var shared: InProcessWhisper? {
        sharedLock.withLock {
            if let cachedShared { return cachedShared }
            let loaded = InProcessWhisper.available()
            cachedShared = loaded
            return loaded
        }
    }

    private let root: URL
    private let gate = AsyncSerialGate()
    private let stateLock = NSLock()
    private var engine: WhisperCoreAIEngine?
    private var idleTask: Task<Void, Never>?

    var isLoaded: Bool {
        stateLock.withLock { engine != nil }
    }

    static func defaultRoot() -> URL {
        VoiceModelPaths.resolveWhisperRoot()
    }

    static func available(root: URL = defaultRoot()) -> InProcessWhisper? {
        let fm = FileManager.default
        let files = ["encode.aimodel/main.mlirb", "decode.aimodel/main.mlirb", "mel.bin", "vocabulary.json"]
        guard files.allSatisfy({ fm.isReadableFile(atPath: root.appendingPathComponent($0).path) }) else {
            return nil
        }
        return InProcessWhisper(root: root)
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
        }
        Task.detached(priority: .utility) { [self] in
            await gate.acquire()
            defer { gate.release() }
            stateLock.withLock { engine = nil }
        }
    }

    func transcribe(_ clip: SpeechClip, hints: [String]) async throws -> WhisperReading {
        guard hints.count <= 24 else {
            throw VoiceFailure("Local Whisper is unavailable. Check the Core AI speech model.")
        }
        let pcm = try clip.pcm16()
        try Task.checkCancellation()
        await gate.acquire()
        defer {
            scheduleIdleUnload()
            gate.release()
        }
        try Task.checkCancellation()
        let loaded = try await ensureLoadedLocked()
        let id = UUID().uuidString
        return try await loaded.transcribe(id: id, pcm: pcm, hints: hints)
    }

    private func ensureLoadedLocked() async throws -> WhisperCoreAIEngine {
        if let existing = stateLock.withLock({ engine }) { return existing }
        let warmupToken = CoreAIWarmupMonitor.begin("Whisper")
        defer { CoreAIWarmupMonitor.end(warmupToken) }
        let start = ContinuousClock.now
        let created = try await WhisperCoreAIEngine(root: root)
        try await created.warmUp()
        let ms = CCTrace.milliseconds(since: start)
        stateLock.withLock { engine = created }
        CCTrace.event("whisper.ane_ready", ["ms": ms, "prefill": created.prefill != nil ? 1 : 0])
        return created
    }

    private func scheduleIdleUnload() {
        stateLock.withLock {
            idleTask?.cancel()
            idleTask = Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .seconds(120))
                guard !Task.isCancelled else { return }
                self?.unload()
            }
        }
    }
}
#endif
