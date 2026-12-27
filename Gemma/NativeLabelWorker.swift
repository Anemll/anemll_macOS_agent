import Foundation

/// Isolated, serial, text-only helper. The only output is one array of
/// scores in the caller's original order. Never echo text or request actions.
@main
struct NativeLabelWorker {
    private struct Request: Decodable {
        let id: String
        let query: String?
        let labels: [String]
        let pcm: Data?
        let candidates: [String]
    }
    private struct Reply: Encodable {
        let id: String
        let gemma = ""
        let scores: [Float]
    }

    static func main() async {
        do {
            guard CommandLine.arguments.count == 1 else { exit(2) }
            let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".anemll-embeddings")
            let index = try await NativeTextIndex(root:root,preferGPU:false)
            _ = try await index.embed("warm",role:.query)
            print("READY")
            fflush(stdout)
            while let line = readLine() {
                guard line.utf8.count <= 16384 else { exit(2) }
                let request = try JSONDecoder().decode(Request.self,from:Data(line.utf8))
                guard UUID(uuidString:request.id) != nil, request.pcm == nil, request.candidates.isEmpty,
                      (1...32).contains(request.labels.count),
                      request.labels.allSatisfy({ (1...180).contains($0.utf8.count) }) else { exit(2) }
                var scores: [Float] = []
                var query: [Float]?
                if let text = request.query { query = try await index.embed(text,role:.query) }
                for label in request.labels {
                    let doc = try await index.embed(label,role:.document)
                    if let query {
                        scores.append(zip(doc,query).reduce(Float(0)) { $0 + $1.0 * $1.1 })
                    }
                }
                var data = try JSONEncoder().encode(Reply(id:request.id,scores:scores))
                data.append(10)
                try FileHandle.standardOutput.write(contentsOf:data)
            }
        } catch {
            // The host treats EOF as unavailability. Never print model inputs.
            exit(1)
        }
    }
}
