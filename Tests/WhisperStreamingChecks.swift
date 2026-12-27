// Build with -D COMMAND_PANEL_TESTS and AnemllAgentHost/Voice*.swift.
// Optional arguments: AgentWhisper executable, model folder, synthetic WAV folder.
// Verifies mid-speech streaming partials, read-only preparation, cancellation
// on pause, and strict final-only action gating. No microphone or live UI actions.
import Foundation
import AVFAudio

@main @MainActor
struct WhisperStreamingChecks {
    struct StubError: Error {}

    final class Script: SpeechTranscribing, @unchecked Sendable {
        struct Entry {
            let reply: WhisperReading?
            let delayMs: Int
        }
        private let lock = NSLock()
        private var queue = [Entry]()
        private var calls = 0
        private var cancelled = 0
        var callCount: Int { lock.withLock { calls } }
        var cancelCount: Int { lock.withLock { cancelled } }
        func warm() {}
        func unload() {}

        func next(_ text: String, confidence: Float = 0.9, silence: Float = 0, delayMs: Int = 20) {
            let reading = WhisperReading(id:UUID().uuidString,transcript:text,confidence:confidence,silence:silence)
            lock.withLock { queue.append(Entry(reply:reading,delayMs:delayMs)) }
        }

        func nextFailure(delayMs: Int = 10) {
            lock.withLock { queue.append(Entry(reply:nil,delayMs:delayMs)) }
        }

        func transcribe(_ clip: SpeechClip, hints: [String]) async throws -> WhisperReading {
            let entry = lock.withLock {
                calls += 1
                precondition(!queue.isEmpty, "Unexpected transcribe call #\(calls) hints=\(hints)")
                return queue.removeFirst()
            }
            do {
                try await Task.sleep(for:.milliseconds(entry.delayMs))
            } catch {
                lock.withLock { cancelled += 1 }
                throw error
            }
            if Task.isCancelled {
                lock.withLock { cancelled += 1 }
                throw CancellationError()
            }
            guard let reply = entry.reply else { throw StubError() }
            return reply
        }
    }

    final class FakeLabels: LabelIndexing, @unchecked Sendable {
        private let lock = NSLock()
        private var warmed = false
        private var preparedNames = [[String]]()
        var isReady: Bool { lock.withLock { warmed } }
        var preparedBatches: [[String]] { lock.withLock { preparedNames } }
        init(ready: Bool = true) { warmed = ready }
        func warm() { lock.withLock { warmed = true } }
        func unload() { lock.withLock { warmed = false } }
        func prepare(_ names: [String]) async throws {
            lock.withLock { preparedNames.append(names) }
        }
        func match(_ query: String, labels: [String], clip: SpeechClip?) async throws -> SpeechReading {
            SpeechReading(id:UUID().uuidString,gemma:"",scores:labels.map { _ in 0.5 })
        }
    }

    static func add(_ level: VoiceLevel, sound: Double, quiet: Double, rate: Double = 16000) {
        let format = AVAudioFormat(standardFormatWithSampleRate:rate,channels:1)!
        let frames = Int(rate * 0.02)
        let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(frames))!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<frames { buffer.floatChannelData![0][i] = 0.12 * sin(Float(i) * 0.31) }
        for _ in 0..<Int((sound * 50).rounded()) { level.consume(buffer) }
        buffer.floatChannelData![0].update(repeating:0,count:frames)
        for _ in 0..<Int((quiet * 50).rounded()) { level.consume(buffer) }
    }

    static func wait(_ until: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<800 {
            if until() { return }
            try await Task.sleep(for:.milliseconds(10))
        }
        preconditionFailure("Timed out waiting for streaming condition",line:line)
    }

    static func makeVoice(_ worker: SpeechTranscribing, _ labels: LabelIndexing?, _ defaults: UserDefaults) -> VoiceControl {
        let voice = VoiceControl(whisper:worker,labelWorker:labels,preferences:defaults,currentEditor:{ nil }) { _,_ in
            preconditionFailure("Partials must never execute actions")
        }
        voice.setDesktopHints(true)
        voice.setVocabulary("MacTop, Forge Research, Apple Neural Engine")
        return voice
    }

    static func main() async throws {
        let suite = "whisper-streaming-check-" + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }

        // 1. Live partial display, stable prefix confirmation, read-only prep, and final-only routing.
        do {
            let script = Script()
            let labels = FakeLabels(ready:true)
            let voice = makeVoice(script,labels,defaults)
            var prepared = [String]()
            var tabWarmups = 0
            var turns = [String]()
            voice.partialPrepare = { stable in prepared.append(stable) }
            voice.speechContext = { tabWarmups += 1; return SpeechScene(tabs:["Forge Research","Inbox"]) }
            voice.screenLabels = { ScreenLabels(["Zoom In","Zoom Out","Reload This Page"]) }
            voice.tabTurn = { text in turns.append(text); return "Found Forge Research" }

            let stream = VoiceLevel(collectAudio:true,maxSeconds:24)
            add(stream,sound:0.50,quiet:0)
            script.next("Find the tab")
            voice.simulateWhisperInput(stream)
            try await wait { voice.transcript == "Find the tab" }
            precondition(voice.stablePartial.isEmpty && prepared.isEmpty && turns.isEmpty)
            precondition(voice.phase == .listening && voice.status == "Whisper · Listening…")

            // Second partial confirms stable prefix -> triggers read-only prep, still zero actions.
            add(stream,sound:0.46,quiet:0)
            script.next("Find the tab named Forge")
            voice.simulateTimer()
            try await wait { voice.stablePartial == "find the tab" }
            try await wait { prepared == ["find the tab"] && tabWarmups == 1 && !labels.preparedBatches.isEmpty }
            precondition(voice.transcript == "Find the tab named Forge")
            precondition(turns.isEmpty && voice.phase == .listening)

            // Final pause commits the complete utterance once and clears partial state.
            add(stream,sound:0,quiet:1.30)
            script.next("Find the tab named Forge Research")
            voice.simulateTimer()
            try await wait { turns.count == 1 && voice.phase == .listening }
            precondition(turns == ["Find the tab named Forge Research"])
            precondition(voice.stablePartial.isEmpty)
            voice.dismiss()
        }

        // 2. Action, mute, draft and negation gating on partials.
        do {
            let script = Script()
            let voice = makeVoice(script,nil,defaults)
            var prepared = [String]()
            voice.partialPrepare = { prepared.append($0) }

            let stream = VoiceLevel(collectAudio:true,maxSeconds:24)
            add(stream,sound:0.50,quiet:0)
            script.next("Open Safari")
            voice.simulateWhisperInput(stream)
            try await wait { voice.transcript == "Open Safari" }

            add(stream,sound:0.46,quiet:0)
            script.next("Open Safari")
            voice.simulateTimer()
            try await wait { voice.stablePartial == "open safari" }
            try await wait { prepared == ["open safari"] }
            precondition(voice.phase == .listening && voice.voiceSession)

            // Mute in a mid-speech partial must NOT mute until pause confirms it.
            add(stream,sound:0.46,quiet:0)
            script.next("Mute mic")
            voice.simulateTimer()
            try await wait { voice.transcript == "Mute mic" }
            precondition(voice.phase == .listening && voice.voiceSession)

            // Negated partial must NOT trigger read-only preparation.
            let before = prepared.count
            add(stream,sound:0.46,quiet:0)
            script.next("Don't switch tabs")
            voice.simulateTimer()
            try await wait { voice.transcript == "Don't switch tabs" }
            add(stream,sound:0.46,quiet:0)
            script.next("Don't switch tabs now")
            voice.simulateTimer()
            try await wait { voice.stablePartial == "don t switch tabs" }
            try await Task.sleep(for:.milliseconds(40))
            precondition(prepared.count == before)
            voice.dismiss()
        }

        // 3. Pause immediately cancels an in-flight partial decode so final decode takes priority.
        do {
            let script = Script()
            let voice = makeVoice(script,nil,defaults)
            var turns = [String]()
            voice.tabTurn = { text in turns.append(text); return "Two tabs" }

            let stream = VoiceLevel(collectAudio:true,maxSeconds:24)
            add(stream,sound:0.50,quiet:0)
            script.next("How many",delayMs:400)
            voice.simulateWhisperInput(stream)
            try await wait { script.callCount == 1 }

            // User pauses while partial is still running.
            script.next("How many tabs are open?",delayMs:15)
            add(stream,sound:0,quiet:1.30)
            voice.simulateTimer()
            try await wait { script.cancelCount == 1 && turns.count == 1 }
            precondition(turns == ["How many tabs are open?"])
            voice.dismiss()
        }

        // 4. Transient partial failure / unreliable partial never aborts listening;
        //    unreliable silent final clears stale partial text.
        do {
            let script = Script()
            let voice = makeVoice(script,nil,defaults)
            let stream = VoiceLevel(collectAudio:true,maxSeconds:24)

            add(stream,sound:0.50,quiet:0)
            script.nextFailure()
            voice.simulateWhisperInput(stream)
            try await wait { script.callCount == 1 }
            try await Task.sleep(for:.milliseconds(30))
            precondition(voice.phase == .listening && voice.outcome == .ready && voice.transcript.isEmpty)

            add(stream,sound:0.46,quiet:0)
            script.next("Open Safari")
            voice.simulateTimer()
            try await wait { voice.transcript == "Open Safari" }

            // Final pause returns high silence -> must clear stale partial transcript.
            add(stream,sound:0,quiet:1.30)
            script.next("Open Safari",confidence:0.3,silence:0.85)
            voice.simulateTimer()
            try await wait { voice.transcript.isEmpty }
            precondition(voice.phase == .listening && voice.voiceSession && !voice.showRunButton)
        }

        print("Streaming partial display, read-only prep, cancellation and safety gating passed")

        // 5. Optional live Core AI streaming check on a multi-second synthetic utterance.
        if CommandLine.arguments.count == 4 {
            let args = CommandLine.arguments.map { URL(fileURLWithPath:$0) }
            let worker = SpeechWorker(.init(executable:args[1],arguments:[args[2].path],labelsOnly:false))
            defer { worker.unload() }
            worker.warm()
            try await wait { worker.isReady }
            let live = makeVoice(worker,nil,defaults)
            live.setDesktopHints(false)
            var partials = [String]()
            var prepared = [String]()
            var turns = [String]()
            live.partialPrepare = { prepared.append($0) }
            live.tabTurn = { text in turns.append(text); return "Checked" }

            let file = try AVAudioFile(forReading:args[3].appendingPathComponent("Daniel-6.wav"))
            let totalFrames = Int(file.length)
            let rate = file.processingFormat.sampleRate
            let full = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(totalFrames))!
            try file.read(into:full)
            let stream = VoiceLevel(collectAudio:true,maxSeconds:24)
            let step = Int(rate * 0.65)
            var offset = 0
            var started = false
            while offset < totalFrames {
                let n = min(step,totalFrames - offset)
                let chunk = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(n))!
                chunk.frameLength = AVAudioFrameCount(n)
                chunk.floatChannelData![0].update(from:full.floatChannelData![0].advanced(by:offset),count:n)
                stream.consume(chunk)
                offset += n
                if !started {
                    started = true
                    live.simulateWhisperInput(stream)
                } else {
                    live.simulateTimer()
                }
                try await Task.sleep(for:.milliseconds(220))
                if !live.transcript.isEmpty, partials.last != live.transcript {
                    partials.append(live.transcript)
                }
                precondition(turns.isEmpty, "Live partial must not trigger final turn")
            }
            add(stream,sound:0,quiet:1.35,rate:rate)
            live.simulateTimer()
            try await wait { turns.count == 1 && live.phase == .listening }
            precondition(!partials.isEmpty, "Expected live partials during utterance")
            precondition(!prepared.isEmpty, "Expected read-only preparation before end of speech")
            precondition(turns[0].localizedCaseInsensitiveContains("MacTop"))
            print("Live Core AI streaming passed:", partials.count, "partials,", prepared.count, "prep hits, final:", turns[0])
            live.shutdown()
            try await wait { !worker.isReady }
        }
    }
}
