import Foundation
import CoreAI
import IOSurface

/// Native text retrieval for the installed ANEMLL EmbeddingGemma 2 export.
/// Reuses Forge's Core AI buffers and SentencePiece tokenizer. The index
/// receives immutable strings only. It has no desktop or networking APIs.
/// Each instance is owned by a single serial worker.
final class NativeTextIndex {
    enum Failure: Error {
        case invalidTable, tokenizer, invalidModel, invalidInput, invalidVector
    }
    enum Role { case query, document }

    private struct Tensor: Decodable {
        let shape: [Int]
        let dtype: String
        let data_offsets: [Int]
    }
    private struct Header: Decodable {
        let weight: Tensor
        let scale: Tensor
        enum CodingKeys: String,CodingKey {
            case weight = "embed_tokens.weight"
            case scale = "embed_scale"
        }
    }
    private struct Table {
        let bytes: Data
        let start: Int
        let scale: Float
        init(url: URL) throws {
            bytes = try Data(contentsOf:url,options:.alwaysMapped)
            guard bytes.count >= 8 else { throw Failure.invalidTable }
            let length = bytes.withUnsafeBytes { $0.loadUnaligned(as:UInt64.self) }
            guard length > 0, length <= 65536, bytes.count == 8 + Int(length) + 268435460
                else { throw Failure.invalidTable }
            start = 8 + Int(length)
            let header = try JSONDecoder().decode(Header.self,from:bytes[8..<start])
            guard header.weight.dtype == "BF16", header.weight.shape == [262144,512],
                  header.weight.data_offsets == [0,268435456],
                  header.scale.dtype == "F32", header.scale.shape == [1],
                  header.scale.data_offsets == [268435456,268435460] else { throw Failure.invalidTable }
            scale = bytes.suffix(4).withUnsafeBytes { $0.loadUnaligned(as:Float.self) }
            guard scale.isFinite, abs(scale - sqrt(512)) < 0.001 else { throw Failure.invalidTable }
        }

        func fill(_ ids: [Int32], input: BufferH, mask: BufferH) throws {
            guard ids.count <= 320, ids.allSatisfy({ $0 >= 0 && $0 < 262144 }) else { throw Failure.invalidInput }
            let values = input.surface, visible = mask.surface
            values.lock(options:[],seed:nil)
            visible.lock(options:[],seed:nil)
            defer {
                visible.unlock(options:[],seed:nil)
                values.unlock(options:[],seed:nil)
            }
            memset(values.baseAddress,0,values.allocationSize)
            memset(visible.baseAddress,0,visible.allocationSize)
            let output = values.baseAddress.assumingMemoryBound(to:Float16.self)
            let flags = visible.baseAddress.assumingMemoryBound(to:Float16.self)
            bytes.withUnsafeBytes { data in
                for (i,id) in ids.enumerated() {
                    let offset = start + Int(id) * 1024
                    flags[i] = 1
                    for j in 0..<512 {
                        // Safetensors rows need not be aligned in this export.
                        let bits = data.loadUnaligned(fromByteOffset:offset + 2*j,as:UInt16.self)
                        output[i*512+j] = Float16(Float(bitPattern:UInt32(bits) << 16) * scale)
                    }
                }
            }
        }
    }

    private let table: Table
    private let tokenizer: UnsafeMutableRawPointer
    private let input: BufferH
    private let mask: BufferH
    private let output: BufferH
    private let binding: BindingH
    private var cache = [String:[Float]]()
    private var recency = [String]()
    private(set) var misses = 0
    private(set) var hits = 0

    init(root: URL, preferGPU: Bool) async throws {
        let host = root.appendingPathComponent("ane/host")
        table = try Table(url:host.appendingPathComponent("embed_tokens.safetensors"))
        let package = root.appendingPathComponent("ane/text_embeds_s320/text_embeds_s320.aimodel")
        let options = SpecializationOptions(preferredComputeUnitKind:preferGPU ? .gpu : .neuralEngine)
        let model = try await AIModel(contentsOf:package,options:options)
        let name = "text_embeds_s320"
        guard let fn = try model.loadFunction(named:name) else { throw Failure.invalidModel }
        let function = FunctionH(fn:fn,model:ModelH(model:model,path:package.path),name:name)
        guard function.outputOrder.count == 1,
              let spec = function.outputs[function.outputOrder[0]], !spec.dynamic,
              spec.shape == [1,768] || spec.shape == [768],
              spec.type == .float16 || spec.type == .float32 else { throw Failure.invalidModel }
        input = try BufferH(type:.float16,shape:[1,320,512],strides:nil)
        mask = try BufferH(type:.float16,shape:[1,320],strides:nil)
        output = try BufferH(type:spec.type,shape:spec.shape,strides:nil)
        binding = try BindingH(f:function,inNames:["inputs_embeds","attention_mask"],ins:[input,mask],
            outNames:function.outputOrder,outs:[output],stNames:[],sts:[])
        guard let instance = g4_tokenizer(host.appendingPathComponent("tokenizer.model").path) else {
            throw Failure.tokenizer
        }
        tokenizer = instance
    }

    deinit { g4_tokenizer_free(tokenizer) }

    func encode(_ text: String, role: Role) throws -> [Int32] {
        guard !text.isEmpty, text.utf8.count <= 512, !text.contains("\0") else { throw Failure.invalidInput }
        let prefix = role == .query ? "task: search result | query: " : "title: none | text: "
        let value = text.hasPrefix(prefix) ? text : prefix + text
        var ids = [Int32](repeating:0,count:320)
        let n = Int(g4_encode(tokenizer,value,Int32(value.utf8.count),&ids,320))
        // g4_encode already prepends BOS. Match the export's single-text EOS.
        guard n > 1, n < 320, ids[0] == 2 else { throw Failure.invalidInput }
        ids[n] = 1
        return Array(ids.prefix(n+1))
    }

    func embed(_ text: String, role: Role) async throws -> [Float] {
        try Task.checkCancellation()
        if role == .document, let vector = cache[text] {
            hits += 1
            recency.removeAll { $0 == text }
            recency.append(text)
            return vector
        }
        let ids = try encode(text,role:role)
        try table.fill(ids,input:input,mask:mask)
        try await binding.run()
        try Task.checkCancellation()
        let surface = output.surface
        surface.lock(options:.readOnly,seed:nil)
        defer { surface.unlock(options:.readOnly,seed:nil) }
        let vector: [Float]
        if output.type == .float16 {
            let p = surface.baseAddress.assumingMemoryBound(to:Float16.self)
            vector = (0..<768).map { Float(p[$0]) }
        } else {
            let p = surface.baseAddress.assumingMemoryBound(to:Float.self)
            vector = Array(UnsafeBufferPointer(start:p,count:768))
        }
        let norm = sqrt(vector.reduce(Float(0)) { $0 + $1*$1 })
        guard norm.isFinite, norm > 0 else { throw Failure.invalidVector }
        let result = vector.map { $0 / norm }
        if role == .document {
            misses += 1
            if recency.count >= 96 { cache.removeValue(forKey:recency.removeFirst()) }
            cache[text] = result
            recency.append(text)
        }
        return result
    }

    func reset() {
        cache.removeAll()
        recency.removeAll()
    }
}
