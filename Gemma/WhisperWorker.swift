import Foundation
import CoreAI
import IOSurface

private struct Request: Decodable {
    let id: String
    let pcm: Data
    let candidates: [String]
}
private struct Reply: Encodable {
    let id: String
    let transcript: String
    let confidence: Float
    let silence: Float
    static func rejected(_ id: String) -> Self {
        Self(id:id,transcript:"",confidence:0,silence:1)
    }
}

// A single producer reads both request and cancellation frames. Exactly one
// reply is owed per accepted request, even when decoding is interrupted.
private final class SpeechChannel: @unchecked Sendable {
    private struct Cancel: Decodable { let cancel: String }
    private let lock = NSLock()
    private var active: String?
    private var stopped = false
    var cancelled: Bool { lock.withLock { stopped } }

    func finish(_ reply: Reply) -> Reply {
        lock.withLock {
            defer { active = nil; stopped = false }
            return stopped ? .rejected(reply.id) : reply
        }
    }

    func requests() -> AsyncStream<Request> {
        AsyncStream { continuation in
            DispatchQueue.global(qos:.userInitiated).async { [self] in
                defer { continuation.finish() }
                let decoder = JSONDecoder()
                while let line = readLine() {
                    guard line.utf8.count <= 1100000 else { exit(2) }
                    let data = Data(line.utf8)
                    if let cancel = try? decoder.decode(Cancel.self, from:data) {
                        lock.withLock { if active == cancel.cancel { stopped = true } }
                        continue
                    }
                    guard let request = try? decoder.decode(Request.self,from:data),
                          UUID(uuidString:request.id) != nil, request.candidates.count <= 24,
                          (2560...768000).contains(request.pcm.count), request.pcm.count % 2 == 0
                    else { exit(2) }
                    lock.withLock {
                        guard active == nil else { exit(2) }
                        active = request.id
                    }
                    continuation.yield(request)
                }
            }
        }
    }
}

private final class Whisper {
    let encoder: BindingH
    let decoder: BindingH
    let prefill: BindingH?
    let mel: WhisperMel
    let vocabulary: [Data]
    let pieces: [Data:Int]
    let suppressed: [Bool]
    let audio, token, position, history, mask, logits, delta: BufferH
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

    init(_ root: URL) async throws {
        func computeUnit(_ name: String) -> ComputeUnitKind {
            #if WHISPER_CHECKS
            let key = "WHISPER_" + name.uppercased() + "_COMPUTE"
            let raw = ProcessInfo.processInfo.environment[key] ?? ProcessInfo.processInfo.environment["WHISPER_COMPUTE"]
            if raw == "ane" { return .neuralEngine }
            if raw == "cpu" { return .cpu }
            #endif
            return name == "encode" ? .neuralEngine : .gpu
        }
        func model(_ name: String) async throws -> FunctionH {
            let url = root.appendingPathComponent(name + ".aimodel")
            let m = try await AIModel(contentsOf:url,options:SpecializationOptions(preferredComputeUnitKind:computeUnit(name)))
            guard let fn = try m.loadFunction(named:name) else { throw BridgeError(name) }
            let f = FunctionH(fn:fn,model:ModelH(model:m,path:url.path),name:name)
            #if WHISPER_CHECKS
            fputs(f.describe() + "\n",stderr)
            #endif
            return f
        }
        func half(_ shape: [Int], strides: [Int]? = nil) throws -> BufferH {
            try BufferH(type:.float16,shape:shape,strides:strides)
        }
        let enc = try await model("encode"), dec = try await model("decode")
        mel = try WhisperMel(filters:Data(contentsOf:root.appendingPathComponent("mel.bin")))
        vocabulary = try JSONDecoder().decode([Data].self,from:Data(contentsOf:root.appendingPathComponent("vocabulary.json")))
        guard vocabulary.count == 50257 else { throw BridgeError("vocabulary") }
        // Exclude 50256 (<|endoftext|>) so untrusted hints can never inject EOT.
        let pieceMap = Dictionary(vocabulary.prefix(50256).enumerated().map { ($0.element,$0.offset) },uniquingKeysWith:min)
        guard (0..<256).allSatisfy({ pieceMap[Data([UInt8($0)])] != nil }) else { throw BridgeError("vocabulary") }
        pieces = pieceMap
        var nst = [Bool](repeating:false,count:50257)
        for symbol in Self.nonSpeechTokens {
            for variant in [symbol, " " + symbol] {
                if let id = pieceMap[Data(variant.utf8)] { nst[id] = true }
            }
        }
        for variant in [" -", " '"] {
            if let id = pieceMap[Data(variant.utf8)] { nst[id] = true }
        }
        suppressed = nst
        audio = try half([1,80,3000],strides:enc.inputs["mel"]?.strides)
        let cross = try half([24,1500,768],strides:enc.outputs["cross"]?.strides)
        encoder = try BindingH(f:enc,inNames:["mel"],ins:[audio],outNames:["cross"],outs:[cross],stNames:[],sts:[])
        token = try BufferH(type:.int32,shape:[1,1],strides:nil)
        position = try BufferH(type:.int32,shape:[1,1],strides:nil)
        history = try half([24,127,768],strides:dec.inputs["history"]?.strides)
        mask = try half([1,1,1,128],strides:dec.inputs["mask"]?.strides)
        logits = try half([1,1,51864],strides:dec.outputs["logits"]?.strides)
        delta = try half([24,1,768],strides:dec.outputs["delta"]?.strides)
        guard audio.strides.count == 3, audio.strides[2] == 1, audio.strides[1] >= 3000,
              history.strides.count == 3, history.strides[2] == 1, history.strides[1] >= 768,
              delta.strides.count == 3, delta.strides[2] == 1, delta.strides[0] >= 768,
              mask.strides.last == 1, logits.strides.last == 1 else { throw BridgeError("strides") }
        audioRowStride = audio.strides[1]
        historyLayerBytes = history.strides[0] * 2
        historySlotBytes = history.strides[1] * 2
        deltaLayerBytes = delta.strides[0] * 2
        decoder = try BindingH(f:dec,inNames:["token","position","cross","history","mask"],
                               ins:[token,position,cross,history,mask],outNames:["logits","delta"],
                               outs:[logits,delta],stNames:[],sts:[])
        // The old single-step asset remains usable. The new entry point shares
        // decoder weights and emits only the hint keys and values, never logits.
        if let fn = try dec.model.model.loadFunction(named:"prefill") {
            let f = FunctionH(fn:fn,model:dec.model,name:"prefill")
            let ids = try BufferH(type:.int32,shape:[1,33],strides:f.inputs["token"]?.strides)
            let positions = try BufferH(type:.int32,shape:[1,33],strides:f.inputs["position"]?.strides)
            let causal = try half([1,1,33,33],strides:f.inputs["causal"]?.strides)
            let values = try half([24,33,768],strides:f.outputs["delta"]?.strides)
            positions.surface.lock(options:[],seed:nil)
            causal.surface.lock(options:[],seed:nil)
            for row in 0..<33 {
                positions.surface.baseAddress.assumingMemoryBound(to:Int32.self)[row] = Int32(row)
                for col in 0..<33 {
                    causal.surface.baseAddress.assumingMemoryBound(to:Float16.self)[row*causal.strides[2]+col] =
                        col > row ? -10000 : 0
                }
            }
            causal.surface.unlock(options:[],seed:nil)
            positions.surface.unlock(options:[],seed:nil)
            prefill = try BindingH(f:f,inNames:["token","position","cross","causal"],
                ins:[ids,positions,cross,causal],outNames:["delta"],outs:[values],stNames:[],sts:[])
        } else { prefill = nil }
    }

    // Only consume the real positions. The final SOT and no-timestamps
    // tokens run through step() to preserve silence and first-word scores.
    func warmHints(_ ids: ArraySlice<Int>) async throws -> Int {
        guard let prefill, ids.count >= 4, ids.count <= 33 else { return 0 }
        let tokens = prefill.ins[0], values = prefill.outs[0]
        tokens.surface.lock(options:[],seed:nil)
        let buffer = tokens.surface.baseAddress.assumingMemoryBound(to:Int32.self)
        buffer.update(repeating:0,count:33)
        for (i,id) in ids.enumerated() { buffer[i] = Int32(id) }
        tokens.surface.unlock(options:[],seed:nil)
        try await prefill.run()
        history.surface.lock(options:[],seed:nil)
        values.surface.lock(options:.readOnly,seed:nil)
        for layer in 0..<24 {
            for slot in 0..<ids.count {
                memcpy(history.surface.baseAddress.advanced(by:layer*historyLayerBytes + slot*historySlotBytes),
                       values.surface.baseAddress.advanced(by:(layer*values.strides[0]+slot*values.strides[1])*2),1536)
            }
        }
        values.surface.unlock(options:.readOnly,seed:nil)
        history.surface.unlock(options:[],seed:nil)
        return ids.count
    }

    // The English checkpoint stores byte sequences in merge priority order.
    func prompt(_ hints: [String]) -> [Int] {
        var result = [Int]()
        for hint in hints {
            guard !hint.isEmpty, hint.utf8.count <= 64 else { continue }
            let text = (result.isEmpty ? " " : ", ") + hint
            var ids = [Int]()
            for match in text.matches(of:#/ ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+/#) {
                var fragments = match.0.utf8.map { Data([$0]) }
                while fragments.count > 1 {
                    var best = Int.max, index = 0
                    for i in 1..<fragments.count {
                        if let id = pieces[fragments[i-1] + fragments[i]], id < best { best = id; index = i }
                    }
                    if best == Int.max { break }
                    let tail = fragments.remove(at:index)
                    fragments[index-1] += tail
                }
                ids += fragments.compactMap { pieces[$0] }
            }
            if result.count + ids.count > 32 { break }
            result += ids
        }
        return (result.isEmpty ? [] : [50360] + result) + [50257,50362]
    }

    func step(_ id: Int, at p: Int) async throws {
        for (buffer,value) in [(token,id),(position,p)] {
            buffer.surface.lock(options:[],seed:nil)
            buffer.surface.baseAddress.storeBytes(of:Int32(value),as:Int32.self)
            buffer.surface.unlock(options:[],seed:nil)
        }
        mask.surface.lock(options:[],seed:nil)
        let m = mask.surface.baseAddress.assumingMemoryBound(to:Float16.self)
        for i in 0..<128 { m[i] = i < p || i == 127 ? 0 : -10000 }
        mask.surface.unlock(options:[],seed:nil)
        try await decoder.run()
        if p >= 127 { return }
        history.surface.lock(options:[],seed:nil)
        delta.surface.lock(options:.readOnly,seed:nil)
        for layer in 0..<24 {
            memcpy(history.surface.baseAddress.advanced(by:layer*historyLayerBytes + p*historySlotBytes),
                   delta.surface.baseAddress.advanced(by:layer*deltaLayerBytes),1536)
        }
        delta.surface.unlock(options:.readOnly,seed:nil)
        history.surface.unlock(options:[],seed:nil)
    }

    func sample(first: Bool, raw: Bool) throws -> (Int,Float) {
        logits.surface.lock(options:.readOnly,seed:nil)
        defer { logits.surface.unlock(options:.readOnly,seed:nil) }
        let scores = logits.surface.baseAddress.assumingMemoryBound(to:Float16.self)
        var winner = 0, best = -Float.infinity, sum:Float = 0
        let n = raw ? 51864 : 50257
        for i in 0..<n {
            let score = Float(scores[i])
            guard score.isFinite else { throw BridgeError("nonfinite logits") }
            guard raw || (!suppressed[i] && (!first || (i != 50256 && i != 220))) else { continue }
            if score > best { best = score; winner = i }
        }
        guard best.isFinite else { throw BridgeError("nonfinite logits") }
        for i in 0..<n where raw || (!suppressed[i] && (!first || (i != 50256 && i != 220))) {
            let d = Float(scores[i]) - best
            if d > -18 { sum += expf(d) }
        }
        let prob = (raw ? expf(Float(scores[50361])-best) : 1) / sum
        guard sum.isFinite, sum > 0, prob.isFinite else { throw BridgeError("nonfinite logits") }
        return (winner,prob)
    }

    private static func isLooping(_ tokens: [Int]) -> Bool {
        let n = tokens.count
        if n >= 4 && tokens[n-1] == tokens[n-2] && tokens[n-2] == tokens[n-3] && tokens[n-3] == tokens[n-4] {
            return true
        }
        for k in 2...12 where n >= 3 * k {
            if tokens[(n-k)..<n].elementsEqual(tokens[(n-2*k)..<(n-k)]) &&
               tokens[(n-2*k)..<(n-k)].elementsEqual(tokens[(n-3*k)..<(n-2*k)]) {
                return true
            }
        }
        return false
    }

    // Reject unusable waveforms before recognizing an apparent command.
    // A hint can reduce Whisper's no-speech score even for random noise.
    private static func plausible(_ pcm: Data) -> Bool {
        pcm.withUnsafeBytes { bytes in
            let samples = bytes.count / 2
            var clipped = 0, crossings = 0, peak = 0, previous = 0
            var energy = 0, voiced = 0
            for i in 0..<samples {
                let v = Int(bytes.loadUnaligned(fromByteOffset:2*i,as:Int16.self))
                energy += v*v
                if i % 320 == 319 {
                    // At least three 20 ms frames above the host's -46 dBFS floor.
                    // A click can be full scale but lasts only one or two frames.
                    if energy >= 320 * 164 * 164 { voiced += 1 }
                    energy = 0
                }
                if abs(v) >= 32760 { clipped += 1 }
                if (v < 0) != (previous < 0) { crossings += 1 }
                previous = v
                peak = max(peak,abs(v))
            }
            return voiced >= 3 && peak >= 128 && clipped * 10 < samples && crossings * 100 < samples * 42
        }
    }

    func loadFeatures(_ features: [Float16]) {
        precondition(features.count == 80 * 3000)
        audio.surface.lock(options:[],seed:nil)
        features.withUnsafeBytes { data in
            let src = data.baseAddress!
            let dst = audio.surface.baseAddress
            let rowBytes = 3000 * 2
            let strideBytes = audioRowStride * 2
            if strideBytes == rowBytes {
                dst.copyMemory(from:src,byteCount:data.count)
            } else {
                memset(dst,0,audio.surface.allocationSize)
                for row in 0..<80 {
                    dst.advanced(by:row*strideBytes).copyMemory(from:src.advanced(by:row*rowBytes),byteCount:rowBytes)
                }
            }
        }
        audio.surface.unlock(options:[],seed:nil)
        history.surface.lock(options:[],seed:nil)
        memset(history.surface.baseAddress,0,history.surface.allocationSize)
        history.surface.unlock(options:[],seed:nil)
    }

    func transcribe(_ request: Request, channel: SpeechChannel) async throws -> Reply {
        guard !channel.cancelled, Self.plausible(request.pcm) else { return .rejected(request.id) }
        #if WHISPER_CHECKS
        let t0 = ContinuousClock.now
        #endif
        let features = try mel.compute(pcm:request.pcm)
        #if WHISPER_CHECKS
        let tMel = ContinuousClock.now
        #endif
        loadFeatures(features)
        try await encoder.run()
        if channel.cancelled { return .rejected(request.id) }
        #if WHISPER_CHECKS
        let tEnc = ContinuousClock.now
        var tPrefill = tEnc
        #endif
        var prefix = prompt(request.candidates)
        let prefixCount = prefix.count
        var emitted = [Int]()
        var bytes = Data(), total:Float = 0, silence:Float = 0, count = 0
        let firstStep = try await warmHints(prefix.dropLast(2))
        for p in firstStep..<128 {
            if channel.cancelled { return .rejected(request.id) }
            let id = prefix[p]
            try await step(id,at:p)
            if id == 50257 { silence = try sample(first:false,raw:true).1 }
            if p + 1 < prefixCount { continue }
            #if WHISPER_CHECKS
            if count == 0 { tPrefill = ContinuousClock.now }
            #endif
            let (selected,probability) = try sample(first:count == 0,raw:false)
            if selected == 50256 {
                #if WHISPER_CHECKS
                let tEnd = ContinuousClock.now
                func ms(_ a: ContinuousClock.Instant, _ b: ContinuousClock.Instant) -> Double {
                    let c = a.duration(to:b).components
                    return Double(c.seconds) * 1000 + Double(c.attoseconds) * 1e-15
                }
                fputs(String(format:"STAGE mel=%.2f enc=%.2f prefill=%.2f(%d) dec=%.2f(%d)\n",
                             ms(t0,tMel),ms(tMel,tEnc),ms(tEnc,tPrefill),prefixCount,ms(tPrefill,tEnd),count),stderr)
                #endif
                guard let text = String(data:bytes,encoding:.utf8)?
                    .trimmingCharacters(in:.whitespacesAndNewlines) else {
                    return Reply(id:request.id,transcript:"",confidence:0,silence:silence)
                }
                return Reply(id:request.id,transcript:text,confidence:total / Float(max(count,1)),silence:silence)
            }
            bytes += vocabulary[selected]
            prefix.append(selected)
            emitted.append(selected)
            total += probability
            count += 1
            if Self.isLooping(emitted) {
                return Reply(id:request.id,transcript:"",confidence:0,silence:max(silence,1))
            }
        }
        return Reply(id:request.id,transcript:"",confidence:0,silence:1)
    }
}

@main struct WhisperWorker {
    static func main() async {
        do {
            guard CommandLine.arguments.count == 2 else { exit(2) }
            let model = try await Whisper(URL(fileURLWithPath:CommandLine.arguments[1]))
            let channel = SpeechChannel()
            // Specialize on synthetic silence during warm-up, before the
            // six-second deadline for the first user utterance starts.
            model.loadFeatures([Float16](repeating:-1.5,count:80*3000))
            try await model.encoder.run()
            _ = try await model.warmHints([50360,220,220,220])
            try await model.step(50257,at:0)
            print("READY")
            fflush(stdout)
            for await request in channel.requests() {
                let reply = channel.finish(try await model.transcribe(request,channel:channel))
                var frame = try JSONEncoder().encode(reply)
                frame.append(10)
                try FileHandle.standardOutput.write(contentsOf:frame)
            }
        } catch {
            #if WHISPER_CHECKS
            fputs("Whisper checks failed \(error)\n",stderr)
            #endif
            exit(1)
        }
    }
}
