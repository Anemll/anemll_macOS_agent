import Foundation
import AVFAudio

// Times are relative to the audio stream, not to recognizer callbacks. Slow
// partial results must never turn normal speech into a pause.
struct VoiceEndpoint {
    static let appPause = 0.85
    static let requestPause = 1.2
    static let revisionDelay = Duration.milliseconds(300)
    static let before = 0.5
    static let after = 0.65
    private(set) var elapsed = 0.0
    private(set) var voicedSeconds = 0.0
    private var lastSound: Double?
    private var lastPause: Double?
    private var phraseStart = 0.0

    var quiet: Double { lastSound.map { elapsed - $0 } ?? 0 }
    var hasRecentSpeech: Bool { lastSound != nil && quiet < Self.requestPause }

    func heardMoreSpeech(than snapshot: Self) -> Bool {
        lastSound != snapshot.lastSound && (voicedSeconds - snapshot.voicedSeconds) >= 0.08
    }

    mutating func add(seconds: Double, voiced: Bool) {
        if voiced {
            voicedSeconds += seconds
            if lastSound == nil || quiet >= Self.before {
                lastPause = lastSound
                phraseStart = elapsed
            }
            lastSound = elapsed + seconds
        }
        elapsed += seconds
    }

    // Silence can end any stable utterance. Only a confirmed app target
    // authorizes a launch. The fallback is always read-only, even when
    // final recognition turns a partial request into a plausible command.
    enum Pause: Equatable {
        case launch(String)
        case readOnly(String)

        func accepts(_ final: String) -> Bool {
            guard VoiceCommand.usableText(final), !VoiceCommand.isMute(final),
                  !VoiceCommand.isDictation(final) else { return false }
            switch self {
            case .launch(let name):
                guard case .open(let revised) = try? VoiceCommand.resolve(final,label:"OPEN") else { return false }
                if name.caseInsensitiveCompare(revised) == .orderedSame { return true }
                // Two decodes can put spaces at different product-name boundaries.
                // Require the same unique local bundle as well as the same letters.
                guard name.lowercased().filter({ $0 != " " }) == revised.lowercased().filter({ $0 != " " }),
                      let original = DesktopDirectory.resolveApp(name) else { return false }
                return DesktopDirectory.resolveApp(revised)?.url == original.url
            case .readOnly(let text):
                return VoiceEndpoint.words(final) == VoiceEndpoint.words(text)
            }
        }
    }

    func pause(_ text: String, stableFor: Duration, installed: (String) -> Bool) -> Pause? {
        guard stableFor >= Self.revisionDelay else { return nil }
        return confirmedPause(text,installed:installed)
    }

    // Batch recognition returns a complete clip. The caller must verify
    // that no newer speech arrived before using its decoded text.
    func confirmedPause(_ text: String, installed: (String) -> Bool) -> Pause? {
        guard quiet >= Self.appPause,
              VoiceCommand.usableText(text), !Self.words(text).isEmpty,
              !VoiceCommand.isMute(text), !VoiceCommand.isDictation(text) else { return nil }
        if TabQuery.parse(text) != nil { return .readOnly(text) }
        if let name = launchName(text), installed(name) { return .launch(name) }
        return quiet >= Self.requestPause ? .readOnly(text) : nil
    }

    func launchName(_ text: String) -> String? {
        guard quiet >= Self.appPause,
              case .open(let name) = try? VoiceCommand.resolve(text,label:"OPEN") else { return nil }
        return name
    }

    // Freeze the candidate when finishing. If an intervening partial changes
    // its meaning, even a later matching final must go back to the user.
    enum Ending {
        case manual(String)
        case dictation(String)
        case pause(Pause)
        case review

        mutating func observe(_ text: String) {
            if !accepts(text) { self = .review }
        }

        func accepts(_ text: String) -> Bool {
            switch self {
            case .manual(let partial):
                if VoiceCommand.isDictation(partial) { return sameDraft(partial,text) }
                if case .open(let app) = try? VoiceCommand.resolve(partial,label:"OPEN") {
                    return Pause.launch(app).accepts(text)
                }
                return Pause.readOnly(partial).accepts(text)
            case .dictation(let prefix):
                guard let revised = VoiceCommand.ending(text) else { return false }
                return sameDraft(prefix,revised)
            case .pause(let pause): return pause.accepts(text)
            case .review: return false
            }
        }
    }

    enum Decision: Equatable {
        case command(String)
        case readOnly(String)
    }

    // This decision only admits a transcript to the existing validation
    // pipeline. No partial, including one submitted manually, is executable.
    func decide(_ text: String, ending: Ending?, previous: String, stableFor: Duration,
                gap: Double?, precedingText: String?, installed: (String) -> Bool) -> Decision? {
        guard VoiceCommand.usableText(text), !VoiceCommand.isMute(text),
              ending?.accepts(text) != false else { return nil }
        func confirmedDraft() -> String? {
            guard let prefix = command(text,gap:gap,precedingText:precedingText) else { return nil }
            // A timed “over” proves the boundary, not the draft. If a
            // previous payload was visible at that pause, it must agree.
            if let precedingText, (try? VoiceCommand.resolve(precedingText,label:"PASTE")) != nil,
               !Self.sameDraft(precedingText,prefix) { return nil }
            return prefix
        }
        switch ending {
        case .manual(let partial):
            if VoiceCommand.isDictation(partial) || (try? VoiceCommand.resolve(partial,label:"OPEN")) != nil {
                return .command(text)
            }
            return .readOnly(text)
        case .pause(.launch):
            return quiet >= Self.appPause ? .command(text) : nil
        case .pause(.readOnly):
            return .readOnly(text)
        case .dictation:
            return confirmedDraft().map(Decision.command)
        case .review: return nil
        case nil:
            // The recognizer may finish before the timer does. Never let a
            // final-only change create a new launch or alter dictated text.
            if let name = launchName(text), installed(name) {
                guard stableFor >= Self.revisionDelay, Pause.launch(name).accepts(previous) else { return nil }
                return .command(text)
            }
            if let prefix = confirmedDraft() {
                guard Self.sameDraft(previous,prefix) || Ending.dictation(prefix).accepts(previous) else { return nil }
                return .command(prefix)
            }
            guard !VoiceCommand.isDictation(text),
                  previous.isEmpty || Pause.readOnly(previous).accepts(text) else { return nil }
            return .readOnly(text)
        }
    }

    private static func sameDraft(_ lhs: String, _ rhs: String) -> Bool {
        guard case .paste(let first) = try? VoiceCommand.resolve(lhs,label:"PASTE"),
              case .paste(let second) = try? VoiceCommand.resolve(rhs,label:"PASTE") else { return false }
        return first.utf8.elementsEqual(second.utf8)
    }

    // A partial result may not yet include the closing quotation mark. Do
    // not strip a literal “over” inside a quote. Ignore word apostrophes.
    private static func insideQuote(_ prefix: String) -> Bool {
        var closing: Character?
        for i in prefix.indices {
            let c = prefix[i]
            if c == "'" || c == "’" {
                let next = prefix.index(after:i)
                if i > prefix.startIndex, next < prefix.endIndex,
                   prefix[prefix.index(before:i)].isLetter, prefix[next].isLetter { continue }
            }
            if let end = closing {
                if c == end { closing = nil }
            } else {
                switch c {
                case "“": closing = "”"
                case "‘": closing = "’"
                case "\"","'": closing = c
                default: break
                }
            }
        }
        return closing != nil
    }

    // Segment timestamps are not always populated for partial results. In
    // that case require the same command prefix from the preceding pause.
    func command(_ text: String, gap: Double?, precedingText: String?) -> String? {
        guard let prefix = VoiceCommand.ending(text), !prefix.isEmpty,
              let lastPause, let lastSound, phraseStart - lastPause >= Self.before,
              lastSound - phraseStart <= 1.4, quiet >= Self.after,
              !Self.insideQuote(prefix) else { return nil }
        if let gap {
            guard gap >= Self.before else { return nil }
        } else {
            guard let precedingText, Self.sameDraft(precedingText,prefix) else { return nil }
        }
        guard case .paste = try? VoiceCommand.resolve(prefix,label:"PASTE") else { return nil }
        return prefix
    }

    static func words(_ text: String) -> String {
        text.lowercased().split(whereSeparator:{ !$0.isLetter && !$0.isNumber }).joined(separator:" ")
    }
}

// Timing and an optional, bounded in-memory clip. No audio files.
final class VoiceLevel: @unchecked Sendable {
    private let lock = NSLock()
    private var value = VoiceEndpoint()
    private var peak: Float = 0
    private var noise: Float = 0
    // Keep a short lead-in before speech and a rolling window up to maxSeconds
    // (dropping the oldest audio when long continuous sound exceeds maxSeconds)
    // so live listening never times out during ambient audio or long commands.
    // Only an actual microphone/sample-rate change invalidates the capture.
    private var collect: Bool
    private let maxSeconds: Int
    private var invalid = false
    private var rollCount = 0
    private var rate = 0.0
    private var onset = false
    private var samples: [Float] = []
    init(collectAudio: Bool = false, maxSeconds: Int = 8) {
        collect = collectAudio
        self.maxSeconds = min(24,max(1,maxSeconds))
    }

    var captureFailed: Bool { lock.withLock { invalid } }
    var rolledCount: Int { lock.withLock { rollCount } }

    func discardAudio() {
        lock.withLock { collect = false; samples = [] }
    }

    func audioSnapshot() -> SpeechClip? {
        capture()?.clip
    }

    func capture() -> (timing: VoiceEndpoint, clip: SpeechClip)? {
        lock.withLock {
            guard collect, onset, rate > 0, samples.count >= Int(rate * 0.08) else { return nil }
            return (value,SpeechClip(samples:samples,rate:rate))
        }
    }
    func readMeter() -> Double {
        lock.withLock {
            let amplitude = sqrt(peak)
            peak = 0
            return min(1,max(0,Double(1 + log10(max(0.0001,amplitude)) / 2.8)))
        }
    }
    var snapshot: VoiceEndpoint { lock.withLock { value } }

    func consume(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.floatChannelData?[0], buffer.format.sampleRate > 0 else { return }
        let count = Int(buffer.frameLength), stride = buffer.stride
        let rate = buffer.format.sampleRate
        let step = max(1,Int(rate * 0.02))
        lock.withLock {
            var start = 0
            while start < count {
                let end = min(start + step,count)
                var power: Float = 0
                for index in start..<end {
                    let sample = samples[index * stride]
                    power += sample * sample
                }
                let mean = power / Float(end-start)
                peak = max(peak,mean)
                let seconds = Double(end-start)/rate
                // Start at -46 dBFS. Learn a low, steady room floor from
                // quiet frames only. Keep 6 dB headroom, capped at -34 dBFS,
                // so continuous speech cannot raise its own threshold.
                if value.elapsed == 0, mean < 0.0001 { noise = mean }
                let voiced = mean > max(0.000025,min(0.0004,noise * 4))
                if !voiced { noise += Float(min(seconds / 0.4,1)) * (mean - noise) }
                value.add(seconds:seconds,voiced:voiced)
                if onset, value.voicedSeconds < 0.10, value.quiet > 1.2 {
                    // A single transient should not consume the whole clip
                    // allowance while an otherwise idle microphone waits.
                    onset = false
                    self.samples.removeAll(keepingCapacity:true)
                    value = VoiceEndpoint()
                }
                if collect {
                    guard (8000...96000).contains(rate), self.rate == 0 || self.rate == rate else {
                        invalid = true
                        collect = false
                        self.samples = []
                        start = end
                        continue
                    }
                    let chunk = end - start
                    let maxSamples = Int(rate * Double(maxSeconds))
                    if self.samples.count + chunk > maxSamples {
                        // Slide the window forward: trim oldest ~4 s (or keep 80% of maxSeconds)
                        // so continuous playback or long speech rolls smoothly instead of timing out.
                        let keepSeconds = maxSeconds > 6 ? maxSeconds - 4 : max(1, maxSeconds - 1)
                        let keepSamples = min(maxSamples, max(chunk, Int(rate * Double(keepSeconds))))
                        let targetBeforeAppend = max(0, keepSamples - chunk)
                        if self.samples.count > targetBeforeAppend {
                            self.samples.removeFirst(self.samples.count - targetBeforeAppend)
                        }
                        rollCount += 1
                    }
                    self.rate = rate
                    onset = onset || voiced
                    if !onset && self.samples.count > Int(rate * 0.4) {
                        self.samples.removeFirst(Int(rate * 0.2))
                    }
                    for i in start..<end { self.samples.append(samples[i * stride]) }
                }
                start = end
            }
        }
    }
}

struct SpeechClip: Sendable {
    let samples: [Float]
    let rate: Double

    // Convert a snapshot on the worker queue, never on the input tap.
    func pcm16() throws -> Data {
        let failure = VoiceFailure("Could not prepare the speech clip.")
        guard (8000...96000).contains(rate), !samples.isEmpty, samples.count <= Int(rate*24),
              let source = AVAudioFormat(standardFormatWithSampleRate:rate,channels:1),
              let target = AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:16000,channels:1,interleaved:false),
              let converter = AVAudioConverter(from:source,to:target),
              let input = AVAudioPCMBuffer(pcmFormat:source,frameCapacity:AVAudioFrameCount(samples.count)),
              let output = AVAudioPCMBuffer(pcmFormat:target,frameCapacity:384000) else { throw failure }
        input.frameLength = input.frameCapacity
        samples.withUnsafeBufferPointer { raw in input.floatChannelData![0].update(from:raw.baseAddress!,count:raw.count) }
        // AVAudioConverter invokes its input block synchronously, possibly
        // more than once to flush the resampler.
        final class Feed: @unchecked Sendable { var pending: AVAudioPCMBuffer? }
        let feed = Feed()
        feed.pending = input
        var error:NSError?
        let state = converter.convert(to:output,error:&error) { _,status in
            guard let buffer = feed.pending else { status.pointee = .endOfStream; return nil }
            feed.pending = nil
            status.pointee = .haveData
            return buffer
        }
        guard state != .error, error == nil, output.frameLength > 0 else { throw failure }
        return Data(bytes:output.int16ChannelData![0],count:Int(output.frameLength)*2)
    }
}
