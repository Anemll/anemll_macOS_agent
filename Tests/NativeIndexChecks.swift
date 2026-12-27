import Foundation

/// Compare the same 60 labels and 35 queries with the native text export.
@main
struct NativeIndexChecks {
    struct Dataset: Decodable {
        struct Row: Decodable { let query: String; let expected: [String] }
        let labels: [String]
        let rows: [Row]
    }
    static func ms(_ start: ContinuousClock.Instant) -> Double {
        let t = start.duration(to:.now).components
        return Double(t.seconds) * 1000 + Double(t.attoseconds) / 1.0e15
    }
    static func median(_ times: [Double]) -> Double {
        let sorted = times.sorted()
        return (sorted[(times.count-1)/2] + sorted[times.count/2]) / 2
    }

    static func main() async {
        do { try await run() } catch {
            print("Native index failed",error)
            exit(1)
        }
    }

    static func run() async throws {
        let data = try JSONDecoder().decode(Dataset.self,from:FileHandle.standardInput.readDataToEndOfFile())
        guard !data.labels.isEmpty, !data.rows.isEmpty else { throw NativeTextIndex.Failure.invalidInput }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".anemll-embeddings")
        let begin = ContinuousClock.now
        let gpu = CommandLine.arguments.contains("--gpu")
        let index = try await NativeTextIndex(root:root,preferGPU:gpu)
        print("Preference",gpu ? "GPU" : "ANE","load ms",ms(begin))
        let start = ContinuousClock.now
        _ = try await index.embed("warm",role:.query)
        print("First inference ms",ms(start))
        fflush(stdout)
        var labels = [[Float]](), docs = [Double](), queries = [Double]()
        let cold = ContinuousClock.now
        for label in data.labels {
            let t = ContinuousClock.now
            labels.append(try await index.embed(label,role:.document))
            docs.append(ms(t))
        }
        let cost = ms(cold)
        let warm = ContinuousClock.now
        for (i,label) in data.labels.enumerated() {
            let vector = try await index.embed(label,role:.document)
            precondition(vector == labels[i])
        }
        print("Labels",data.labels.count,"index ms",cost,"warm ms",ms(warm),"hits",index.hits)
        var n = 0, best = 0, any = 0
        for item in data.rows {
            let t = ContinuousClock.now
            let query = try await index.embed(item.query,role:.query)
            queries.append(ms(t))
            let scores: [Float] = labels.map { label in
                zip(query,label).reduce(Float(0)) { $0 + $1.0 * $1.1 }
            }
            let top = scores.indices.sorted { scores[$0] > scores[$1] }.prefix(3)
            let names = top.map { data.labels[$0] }
            if !item.expected.isEmpty && !item.query.hasPrefix("don't") && !item.query.hasPrefix("do not") {
                n += 1
                if item.expected.contains(names[0]) { best += 1 }
                if names.contains(where:item.expected.contains) { any += 1 }
            }
            print(item.query,"->",names,scores[top.first!])
        }
        print("Median document ms",median(docs),"query ms",median(queries))
        print("Native retrieval top1",best,"top3",any,"of",n)
        precondition(index.hits == data.labels.count && index.misses == data.labels.count)
        index.reset()
        _ = try await index.embed(data.labels[0],role:.document)
        precondition(index.misses == data.labels.count+1)
        guard any >= 27, best >= 19 else { throw NativeTextIndex.Failure.invalidVector }
    }
}
