// Build with -D COMMAND_PANEL_TESTS and AnemllAgentHost/Voice*.swift.
// Optional arguments: AgentWhisper executable, model folder, synthetic WAV folder.
// No microphone, remote server, UI actions or live Accessibility queries.
import Foundation
import AVFAudio

@main @MainActor
struct WhisperVoiceChecks {
    final class Script: SpeechTranscribing, @unchecked Sendable {
        private let lock = NSLock()
        private var replies = [WhisperReading]()
        private var requests = [[String]]()
        var hints: [[String]] { lock.withLock { requests } }
        func warm() {}
        func unload() {}
        func next(_ text: String, confidence: Float = 0.9, silence: Float = 0) {
            lock.withLock {
                replies.append(WhisperReading(id:UUID().uuidString,transcript:text,confidence:confidence,silence:silence))
            }
        }
        func transcribe(_ clip: SpeechClip, hints: [String]) async throws -> WhisperReading {
            let reply = lock.withLock {
                requests.append(hints)
                return replies.removeFirst()
            }
            // A stale helper may finish after cancellation.
            try? await Task.sleep(for:.milliseconds(35))
            return reply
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

    static func clip(_ sound: Double = 0.52, _ quiet: Double = 1.30) -> VoiceLevel {
        let level = VoiceLevel(collectAudio:true,maxSeconds:24)
        add(level,sound:sound,quiet:quiet)
        return level
    }

    static func wait(_ until: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<1200 {
            if until() { return }
            try await Task.sleep(for:.milliseconds(10))
        }
        preconditionFailure("Timed out waiting for speech route",line:line)
    }

    static func makeVoice(_ worker: SpeechTranscribing, _ defaults: UserDefaults,
                          onOpen: @escaping (String) -> Void = { _ in preconditionFailure("Unexpected launch") }) -> VoiceControl {
        let voice = VoiceControl(whisper:worker,labelWorker:nil,preferences:defaults,currentEditor:{ nil }) { command,_ in
            guard case .open(let name) = command else { preconditionFailure("Unexpected action") }
            onOpen(name)
            return "Simulated launch"
        }
        voice.setDesktopHints(false)
        voice.setVocabulary("MacTop, Open Safari, mute mic, secret, over, https://example.com, paste into Pi, reallyLongToken123456789")
        return voice
    }

    static func main() async throws {
        let suite = "whisper-voice-check-" + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let audio = Script()
        let voice = makeVoice(audio,defaults)
        var turns = [String]()
        voice.tabTurn = { text in turns.append(text); return "Test turn" }
        let silence = clip(0,30)
        voice.simulateWhisperInput(silence)
        precondition(silence.capture() == nil && audio.hints.isEmpty)
        add(silence,sound:0.04,quiet:0.6)
        voice.simulateTimer()
        precondition(audio.hints.isEmpty)
        add(silence,sound:0,quiet:26)
        voice.simulateTimer()
        precondition(!silence.captureFailed && audio.hints.isEmpty && voice.voiceSession)
        voice.dismiss()

        let tabTerms = SpeechScene.tabVocabulary(["Forge Research · ANEMLL", "https://private.test/Private", "password Secret"])
        precondition(tabTerms.contains("Forge") && !tabTerms.contains("Private") && !tabTerms.contains("Secret"))
        let replies = Script()
        let numbers = makeVoice(replies,defaults)
        var waiting = true
        var seen = [String]()
        var approved = 0
        var messages = [String]()
        numbers.showReply = { messages.append($0) }
        numbers.awaitingTabAnswer = { waiting }
        numbers.tabTurn = { [weak numbers] text in
            seen.append(text)
            precondition(numbers?.clearSpokenTurn == false)
            numbers?.offerTab("Example",undo:false) { approved += 1; return "Switched" }
            numbers?.askToSwitch()
            return "Switch to tab 2?"
        }
        for score:Float in [0.28,0.34] {
            let before = messages.count
            replies.next("2",confidence:score)
            numbers.simulateWhisperInput(clip())
            try await wait { messages.count > before && numbers.phase == .listening }
            precondition(numbers.awaitingAnswer && seen.last == "2" && approved == 0)
            replies.next(score < 0.30 ? "yes" : "no",confidence:0.30)
            numbers.simulateWhisperInput(clip())
            try await wait { messages.count > before + 1 && numbers.phase == .listening }
            precondition(!numbers.awaitingAnswer && approved == 0)
        }
        waiting = false
        replies.next("2",confidence:0.34)
        numbers.simulateWhisperInput(clip())
        try await wait { messages.count == 5 }
        precondition(seen == ["2","2"] && approved == 0)
        let quiet = clip()
        replies.next("Thanks for watching!",confidence:0.64)
        numbers.simulateWhisperInput(quiet)
        try await wait { quiet.capture() == nil }
        numbers.simulateTimer()
        precondition(numbers.phase == .listening && messages.count == 5 && replies.hints.count == 6)
        numbers.dismiss()
        print("Weak tab numbers require scope and confirmation, weak yes declined, silence drained once")

        let fan = VoiceLevel(collectAudio:true,maxSeconds:24)
        let format = AVAudioFormat(standardFormatWithSampleRate:16000,channels:1)!
        let air = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:320)!
        air.frameLength = 320
        for i in 0..<320 { air.floatChannelData![0][i] = 0.011 * sin(Float(i) * 0.26) }
        for _ in 0..<60 { fan.consume(air) }
        precondition(fan.snapshot.voicedSeconds == 0 && fan.capture() == nil)
        add(fan,sound:0.52,quiet:0)
        for _ in 0..<60 { fan.consume(air) }
        precondition(fan.snapshot.quiet > 1.1 && fan.capture() != nil)

        // Long audio (>24s) rolls smoothly to keep a bounded <=24s sliding window instead of timing out,
        // while an actual microphone sample-rate change still invalidates capture cleanly.
        let bounded = VoiceLevel(collectAudio:true,maxSeconds:24)
        add(bounded,sound:23.8,quiet:0.2,rate:48000)
        let data = try bounded.capture()!.clip.pcm16()
        precondition(data.count == 768000)
        add(bounded,sound:0.5,quiet:0.02,rate:48000)
        let rolledData = try bounded.capture()!.clip.pcm16()
        precondition(!bounded.captureFailed && bounded.rolledCount >= 1 && rolledData.count <= 768000 && rolledData.count >= 600000)
        let rateChanged = VoiceLevel(collectAudio:true,maxSeconds:24)
        add(rateChanged,sound:1.0,quiet:0.1,rate:48000)
        add(rateChanged,sound:0.2,quiet:0.0,rate:16000)
        voice.simulateWhisperInput(rateChanged)
        precondition(rateChanged.captureFailed && rateChanged.capture() == nil && voice.phase == .idle && audio.hints.isEmpty)

        audio.next("Open Safari")
        let interrupted = clip(0.52,0.42)
        voice.simulateWhisperInput(interrupted)
        try await wait { !audio.hints.isEmpty }
        let hints = audio.hints[0]
        precondition(hints.count <= 24 && hints.contains("MacTop"))
        precondition(Set(hints).isDisjoint(with:["Open Safari","mute mic","secret","over","https://example.com",
                                               "paste into Pi","reallyLongToken123456789"]))
        add(interrupted,sound:0.3,quiet:0)
        voice.simulateTimer()
        try await Task.sleep(for:.milliseconds(65))
        precondition(turns.isEmpty && voice.transcript.isEmpty)
        audio.next("Don't switch tabs.")
        add(interrupted,sound:0,quiet:1.3)
        voice.simulateTimer()
        try await wait { turns.count == 1 && voice.phase == .listening }
        precondition(turns == ["Don't switch tabs."] && voice.voiceSession)
        precondition(interrupted.capture() == nil)

        audio.next("How many tabs are open in Safari?")
        let pause = clip(0.5,0.42)
        voice.simulateWhisperInput(pause)
        try await wait { !voice.transcript.isEmpty }
        precondition(turns.count == 1)
        add(pause,sound:0,quiet:0.9)
        voice.simulateTimer()
        try await wait { turns.count == 2 && voice.phase == .listening }

        audio.next("Mute mic.")
        voice.simulateWhisperInput(clip(0.36,0.4))
        try await wait { !voice.voiceSession }
        precondition(voice.status == "Microphone muted." && turns.count == 2)

        var retries = [String]()
        voice.showReply = { retries.append($0) }
        audio.next("Open Safari")
        audio.next("Don't open Safari")
        voice.simulateWhisperInput(clip())
        try await wait { retries.count == 1 }
        precondition(audio.hints.last == [] && voice.phase == .listening && turns.count == 2)
        precondition(voice.transcript.isEmpty && !voice.showRunButton && retries.last!.contains("disagreed"))
        audio.next("Open Safari",confidence:0.20)
        voice.simulateWhisperInput(clip())
        try await wait { retries.count == 2 }
        precondition(voice.phase == .listening && voice.transcript.isEmpty && turns.count == 2)
        audio.next("Open Safari",silence:0.80)
        voice.simulateWhisperInput(clip())
        try await wait { retries.count == 3 }
        precondition(voice.phase == .listening && voice.transcript.isEmpty && turns.count == 2)

        audio.next("Paste into Pi command look over")
        let draft = clip()
        voice.simulateWhisperInput(draft)
        try await wait { !voice.transcript.isEmpty }
        precondition(voice.phase == .listening && turns.count == 2 && !voice.showRunButton)
        audio.next("Paste into Pi command look elsewhere over")
        add(draft,sound:0.34,quiet:0.8)
        voice.simulateTimer()
        try await wait { voice.transcript.contains("elsewhere") }
        precondition(voice.phase == .listening && audio.hints.last == [] && turns.count == 2)
        voice.dismiss()

        voice.typeCommand()
        voice.edit("Open Safari")
        precondition(voice.showRunButton)
        voice.dismiss()
        let count = audio.hints.count
        audio.next("How many tabs?")
        voice.simulateWhisperInput(clip())
        try await wait { audio.hints.count > count }
        voice.dismiss()
        try await Task.sleep(for:.milliseconds(65))
        precondition(voice.phase == .idle && turns.count == 2 && voice.transcript.isEmpty)
        print("Whisper capture, interruption, cancellation, hints, review, draft protection, mute and rearm passed")

        // Reproduce the real failure with both decodes and a competing page
        // handler. Only the executor is a spy. No Send, network or UI needed.
        let replay = Script()
        var opened = [String]()
        let panel = makeVoice(replay,defaults) { opened.append($0) }
        panel.pageTurn = { _,_ in preconditionFailure("A validated app launch went to page search") }
        panel.tabTurn = { _ in preconditionFailure("A validated app launch went to tab search") }
        for (spoken, plain) in [("Open Screen Sharing", "Open screen sharing."),
                                ("Switch to ScreenSharing.", "Switch to Screen Sharing")] {
            let before = opened.count
            replay.next(spoken)
            replay.next(plain)
            panel.simulateWhisperInput(clip())
            try await wait { opened.count > before && panel.phase == .listening }
            precondition(opened.count == before + 1 && replay.hints.last == [])
        }
        // Same transcript and scores as the repeated Rex attempts. Run
        // the same rule for a system app on Macs without that application.
        let app = DesktopDirectory.resolveApp("Rex")?.name ?? "Safari"
        var offers = [String]()
        panel.showReply = { offers.append($0) }
        for score:Float in [0.61,0.60,0.69] {
            let before = opened.count
            replay.next(score == 0.61 ? "Open" + app.uppercased() : "Open " + app.uppercased(),confidence:score)
            replay.next("Open " + app + ".",confidence:0.65)
            panel.simulateWhisperInput(clip())
            try await wait { opened.count == before+1 && panel.phase == .listening }
            precondition(opened.last?.lowercased() == app.lowercased())
        }
        for score:Float in [0.49,0.66] {
            let before = opened.count
            replay.next("Open " + app,confidence:score)
            if score >= 0.55 { replay.next("Open " + app,confidence:0.42) }
            panel.simulateWhisperInput(clip())
            try await wait { panel.awaitingAnswer && panel.phase == .listening }
            precondition(opened.count == before && offers.last!.contains("yes or no"))
            replay.next("yes",confidence:0.9)
            panel.simulateWhisperInput(clip())
            try await wait { opened.count == before+1 && panel.phase == .listening }
        }
        panel.dismiss()
        print("Exact installed launches, below-threshold offers and spoken confirmations passed")
        print("Verified Screen Sharing requests beat conflicting page and tab routes")

        // Optional 16 kHz WAV fixtures generated by macOS say + afconvert.
        if CommandLine.arguments.count == 5 {
            let args = CommandLine.arguments.map { URL(fileURLWithPath:$0) }
            let worker = SpeechWorker(.init(executable:args[1],arguments:[args[2].path],labelsOnly:false))
            let test = makeVoice(worker,defaults)
            defer { test.shutdown() }
            var answers = [String]()
            var commits = 0
            var correct = 0
            test.showReply = { answers.append($0) }
            for speaker in ["Daniel","Samantha"] {
                for word in ["yes","no","go ahead","cancel"] {
                    let file = try AVAudioFile(forReading:args[4].appendingPathComponent("\(speaker)-\(word).wav"))
                    let pcm = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length))!
                    try file.read(into:pcm)
                    let sample = VoiceLevel(collectAudio:true,maxSeconds:24)
                    sample.consume(pcm)
                    add(sample,sound:0,quiet:1.3,rate:file.processingFormat.sampleRate)
                    let reading = try await worker.transcribe(sample.capture()!.clip,hints:[])
                    let before = answers.count
                    let previous = commits
                    if !test.voiceSession { test.typeCommand() }
                    test.ask([.init(name:"Fixture") { commits += 1; return "Approved fixture" }],selection:true)
                    test.simulateWhisperInput(sample)
                    try await wait { answers.count > before }
                    let approve = word == "yes" || word == "go ahead"
                    precondition(approve || commits == previous, "A rejection must never authorize an action")
                    if approve ? commits == previous + 1 : answers.last?.hasPrefix("Cancelled") == true { correct += 1 }
                    print(speaker,word,reading.transcript,reading.confidence,answers.last!)
                }
            }
            print("Native spoken replies recognized",correct,"of 8")
            guard correct == 8 else { throw VoiceFailure("Some synthetic responses failed") }
            return
        }
        if CommandLine.arguments.count == 4 {
            let args = CommandLine.arguments.map { URL(fileURLWithPath:$0) }
            let worker = SpeechWorker(.init(executable:args[1],arguments:[args[2].path],labelsOnly:false))
            defer { worker.unload() }
            var seen = [String]()
            let live = makeVoice(worker,defaults) { name in seen.append("open " + VoiceEndpoint.words(name)) }
            live.tabTurn = { text in seen.append(VoiceEndpoint.words(text)); return "Read only" }
            for (index,expected) in [(8,"how many tabs are open in safari"),(15,"don t switch"),(13,"open safari"),(14,"mute mic")] {
                let file = try AVAudioFile(forReading:args[3].appendingPathComponent("Samantha-\(index).wav"))
                let pcm = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length))!
                try file.read(into:pcm)
                let sample = VoiceLevel(collectAudio:true,maxSeconds:24)
                sample.consume(pcm)
                add(sample,sound:0,quiet:1.3,rate:file.processingFormat.sampleRate)
                if index == 15 {
                    let retryClip = sample.capture()!.clip
                    let pending = Task {
                        try await worker.transcribe(retryClip,hints:SpeechScene.whisperHints(custom:[],applications:[]))
                    }
                    try await Task.sleep(for:.milliseconds(55))
                    pending.cancel()
                    do {
                        _ = try await pending.value
                        preconditionFailure("Cancelled request should have no usable result")
                    } catch is CancellationError {}
                    precondition(worker.isReady)
                }
                let before = seen.count
                live.simulateWhisperInput(sample)
                try await wait { seen.count > before || live.phase == .idle }
                if index == 14 { precondition(live.status == "Microphone muted." && seen.count == before) }
                else { precondition(seen.last?.hasPrefix(expected) == true && live.phase == .listening,live.status) }
            }
            live.shutdown()
            try await wait { !worker.isReady }
            precondition(live.phase == .idle && !live.voiceSession)
            print("Native Core AI helper passed tab question, cancel/reuse, negation, launch verification, mute and shutdown")

            // An intercepted tab handler alone cannot prove AUTO launch. Drive
            // consecutive utterances through both workers and stub only the
            // actual launch, without calling submit() or using a microphone.
            let gemma = args[1].deletingLastPathComponent().appendingPathComponent("AgentGemma")
            if FileManager.default.isExecutableFile(atPath:gemma.path), GemmaClassifier.hasWeights(GemmaClassifier.defaultFolder) {
                var commands = [VoiceCommand]()
                let panel = VoiceControl(model:GemmaClassifier(executable:gemma),whisper:worker,
                    labelWorker:nil,preferences:defaults,currentEditor:{nil}) { command,_ in
                        commands.append(command)
                        return "Verified"
                    }
                defer { panel.shutdown() }
                var reads = 0
                panel.tabTurn = { text in
                    guard VoiceEndpoint.words(text) == "how many tabs are open in safari" else { return nil }
                    reads += 1
                    return "Counted"
                }
                for i in [8,13,14] {
                    let file = try AVAudioFile(forReading:args[3].appendingPathComponent("Samantha-\(i).wav"))
                    let pcm = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length))!
                    try file.read(into:pcm)
                    let sample = VoiceLevel(collectAudio:true,maxSeconds:24)
                    sample.consume(pcm)
                    add(sample,sound:0,quiet:i == 13 ? 0.90 : 1.30,rate:file.processingFormat.sampleRate)
                    panel.simulateWhisperInput(sample)
                    try await wait { panel.phase == .idle || (panel.phase == .listening &&
                        ((i == 8 && reads == 1) || (i == 13 && commands.count == 1))) }
                    precondition(panel.transcript.isEmpty && panel.voiceSession == (i != 14),panel.status)
                }
                precondition(reads == 1 && commands == [.open("Safari")] && panel.status == "Microphone muted.")
                print("Consecutive tab question → Open Safari → mute passed without Send, one verified local launch intercepted")
            }
        }
    }
}
