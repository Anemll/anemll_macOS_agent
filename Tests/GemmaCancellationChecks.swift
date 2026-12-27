import Foundation

// No app, microphone, screen or real commands. By default this executable
// also acts as a controlled subprocess for deterministic cancellation races.
@main struct GemmaCancellationChecks {
    static func fakeWorker(_ folder: URL) throws {
        var sequence = 0
        while let line = readLine() {
            let fields = line.split(separator:" ",maxSplits:1)
            guard fields.count == 2 else { continue } // a late cancellation
            var key = String(fields[0])
            let payload = try JSONSerialization.jsonObject(with:Data(fields[1].utf8),options:.fragmentsAllowed)
            let question = (payload as? [String:Any])?["question"] as? String
            var answer: String? = "OPEN"
            if payload as? String == "Open Safari" {
                sequence += 1
                try Data().write(to:folder.appendingPathComponent("started-\(sequence)"))
                guard readLine() == key else { exit(3) }
                if sequence == 1 {
                    answer = nil
                } else {
                    // Simulate a valid launch reply racing late cancellation.
                    try Data().write(to:folder.appendingPathComponent("cancelled"))
                    let release = folder.appendingPathComponent("release")
                    for _ in 0..<500 where !FileManager.default.fileExists(atPath:release.path) {
                        Thread.sleep(forTimeInterval:0.01)
                    }
                }
            } else if question == "worker" {
                answer = String(getpid())
            } else if question == "obsolete" {
                exit(4) // superseded while waiting on the previous generation
            } else if question == "wrong id" {
                key = UUID().uuidString
            }
            let payloadOut = try JSONEncoder().encode(answer)
            FileHandle.standardOutput.write(Data("\(key) ".utf8) + payloadOut + Data([10]))
        }
    }

    static func transportChecks() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at:folder,withIntermediateDirectories:false)
        defer { try? files.removeItem(at:folder) }
        for name in ["tokenizer.model","tree8.aimodel","drafter.aimodel","layers.npy","tokens.npy"] {
            try Data().write(to:folder.appendingPathComponent(name))
        }
        let worker = GemmaClassifier(executable:URL(fileURLWithPath:CommandLine.arguments[0]))
        defer { worker.unload() }
        func wait(_ file: String) async throws {
            for _ in 0..<500 {
                if files.fileExists(atPath:folder.appendingPathComponent(file).path) { return }
                try await Task.sleep(for:.milliseconds(10))
            }
            throw VoiceFailure("Timed out waiting for \(file).")
        }
        func cancelled<T>(_ task: Task<T, Error>) async throws {
            do { _ = try await task.value; fatalError("Stale reply accepted") }
            catch is CancellationError {}
        }
        let first = try await worker.answer("worker",folder:folder)
        let active = Task { try await worker.interpret("Open Safari",folder:folder) }
        try await wait("started-1")
        active.cancel()
        let next = try await worker.interpret("Open Calendar",folder:folder)
        precondition(next == .open("Calendar"))
        try await cancelled(active)

        let stale = Task { try await worker.interpret("Open Safari",folder:folder) }
        try await wait("started-2")
        let pending = Task { try await worker.desktopRead("obsolete",folder:folder) }
        try await wait("cancelled") // pending superseded the active request
        pending.cancel()
        try Data().write(to:folder.appendingPathComponent("release"))
        let same = try await worker.answer("worker",folder:folder)
        try await cancelled(stale)
        try await cancelled(pending)
        precondition(same == first,"Cancelled request forced a worker reload")
        do {
            _ = try await worker.desktopRead("wrong id",folder:folder)
            fatalError("Accepted mismatched reply")
        } catch let error as VoiceFailure {
            precondition(error.message.contains("unexpected request"))
        }
        print("Cancellation, automatic supersession, queue skipping, late replies and process reuse passed.")
    }

    // Optional real inference. Run the original CLI and the new protocol in
    // succession so only one copy of Gemma is resident at a time.
    static func nativeChecks(_ executable: URL, framed: Bool) throws {
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = executable
        child.arguments = [GemmaClassifier.defaultFolder.path] + (framed ? ["--requests-v1"] : [])
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer {
            try? input.fileHandleForWriting.close()
            child.waitUntilExit()
        }
        func send(_ text: String) throws {
            try input.fileHandleForWriting.write(contentsOf:Data((text + "\n").utf8))
        }
        func receive() throws -> String {
            var data = Data()
            while data.last != 10 {
                let chunk = output.fileHandleForReading.availableData
                guard !chunk.isEmpty else { throw VoiceFailure("Native worker stopped unexpectedly.") }
                data.append(chunk)
            }
            return String(decoding:data.dropLast(),as:UTF8.self)
        }
        let pair = #"{"question":"Which is the other tab?","desktop":true,"history":[]}"#
        if !framed {
            try send(#""Open Safari""#)
            let label = try receive()
            guard label == #""OPEN""# else { throw VoiceFailure("Legacy CLI response: \(label)") }
            try send(pair)
            let reply = try receive()
            guard reply == #""PAIR""# else { throw VoiceFailure("Other tab returned \(reply)") }
            print("Legacy command and desktop protocols passed. ‘Which is the other tab?’ → PAIR.")
            return
        }
        let task = #"{"question":"List the first thirty positive multiples of 17 as decimal digits separated by commas."}"#
        func frame() -> String { UUID().uuidString + " " }
        let warm = frame()
        try send(warm + pair)
        let reply = try receive()
        guard reply == warm + #""PAIR""# else { throw VoiceFailure("Warm-up returned \(reply)") }
        let full = frame(), start = ContinuousClock.now
        try send(full + task)
        let complete = try receive()
        let baseline = start.duration(to:.now)
        precondition(complete.hasPrefix(full) && complete.count > full.count + 20)
        let stale = frame()
        try send(stale + task)
        let delay = baseline / 3
        Thread.sleep(forTimeInterval:Double(delay.components.seconds) + Double(delay.components.attoseconds) * 1e-18)
        let stop = ContinuousClock.now
        try send(String(stale.dropLast()))
        let interrupted = try receive()
        let latency = stop.duration(to:.now)
        precondition(interrupted == stale + "null","Partial result after cancel: \(interrupted)")
        let current = frame()
        try send(current + pair)
        try send(String(stale.dropLast())) // late cancel must not affect this request
        let after = try receive()
        precondition(after == current + #""PAIR""#,after)
        print("Native cancellation passed. Full \(baseline), cancelled after \(delay), acknowledged in \(latency), next request PAIR.")
    }

    static func main() async throws {
        let args = CommandLine.arguments
        if args.count == 3 && args[2] == "--requests-v1" {
            try fakeWorker(URL(fileURLWithPath:args[1]))
            return
        }
        guard #available(macOS 27, *) else { print("Gemma worker requires macOS 27."); return }
        try await transportChecks()
        if args.count == 2 {
            let executable = URL(fileURLWithPath:args[1])
            try nativeChecks(executable,framed:false)
            try nativeChecks(executable,framed:true)
        }
    }
}
