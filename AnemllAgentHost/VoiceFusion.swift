import Foundation
import AppKit
import Darwin

/// Recognition context belongs to a single native window. Only local
/// speech receives vocabulary. The independent local target search
/// below has no access to the user's custom vocabulary.
/// A tab hint can help resolve a read. It cannot authorize a press or a launch.
struct SpeechScene {
    var tabs: [String] = []
    var current: @MainActor () async -> Bool = { true }

    // Foreground tools such as a terminal monitor have no application
    // bundle. Read only short process names for this user's foreground tty
    // jobs. Never read arguments, environment, output or terminal contents.
    static func terminalTools() -> [String] {
        var key = [CTL_KERN,KERN_PROC,KERN_PROC_UID,Int32(getuid())]
        var bytes = 0
        let stride = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&key,4,nil,&bytes,nil,0) == 0, bytes > 0, bytes < stride*8192 else { return [] }
        var jobs = [kinfo_proc](repeating:kinfo_proc(),count:bytes/stride + 32)
        bytes = jobs.count*stride
        guard jobs.withUnsafeMutableBytes({ sysctl(&key,4,$0.baseAddress,&bytes,nil,0) }) == 0 else { return [] }
        var names = Set<String>()
        for var job in jobs.prefix(bytes/stride) where job.kp_eproc.e_tdev != -1 &&
            job.kp_eproc.e_tpgid > 0 && job.kp_eproc.e_tpgid == job.kp_eproc.e_pgid {
            let name = withUnsafeBytes(of:&job.kp_proc.p_comm) {
                String(decoding:$0.prefix(while:{ $0 != 0 }),as:UTF8.self)
            }
            if name.count >= 3, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) {
                names.insert(name)
            }
        }
        return Array(names.sorted().prefix(10))
    }

    static func vocabulary(_ raw: String) -> [String] {
        raw.split(whereSeparator:{ $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in:.whitespaces) }
            .filter(eligible).prefix(32).map { $0 }
    }

    static func eligible(_ label: String) -> Bool {
        VoiceCommand.usableText(label) && label.count <= 64 && !label.contains("://") && !label.contains("CC-") &&
            !label.contains("@") && !label.contains("/") && !VoiceEndpoint.words(label).isEmpty
    }

    static func hints(applications: [String], windows: [String] = [], tabs: [String], custom: [String] = []) -> [String] {
        var seen = Set<String>()
        var result = [String]()
        var names = ["Pi","Safari","command","over","mute mic"]
        names.append(contentsOf:custom.prefix(32))
        names.append(contentsOf:applications.prefix(20))
        let titles = (Array(windows.prefix(10)) + tabs.prefix(12)).filter(eligible)
        let terms = titles.flatMap { $0.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) }
            .filter { $0.count >= 3 && $0.dropFirst().contains(where: \.isUppercase) }.prefix(16).map(String.init)
        for raw in names + terms + titles {
            let label = raw.trimmingCharacters(in:.whitespacesAndNewlines)
            guard eligible(label), seen.insert(VoiceEndpoint.words(label)).inserted else { continue }
            result.append(label)
        }
        return Array(result.prefix(90))
    }

    // Use individual proper nouns from safe visible titles, never a whole
    // URL, private title, or instructional phrase as a speech prefix.
    static func tabVocabulary(_ titles: [String]) -> [String] {
        var hints = [String]()
        for topic in titles.prefix(12).compactMap(QwenPrivacy.tabTopic) {
            let terms: [Substring] = topic.split { !$0.isLetter && !$0.isNumber }.filter {
                (3...18).contains($0.count) && $0.first?.isUppercase == true
            }
            for word in terms.prefix(2) { hints.append(String(word)) }
        }
        return Array(hints.prefix(12))
    }

    // Whisper accepts a short list of names as a text prefix (capped at 32 prompt tokens).
    // Never hardcode brand/app lists — derive hints strictly from explicit user vocabulary
    // and apps/tabs currently visible on the active Space so Whisper does not bias common
    // verbs (e.g. "close" -> "Claude") or hallucinate off-Space names on silence.
    static func whisperHints(custom: [String], applications: [String]) -> [String] {
        var seen = Set<String>()
        var names = [String]()
        for raw in custom + applications {
            guard let name = QwenPrivacy.name(raw), name.utf8.count <= 40,
                  name.allSatisfy({ $0.isLetter || $0.isNumber || " -+".contains($0) }),
                  QwenPrivacy.allows(name) else { continue }
            let key = VoiceEndpoint.words(name)
            let words = Set(key.split(separator:" "))
            guard words.count <= 4, words.isDisjoint(with:["open","start","launch","show","activate",
                "bring","switch","mute","over","command","close","quit"]), seen.insert(key).inserted else { continue }
            names.append(name)
            if names.count == 12 { break }
        }
        return names
    }
}

private protocol SpeechReply: Decodable, Sendable { var id: String { get } }

struct WhisperReading: SpeechReply {
    let id: String
    let transcript: String
    let confidence: Float
    let silence: Float

    var reliable: Bool {
        !isSilenceHallucination &&
        (0.55...1).contains(confidence) && (0..<0.5).contains(silence) &&
            VoiceCommand.usableText(transcript) && !VoiceEndpoint.words(transcript).isEmpty
    }

    var isTabNumber: Bool {
        let words = VoiceEndpoint.words(transcript)
        return ["one","two","three","four","five","six","seven","eight","nine",
                "first","second"].contains(words) || (words.count == 1 && "123456789".contains(words))
    }

    // The caller additionally checks for the corresponding live question.
    var isShortAnswer: Bool {
        guard (0.20...1).contains(confidence), (0..<0.5).contains(silence),
              VoiceCommand.usableText(transcript), !transcript.contains("?") else { return false }
        return isTabNumber || ["no","nope","cancel","stop"].contains(VoiceEndpoint.words(transcript))
    }

    /// Filter well-known Whisper silence/noise hallucinations ("Thanks for watching!")
    /// and ultra-low-confidence single filler words ("and" at 3-15%) from quiet ambient noise.
    var isSilenceHallucination: Bool {
        let words = VoiceEndpoint.words(transcript)
        let fillers: Set<String> = ["and", "the", "a", "uh", "um", "you", "yeah", "oh", "hmm", "so"]
        if fillers.contains(words) && confidence < 0.25 {
            return true
        }
        let phrases: Set<String> = [
            "thanks for watching", "thank you for watching", "thanks for listening",
            "thank you for listening", "please subscribe", "like and subscribe",
            "see you next time", "subtitles by", "amara org"
        ]
        return phrases.contains(words) && confidence < 0.90
    }
}

protocol SpeechTranscribing: Sendable {
    func warm()
    func unload()
    func transcribe(_ clip: SpeechClip, hints: [String]) async throws -> WhisperReading
}

struct SpeechReading: SpeechReply {
    let id: String
    let gemma: String
    let scores: [Double]   // Gemma, then Apple best and alternatives in request order
    var audio: [Double]? = nil
}

/// A snapshot grants no access to an element. Discard if focus or labels
/// change while ranking. A response can only be shown as a suggestion.
struct ScreenLabels {
    static let maxLabels = 96
    let labels: [String]
    var roles: [String:String] = [:]
    var app = ""
    var window = ""
    // Local capabilities only. Model replies cannot manufacture a handle.
    var rows: [String:@MainActor () async throws -> String] = [:]
    // Verified native control/menu press closures supplied only by the host.
    // The Bool parameter indicates activation (click/press/connect/open) vs select-only.
    var actions: [String:@MainActor (Bool) async throws -> String] = [:]
    var indicate: (@MainActor (String) -> Void)?
    var current: @MainActor () async -> Bool = { true }

    init(_ source: [String], current: @escaping @MainActor () async -> Bool = { true }) {
        var seen = Set<String>()
        labels = Array(source.map { $0.trimmingCharacters(in:.whitespacesAndNewlines) }.filter {
            SpeechScene.eligible($0) && $0.utf8.count <= 180 &&
            seen.insert(VoiceEndpoint.words($0)).inserted
        }.prefix(Self.maxLabels))
        self.current = current
    }

    static func accepts(_ text: String) -> Bool {
        guard SpeechChoice.eligible(text), text.count <= 150 else { return false }
        let words = Set(VoiceEndpoint.words(text).split(separator:" "))
        return !words.isEmpty && words.isDisjoint(with:["except","avoid","nor","neither","cannot","cant",
            "shouldn","wouldn","couldn","isn","won","t","before","after","then","and","or",
            "paste","copy","insert","type","dictate","password","secret","token"])
    }

    func shortlist(_ reading: SpeechReading, limit: Int = 3) -> [String] {
        let text = reading.scores, audio = reading.audio ?? []
        guard limit > 0, text.count == labels.count, !labels.isEmpty, audio.isEmpty || audio.count == labels.count,
              (text + audio).allSatisfy({ $0.isFinite && abs($0) <= 1.001 }) else { return [] }
        // Audio is a second retrieval signal. It can surface a misheard
        // title, but it never supplies an instruction or approves an action.
        let rank = labels.indices.sorted {
            let lhs = audio.isEmpty ? text[$0] : 0.65*text[$0] + 0.35*audio[$0]
            let rhs = audio.isEmpty ? text[$1] : 0.65*text[$1] + 0.35*audio[$1]
            return lhs > rhs
        }
        guard let first = rank.first, text[first] >= 0.69 ||
              (!audio.isEmpty && audio[first] >= 0.72 && text[first] >= 0.60) else { return [] }
        return rank.prefix(limit).map { labels[$0] }
    }
}

/// A question belongs to a single, short-lived turn. Only the host can
/// supply the verified, reversible selection closures.
struct PendingQuestion {
    struct Option {
        let name: String
        let resolve: @MainActor () async throws -> String
    }
    enum Response: Equatable { case pick(Int), decline, unclear }
    let id = UUID()
    let deadline: ContinuousClock.Instant
    let options: [Option]
    let measurement: UInt64?

    init(options:[Option],measurement:UInt64?,seconds:Int = 4) {
        self.options = options
        self.measurement = measurement
        self.deadline = .now + .seconds(seconds)
    }

    func answer(_ text: String) -> Response? {
        let words = VoiceEndpoint.words(text)
        switch words {
        case "no", "nope", "no thanks", "cancel", "stop", "never mind", "nevermind", "do not", "don t":
            return .decline
        case "yes", "yeah", "yes please", "go ahead", "do it":
            return options.count == 1 && !text.contains("?") ? .pick(0) : .unclear
        case "no the other one", "the other one", "other one", "second", "second one", "the second one", "two", "2":
            return options.count == 2 ? .pick(1) : .unclear
        case "first", "first one", "the first one", "one", "1":
            return options.count == 2 ? .pick(0) : .unclear
        default:
            if options.count == 2, let i = options.firstIndex(where:{ VoiceEndpoint.words($0.name) == words }) {
                return .pick(i)
            }
            if words.range(of:#"^(?:yes|yeah|no|maybe|go ahead|do it|cancel|stop)\b"#,
                           options:.regularExpression) != nil { return .unclear }
            return nil
        }
    }
}

enum SpeechChoice: Equatable {
    case original
    case read(String)
    case review
    case mute

    static func eligible(_ text: String) -> Bool {
        let prohibited: Set<Substring> = ["not","never","don","dont","no","without","unless","if","instead","cancel","stop","except"]
        return VoiceCommand.usableText(text) && text.utf8.count <= 512 &&
            !VoiceCommand.isDictation(text) && !VoiceCommand.isMute(text) &&
            prohibited.isDisjoint(with:VoiceEndpoint.words(text).split(separator:" "))
    }

    static func choose(_ candidates: [String], reading: SpeechReading, tabs: [String],
                       readOnly: Bool) -> Self {
        guard let apple = candidates.first, VoiceCommand.usableText(reading.gemma) else { return .review }
        if VoiceCommand.isDictation(apple) { return .original }
        if VoiceCommand.isMute(reading.gemma) { return .mute }
        let words = VoiceEndpoint.words
        if words(apple) == words(reading.gemma) {
            if !readOnly, case .open(let first) = try? VoiceCommand.resolve(apple,label:"OPEN") {
                guard case .open(let second) = try? VoiceCommand.resolve(reading.gemma,label:"OPEN"),
                      first.caseInsensitiveCompare(second) == .orderedSame else { return .review }
            }
            return .original
        }
        // Even a high audio score must not remove "don't", change an app name
        // or reinterpret a draft. Only a direct tab lookup may be corrected.
        guard readOnly, eligible(apple), eligible(reading.gemma) else { return .review }
        let phrases = [reading.gemma] + candidates
        let scores = reading.scores
        guard scores.count == phrases.count, scores.allSatisfy({ $0.isFinite && abs($0) < 1.001 }) else { return .review }
        guard !tabs.isEmpty, VoiceCommand.isQuestion(apple) else { return .original }
        let question = words(apple).split(separator:" ").prefix(2)
        let titles = tabs.map { " " + words($0) + " " }
        var matches = [String:Int]()
        for (i, phrase) in phrases.enumerated() {
            guard VoiceCommand.isQuestion(phrase), eligible(phrase),
                  words(phrase).split(separator:" ").prefix(2).elementsEqual(question),
                  case .find(let name) = TabQuery.parse(phrase) else { continue }
            let count = titles.filter { $0.contains(" " + name + " ") }.count
            if count > 1 { return .review }
            guard count == 1 else { continue }
            if let prior = matches[name], scores[prior] >= scores[i] { continue }
            matches[name] = i
        }
        guard matches.count <= 1 else { return .review }
        guard let pick = matches.values.first, words(phrases[pick]) != words(apple) else { return .original }
        // Context and acoustics must both support a change. The score is a
        // similarity, never a probability. Recheck the window before use.
        guard scores[pick] >= 0.70, scores[pick] >= scores[1] + 0.005 else { return .review }
        return .read(phrases[pick])
    }
}

protocol LabelMatching: Sendable {
    var isReady: Bool { get }
    func warm()
    func unload()
    func match(_ query: String, labels: [String], clip: SpeechClip?) async throws -> SpeechReading
}

protocol SpeechComparing: LabelMatching {
    func compare(_ clip: SpeechClip, candidates: [String]) async throws -> SpeechReading
}

protocol LabelIndexing: LabelMatching {
    func prepare(_ names: [String]) async throws
}

/// Long-lived, isolated local runtime. Inputs live in memory and anonymous pipes.
/// Loading, conversion and all blocking I/O stay off the UI and audio threads.
final class SpeechWorker: SpeechComparing, LabelIndexing, SpeechTranscribing, @unchecked Sendable {
    struct Runtime {
        let executable: URL
        let arguments: [String]
        let labelsOnly: Bool
        var isWhisper: Bool { executable.lastPathComponent == "AgentWhisper" }

        static func whisper(_ bundle: Bundle = .main) -> Runtime? {
            guard #available(macOS 27, *) else { return nil }
            let fm = FileManager.default
            let executable = bundle.bundleURL.appendingPathComponent("Contents/Helpers/AgentWhisper")
            let root = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/AnemllAgentHost/WhisperSmallEN")
            let files = ["encode.aimodel/main.mlirb","decode.aimodel/main.mlirb","mel.bin","vocabulary.json"]
            guard fm.isExecutableFile(atPath:executable.path),
                  files.allSatisfy({ fm.isReadableFile(atPath:root.appendingPathComponent($0).path) })
            else { return nil }
            return Runtime(executable:executable,arguments:[root.path],labelsOnly:false)
        }

        static func nativeIndex(_ bundle: Bundle = .main) -> Runtime? {
            guard #available(macOS 27, *) else { return nil }
            let fm = FileManager.default
            let executable = bundle.bundleURL.appendingPathComponent("Contents/Helpers/AgentLabels")
            let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".anemll-embeddings/ane")
            let required = ["host/tokenizer.model","host/embed_tokens.safetensors",
                            "text_embeds_s320/text_embeds_s320.aimodel/main.mlirb"]
            guard fm.isExecutableFile(atPath:executable.path),
                  required.allSatisfy({ fm.isReadableFile(atPath:root.appendingPathComponent($0).path) })
            else { return nil }
            return Runtime(executable:executable,arguments:[],labelsOnly:true)
        }
    }
    private struct Request: Encodable {
        let id: String
        let candidates: [String]
        let pcm: Data?
        let query: String?
        let labels: [String]?
    }
    private let queue = DispatchQueue(label:"com.anemll.audio",qos:.userInitiated)
    // A cancel can arrive while the inference queue blocks reading a reply.
    // Serialize it with the full PCM request and retire each ID after one reply.
    private let inputQueue = DispatchQueue(label:"com.anemll.audio.input",qos:.userInitiated)
    private var activeInput: (id: String, pipe: FileHandle)?
    private let runtime: Runtime
    private var process: Process?
    private var writer: FileHandle?
    private var reader: FileHandle?
    private var idle: DispatchWorkItem?
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        var value: Bool {
            get { lock.withLock { flag } }
            set { lock.withLock { flag = newValue } }
        }
    }
    private let ready = Flag()
    var isReady: Bool { ready.value }
    private var failure: VoiceFailure {
        VoiceFailure(runtime.isWhisper ? "Local Whisper is unavailable. Check the Core AI speech model." :
                     runtime.labelsOnly ? "Native label matching is unavailable." :
                     "Local Gemma speech is unavailable. Check the audio runtime.")
    }
    init(_ runtime: Runtime) { self.runtime = runtime }

    func warm() {
        queue.async {
            do { try self.load(); self.expire() }
            catch { self.close() }
        }
    }

    func unload() { queue.async { self.close() } }

    private func close() {
        ready.value = false
        idle?.cancel()
        idle = nil
        try? writer?.close()
        try? reader?.close()
        if let process, process.isRunning { process.terminate() }
        writer = nil
        reader = nil
        process = nil
    }

    private func expire() {
        idle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.close() }
        idle = work
        queue.asyncAfter(deadline:.now()+120,execute:work)
    }

    private func line() throws -> Data {
        guard let reader else { throw failure }
        var reply = Data()
        while reply.last != 10 {
            let block = reader.availableData
            guard !block.isEmpty, reply.count + block.count < 8192 else { throw failure }
            reply.append(block)
        }
        return reply.dropLast()
    }

    private func load() throws {
        if process?.isRunning == true { return }
        close()
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = runtime.executable
        child.arguments = runtime.arguments
        child.environment = ProcessInfo.processInfo.environment.filter { ["HOME","TMPDIR"].contains($0.key) }
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor,F_SETNOSIGPIPE,1)
        try child.run()
        process = child
        writer = input.fileHandleForWriting
        reader = output.fileHandleForReading
        let timer = DispatchWorkItem { if child.isRunning { child.terminate() } }
        DispatchQueue.global().asyncAfter(deadline:.now()+120,execute:timer)
        defer { timer.cancel() }
        guard try line() == Data("READY".utf8) else { throw failure }
        ready.value = true
    }

    func compare(_ clip: SpeechClip, candidates: [String]) async throws -> SpeechReading {
        guard !runtime.labelsOnly, !runtime.isWhisper else { throw failure }
        return try await run(clip,candidates:candidates,query:nil,labels:nil)
    }

    func transcribe(_ clip: SpeechClip, hints: [String]) async throws -> WhisperReading {
        guard runtime.isWhisper, hints.count <= 24 else { throw failure }
        return try await run(clip,candidates:hints,query:nil,labels:nil)
    }

    func prepare(_ names: [String]) async throws {
        guard runtime.labelsOnly, (1...ScreenLabels.maxLabels).contains(names.count) else { throw failure }
        // Small batches let foreground requests get ahead of background
        // indexing, and bound work after cancellation or a focus change.
        for start in stride(from:0,to:names.count,by:4) {
            try Task.checkCancellation()
            let batch = Array(names[start..<min(start+4,names.count)])
            let _: SpeechReading = try await run(nil,candidates:[],query:nil,labels:batch)
        }
    }

    func match(_ query: String, labels: [String], clip: SpeechClip?) async throws -> SpeechReading {
        let cap = runtime.labelsOnly ? ScreenLabels.maxLabels : 32
        guard !runtime.isWhisper, ScreenLabels.accepts(query), (1...cap).contains(labels.count) else { throw failure }
        if !runtime.labelsOnly || labels.count <= 32 {
            return try await run(runtime.labelsOnly ? nil : clip,candidates:[],query:query,labels:labels)
        }
        // Rank-before-cut: score up to 96 cached labels in 32-item slices
        // without exceeding AgentLabels' per-request JSON line budget.
        var combined = [Double]()
        combined.reserveCapacity(labels.count)
        var lastID = UUID().uuidString
        for start in stride(from:0,to:labels.count,by:32) {
            try Task.checkCancellation()
            let slice = Array(labels[start..<min(start+32,labels.count)])
            let part: SpeechReading = try await run(nil,candidates:[],query:query,labels:slice)
            guard part.scores.count == slice.count else { throw failure }
            combined.append(contentsOf:part.scores)
            lastID = part.id
        }
        return SpeechReading(id:lastID,gemma:"",scores:combined,audio:nil)
    }

    private func run<Reply: SpeechReply>(_ clip: SpeechClip?, candidates: [String], query: String?,
                                         labels: [String]?) async throws -> Reply {
        let cancelled = Flag()
        let id = UUID().uuidString
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                queue.async {
                    do {
                        guard !cancelled.value else { throw CancellationError() }
                        if self.runtime.isWhisper { try self.load() }
                        guard let writer = self.writer, let child = self.process, child.isRunning else { throw self.failure }
                        let timer = DispatchWorkItem { if child.isRunning { child.terminate() } }
                        DispatchQueue.global().asyncAfter(deadline:.now()+6,execute:timer)
                        defer { timer.cancel() }
                        let request = Request(id:id,candidates:candidates,pcm:try clip?.pcm16(),
                                              query:query,labels:labels)
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.withoutEscapingSlashes]
                        var data = try encoder.encode(request)
                        data.append(10)
                        try self.inputQueue.sync {
                            guard !cancelled.value else { throw CancellationError() }
                            try writer.write(contentsOf:data)
                            if self.runtime.isWhisper { self.activeInput = (id,writer) }
                        }
                        defer { self.inputQueue.sync { self.activeInput = nil } }
                        let answer = try JSONDecoder().decode(Reply.self,from:self.line())
                        guard answer.id == request.id else { throw self.failure }
                        guard !cancelled.value else { throw CancellationError() }
                        result.resume(returning:answer)
                    } catch {
                        if !(error is CancellationError) { self.close() }
                        result.resume(throwing:error)
                    }
                    self.expire()
                }
            }
        } onCancel: {
            cancelled.value = true
            guard self.runtime.isWhisper else { return }
            self.inputQueue.async {
                guard let input = self.activeInput, input.id == id else { return }
                let cancel = Data("{\"cancel\":\"\(id)\"}\n".utf8)
                try? input.pipe.write(contentsOf:cancel)
            }
        }
    }
}
