import Foundation

// One serial decoder per listening session. No file inputs for audio,
// conversation history, desktop access, network calls or transcript logging.
@main
struct WhisperWorker {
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
    }

    static func main() {
        guard CommandLine.arguments.count == 2 else { exit(2) }
        var config = whisper_context_default_params()
        config.use_gpu = true
        config.flash_attn = true
        guard let worker = whisper_init_from_file_with_params(CommandLine.arguments[1],config) else { exit(1) }
        defer { whisper_free(worker) }
        print("READY")
        fflush(stdout)
        do {
            while let line = readLine() {
                guard line.utf8.count < 1100000 else { return }
                let request = try JSONDecoder().decode(Request.self,from:Data(line.utf8))
                guard UUID(uuidString:request.id) != nil,
                      (2560...768000).contains(request.pcm.count), request.pcm.count % 2 == 0,
                      request.candidates.count <= 24 else { return }
                let samples = request.pcm.withUnsafeBytes { raw in
                    stride(from:0,to:raw.count,by:2).map {
                        Float(raw.loadUnaligned(fromByteOffset:$0,as:Int16.self)) / 32768
                    }
                }
                var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
                params.n_threads = 4
                params.greedy.best_of = 1
                params.no_context = true
                params.no_timestamps = true
                params.print_progress = false
                params.print_timestamps = false
                params.print_realtime = false
                params.temperature = 0
                params.temperature_inc = 0
                params.suppress_blank = true
                params.suppress_nst = true
                params.max_tokens = 128
                // Vocabulary is supplied by the local host. Keep the prompt
                // short. No previous transcript is fed to the next clip.
                let prompt = String(request.candidates.joined(separator:", ").prefix(180))
                let rc = prompt.withCString { words in
                    params.initial_prompt = prompt.isEmpty ? nil : words
                    return whisper_full(worker,params,samples,Int32(samples.count))
                }
                guard rc == 0 else { return }
                var text = "", total:Float = 0, count:Float = 0, silence:Float = 0
                for segment in 0..<whisper_full_n_segments(worker) {
                    text += String(cString:whisper_full_get_segment_text(worker,segment))
                    silence = max(silence,whisper_full_get_segment_no_speech_prob(worker,segment))
                    for i in 0..<whisper_full_n_tokens(worker,segment) {
                        guard whisper_full_get_token_id(worker,segment,i) < whisper_token_eot(worker) else { continue }
                        total += whisper_full_get_token_p(worker,segment,i)
                        count += 1
                    }
                }
                let reply = Reply(id:request.id,transcript:text.trimmingCharacters(in:.whitespacesAndNewlines),
                                  confidence:total / max(1,count),silence:silence)
                var line = try JSONEncoder().encode(reply)
                line.append(10)
                try FileHandle.standardOutput.write(contentsOf:line)
            }
        } catch { exit(1) }
    }
}
