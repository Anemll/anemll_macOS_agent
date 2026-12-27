// Test suffix for check-whisper-parity.py, compiled in place of the worker's @main.
// Access its private bindings and cached step function without adding a trace API.
@main
struct WhisperParity {
    private static func read(_ b: BufferH) -> Data {
        let bytes = b.shape.reduce(1, *) * 2
        precondition(b.type == .float16 && b.surface.allocationSize >= bytes)
        b.surface.lock(options: .readOnly, seed: nil)
        defer { b.surface.unlock(options: .readOnly, seed: nil) }
        return Data(bytes: b.surface.baseAddress, count: bytes)
    }

    // Consume the actual host cache. IOSurface may pad rows and layers.
    private static func history(_ worker: Whisper, count: Int) -> Data {
        let buffer = worker.history.surface
        buffer.lock(options: .readOnly, seed: nil)
        defer { buffer.unlock(options: .readOnly, seed: nil) }
        var data = Data()
        for layer in 0..<24 {
            for slot in 0..<count {
                let offset = layer * worker.historyLayerBytes + slot * worker.historySlotBytes
                data.append(Data(bytes: buffer.baseAddress.advanced(by: offset), count: 768 * 2))
            }
        }
        return data
    }

    private static func checkPrefix(_ worker: Whisper, features: [Float16], folder: URL) async throws {
        let words = ["Safari", "MacTop", "Apple Neural Engine", "LiteRT", "Core ML", "Qwen",
                     "Gemma", "Forge Research", "Whisper", "EmbeddingGemma", "Accessibility",
                     "Terminal", "Finder", "Window Manager", "Voice Control"]
        let ids = [50360] + words.flatMap { worker.prompt([$0]).dropFirst().dropLast(2) }
        precondition(ids.count >= 33)
        for count in [4, 10, 33] {
            let prefix = ids.prefix(count)
            for batch in [false, true] {
                let tag = "prefix-\(count)-" + (batch ? "batch" : "sequential")
                func path(_ item: String) -> URL { folder.appendingPathComponent("\(tag)-\(item)") }
                // The encoder output stays fixed, but both runs must start
                // from empty history so a missing batched copy cannot pass.
                worker.loadFeatures(features)
                if batch {
                    let warmed = try await worker.warmHints(prefix)
                    precondition(warmed == count, "Expected a real batched prefill")
                } else {
                    for (p, token) in prefix.enumerated() { try await worker.step(token, at: p) }
                }
                try history(worker, count: count).write(to: path("history.f16"))
                try await worker.step(50257, at: count)
                let sot = try worker.sample(first: false, raw: true).0
                var logits = read(worker.logits)
                try await worker.step(50362, at: count + 1)
                let first = try worker.sample(first: true, raw: false).0
                logits.append(read(worker.logits))
                try logits.write(to: path("logits.f16"))
                try JSONEncoder().encode([sot, first]).write(to: path("sample.json"))
            }
        }
    }

    static func main() async throws {
        let args = CommandLine.arguments
        let worker = try await Whisper(URL(fileURLWithPath: args[1]))
        let folder = URL(fileURLWithPath: args[2], isDirectory: true)
        for name in args.dropFirst(3) where name != "--sequential-only" {
            let root = folder.appendingPathComponent(name, isDirectory: true)
            func path(_ file: String) -> URL { root.appendingPathComponent(file) }
            let pcm = try Data(contentsOf: path("input.pcm"))
            let features = try worker.mel.compute(pcm: pcm)
            let mel = features.withUnsafeBytes { Data($0) }
            try mel.write(to: path("mel.f16"))
            worker.loadFeatures(features)
            try await worker.encoder.run()
            try read(worker.encoder.outs[0]).write(to: path("cross.f16"))

            let hints = name == "hinted" ? ["Safari", "MacTop", "Apple Neural Engine"] : []
            var tokens = worker.prompt(hints)
            let first = tokens.count - 1
            let length = name == "boundary" ? 128 : first + 5
            var logits = Data(), deltas = Data()
            for p in 0..<length {
                try await worker.step(tokens[p], at: p)
                logits.append(read(worker.logits))
                deltas.append(read(worker.delta))
                if tokens.count < length && p >= first {
                    // Continue with fixed tokens after EOT for cache stress only.
                    let next = try worker.sample(first: p == first, raw: false).0
                    tokens.append(name == "boundary" || next == 50256 ? (p * 4093) % 50256 : next)
                }
            }
            try logits.write(to: path("logits.f16"))
            try deltas.write(to: path("delta.f16"))
            try JSONEncoder().encode(tokens).write(to: path("tokens.json"))
            print("Core AI", name, tokens.count, "steps")
            if !args.contains("--sequential-only") {
                try await checkPrefix(worker, features: features, folder: root)
            }
        }
    }
}
