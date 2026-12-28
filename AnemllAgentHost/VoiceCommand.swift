import Foundation

struct VoiceFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum VoiceCommand: Equatable {
    case open(String)
    case paste(String)

    // Consume only a separate final word. Speech recognition may revise a
    // partial "over" into "over there", so callers also await a final result.
    static func ending(_ text: String) -> String? {
        guard let range = text.range(of: #"(?i)(?:^|[\s,]+)over[.?!,]*\s*$"#, options: .regularExpression) else { return nil }
        return String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isMute(_ text: String) -> Bool {
        ["mute","mute mic","mute the mic","mute microphone","mute the microphone","mute mike"]
            .contains(VoiceEndpoint.words(text))
    }

    static func usableText(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 2048 &&
            !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.value == 0x2028 || $0.value == 0x2029 }
    }

    private static let prefix = #"(?i)^(?:(?:can|could|would) you )?(?:please )?"#
    private static let insertion = #"(?:paste|insert|put|type|copy) "#
    private static let destination = #"(?:in|into|to) (?:the )?(?:active |current )?(?:pi|pie|π)(?: editor| prompt| window)?"#

    // A pause immediately after naming the destination is part of dictation
    // even when no text to insert has been recognized yet.
    static func isDictation(_ text: String) -> Bool {
        guard usableText(text) else { return false }
        return (try? resolve(text,label:"PASTE")) != nil ||
            text.trimmingCharacters(in:.whitespaces).range(
                of:prefix + insertion + destination + #"\b"#,options:.regularExpression) != nil
    }

    // Questions have a separate, display-only inference path. Never route a
    // quoted question in a Pi draft to that path.
    static func isQuestion(_ text: String) -> Bool {
        guard usableText(text),
              !isDictation(text),
              (try? resolve(text,label:"OPEN")) == nil else { return false }
        let words = text.trimmingCharacters(in:.whitespaces)
        // Explicit imperative prohibitions ("do not click ...", "don't open ...", "never ...")
        // are NEVER questions even though "do" starts interrogatives.
        if words.range(of: #"(?i)^(?:do\s+not|don['’]?t|never)\b"#, options: .regularExpression) != nil,
           !words.hasSuffix("?") {
            return false
        }
        return words.hasSuffix("?") || words.range(
            of:#"(?i)^(?:what|where|when|why|which|whose|who|how|is|are|can|could|will|would|does|did|do|should|explain|tell me)\b.+"#,
            options:.regularExpression) != nil
    }

    // Gemma selects the operation, but never supplies an executable, app
    // name, or text. Extract those verbatim from the user's single request.
    static func resolve(_ transcript: String, label: String) throws -> VoiceCommand {
        let invalid = VoiceFailure("Say “Open Safari” or “Paste into active Pi command status”.")
        guard usableText(transcript) else { throw invalid }
        let text = transcript.trimmingCharacters(in: .whitespaces)
        func capture(_ suffix: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: prefix + suffix),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at:1), in: text) else { return nil }
            return String(text[range]).trimmingCharacters(in: .whitespaces)
        }
        switch label {
        case "OPEN":
            if let app = capture(#"(?:open|start|launch|show|activate|bring up|switch to) (?:the )?([\p{L}\p{N}][\p{L}\p{N} &+.-]{0,79}?)(?: app| application)?[.!?]?$"#),
               !app.contains("..") {
                return .open(app)
            }
            // Handle ASR-collapsed launch utterances such as "OpenREX" where
            // the verb fuses directly into a capitalized app name.
            if let regex = try? NSRegularExpression(pattern: #"^(?:[Oo]pen|[Ss]tart|[Ll]aunch)([A-Z][\p{L}\p{N}]{1,39})[.!?]?$"#),
               let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let range = Range(match.range(at: 1), in: text) {
                return .open(String(text[range]))
            }
            throw invalid
        case "PASTE":
            let tail = #"(?:[,:]? (?:the )?(?:command|text|words))?[,:]? +(.+)$"#
            guard var value = capture(insertion + destination + tail) ??
                    capture(insertion + #"(?:the )?(?:command |text |words )?(.+?) "# + destination + #"[.!?]?$"#) else { throw invalid }
            for (left,right) in [("“","”"),("\"","\""),("‘","’"),("'","'")] where value.count >= 2 &&
                value.hasPrefix(left) && value.hasSuffix(right) {
                value = String(value.dropFirst().dropLast())
                break
            }
            guard usableText(value), !value.trimmingCharacters(in: .whitespaces).isEmpty else { throw invalid }
            return .paste(value)
        default: throw invalid
        }
    }
}

struct QuestionTurn: Encodable {
    let question: String
    let answer: String
}

private struct QuestionRequest: Encodable {
    let question: String
    let history: [QuestionTurn]
    let desktop: Bool
    let hasPair: Bool?
    var choices: [String]?
    var thinking: Bool?
    var page: String?

    init(question: String, history: [QuestionTurn], desktop: Bool = false, hasPair: Bool = false) {
        self.question = question
        self.history = history
        self.desktop = desktop
        self.hasPair = desktop ? hasPair : nil
    }
}

// One foreground intent per instance. The inference queue waits for one
// reply at a time. A separate serial writer can cancel the active generation
// without blocking the main actor or interleaving bytes with another request.
final class GemmaClassifier: @unchecked Sendable {
    private final class Ticket: @unchecked Sendable {
        let id = UUID().uuidString
        private let lock = NSLock()
        private var cancelled = false
        private var interrupt: (() -> Void)?

        func cancel() {
            lock.withLock {
                guard !cancelled else { return }
                cancelled = true
                interrupt?()
            }
        }

        // Never send a cancel frame before the complete request. Catch
        // cancellation during process startup or the first pipe write.
        func sent(_ interrupt: @escaping () -> Void) {
            lock.withLock {
                if cancelled { interrupt() } else { self.interrupt = interrupt }
            }
        }

        var isCancelled: Bool { lock.withLock { cancelled } }
    }

    private let latestLock = NSLock()
    private var latest: Ticket?
    private let writer = DispatchQueue(label:"com.anemll.gemma.input",qos:.userInitiated)
    private let queue = DispatchQueue(label: "com.anemll.gemma", qos: .userInitiated)
    private var worker: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var selected: URL?
    private var idle: DispatchWorkItem?
    private let executable: URL

    init(executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/AgentGemma")) {
        self.executable = executable
    }

    static var defaultFolder: URL {
        if let path = ProcessInfo.processInfo.environment["FORGE_E2B_BUNDLE"], !path.isEmpty {
            return URL(fileURLWithPath:(path as NSString).expandingTildeInPath)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let native = home.appendingPathComponent("Library/Application Support/AnemllAgentHost/ForgeE2B")
        // Existing installations may keep the same native data in the old
        // export directory. No Python or LiteRT installation is required.
        let previous = home.appendingPathComponent("SourceRelease/GITHUB/ML_playground/CoreAI-LiteRT/standalone/bundle")
        return hasWeights(native) || !hasWeights(previous) ? native : previous
    }

    static func hasWeights(_ folder: URL) -> Bool {
        ["tokenizer.model","tree8.aimodel","drafter.aimodel","layers.npy","tokens.npy"].allSatisfy {
            FileManager.default.isReadableFile(atPath: folder.appendingPathComponent($0).path)
        }
    }

    func validate(_ folder: URL) throws {
        guard #available(macOS 27, *), FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw VoiceFailure("Build the Gemma worker with Forge on an Apple silicon Mac running macOS 27.")
        }
        guard Self.hasWeights(folder) else { throw VoiceFailure("Choose the Gemma E2B folder containing tree8.aimodel and tokenizer.model.") }
    }

    private func close() {
        idle?.cancel()
        try? input?.close()
        try? output?.close()
        if let worker, worker.isRunning { worker.terminate() }
        worker = nil
        input = nil
        output = nil
        selected = nil
    }

    func unload() {
        latestLock.withLock {
            latest?.cancel()
            latest = nil
            queue.async { self.close() }
        }
    }

    private func infer(_ text: String, question: QuestionRequest?, in folder: URL, ticket: Ticket) throws -> String {
        try validate(folder)
        if worker?.isRunning != true || selected != folder {
            close()
            let child = Process(), incoming = Pipe(), outgoing = Pipe()
            child.executableURL = executable
            child.arguments = [folder.path,"--requests-v1"]
            _ = fcntl(incoming.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            child.standardInput = incoming
            child.standardOutput = outgoing
            child.standardError = FileHandle.nullDevice
            child.environment = ProcessInfo.processInfo.environment.filter {
                ["HOME","TMPDIR","MPSGRAPH_ANE_BONDED_COMPILE_MODE"].contains($0.key)
            }
            try child.run()
            worker = child
            input = incoming.fileHandleForWriting
            output = outgoing.fileHandleForReading
            selected = folder
        }
        guard let input, let output, let worker else { throw VoiceFailure("Gemma failed to start.") }
        idle?.cancel()
        defer {
            let timer = DispatchWorkItem { [weak self] in self?.close() }
            idle = timer
            queue.asyncAfter(deadline: .now() + 120, execute: timer)
        }
        let timeout = DispatchWorkItem { if worker.isRunning { worker.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 180, execute: timeout)
        defer { timeout.cancel() }
        let key = Data((ticket.id + " ").utf8)
        var data = key
        if let question { data.append(try JSONEncoder().encode(question)) }
        else { data.append(try JSONEncoder().encode(text)) }
        data.append(10)
        try writer.sync {
            guard !ticket.isCancelled else { throw CancellationError() }
            try input.write(contentsOf:data)
        }
        let cancel = Data((ticket.id + "\n").utf8)
        ticket.sent { [writer] in
            writer.async { try? input.write(contentsOf:cancel) }
        }
        var reply = Data()
        while reply.last != 10 && reply.count < 4096 {
            let bytes = output.availableData
            guard !bytes.isEmpty else {
                throw VoiceFailure("Gemma stopped or timed out. Check the E2B folder and available memory.")
            }
            reply.append(bytes)
        }
        guard reply.starts(with:key) else {
            // Model startup can fail before the first request is read.
            if let error = try? JSONDecoder().decode(String.self,from:reply), error.hasPrefix("ERROR: ") {
                throw VoiceFailure(String(error.dropFirst(7)))
            }
            throw VoiceFailure("Gemma returned a reply for an unexpected request.")
        }
        let label = try JSONDecoder().decode(String?.self, from:reply.dropFirst(key.count))
        guard !ticket.isCancelled else { throw CancellationError() }
        guard let label else { throw VoiceFailure("Gemma returned an incomplete reply.") }
        if label.hasPrefix("ERROR: ") { throw VoiceFailure(String(label.dropFirst(7))) }
        return label
    }

    private func request(_ text: String, folder: URL, question: QuestionRequest?) async throws -> String {
        try Task.checkCancellation()
        guard VoiceCommand.usableText(text) else { throw VoiceFailure("No usable command heard.") }
        let ticket = Ticket()
        latestLock.withLock {
            latest?.cancel()
            latest = ticket
        }
        defer { latestLock.withLock { if latest === ticket { latest = nil } } }
        let label: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !ticket.isCancelled else {
                        continuation.resume(throwing:CancellationError())
                        return
                    }
                    do { continuation.resume(returning: try self.infer(text,question:question,in:folder,ticket:ticket)) }
                    catch is CancellationError { continuation.resume(throwing:CancellationError()) }
                    catch { self.close(); continuation.resume(throwing:error) }
                }
            }
        } onCancel: { ticket.cancel() }
        try Task.checkCancellation()
        guard !ticket.isCancelled else { throw CancellationError() }
        return label
    }

    func desktopRead(_ text: String, folder: URL, hasPair: Bool = false) async throws -> String {
        try await request(text,folder:folder,question:QuestionRequest(question:text,history:[],desktop:true,hasPair:hasPair))
    }

    func chooseLabel(_ text: String, labels: [String], folder: URL, thinking: Bool) async throws -> Int? {
        guard (1...9).contains(labels.count), labels.allSatisfy(VoiceCommand.usableText) else { return nil }
        var prompt = QuestionRequest(question:text,history:[])
        prompt.choices = labels
        prompt.thinking = thinking
        let answer = try await request(text,folder:folder,question:prompt)
        guard answer.count == 1, let number = Int(answer), (1...labels.count).contains(number) else { return nil }
        return number - 1
    }

    func answer(_ text: String, folder: URL, history: [QuestionTurn] = []) async throws -> String {
        let response = try await request(text,folder:folder,question:QuestionRequest(question:text,history:history))
        guard !response.isEmpty, response != "NONE" else { throw VoiceFailure("No answer available. Try rephrasing.") }
        return response
    }

    func answerOnPage(_ text: String, evidence: String, folder: URL) async throws -> String? {
        var input = QuestionRequest(question:text,history:[])
        input.page = evidence
        let reply = try await request(text,folder:folder,question:input)
        return reply.isEmpty || reply == "NONE" ? nil : reply
    }

    func interpret(_ text: String, folder: URL) async throws -> VoiceCommand {
        let label = try await request(text,folder:folder,question:nil)
        return try VoiceCommand.resolve(text, label:label)
    }
}

// A destination must consume an entire running app name. Spacing may
// differ in the transcript. The payload is always a span of the original.
struct EditorRequest: Equatable {
    let name: String?
    let text: String
    let clarify: Bool
    var clipboard = false

    static func parse(_ input:String, apps:[String]) throws -> Self? {
        guard VoiceCommand.usableText(input), !VoiceCommand.isDictation(input) else { return nil }
        let raw = input.trimmingCharacters(in:.whitespaces)
            .replacingOccurrences(of:#"(?i)^(?:(?:please|okay|well|so)[, ]+)+"#,with:"",options:.regularExpression)
        let failure = VoiceFailure("Name one running app and the text, or focus a field and say “type” followed by the text.")
        if let clip = raw.firstMatch(of:#/(?i)^(?:(?:type|put|copy|paste) (?:in|into|to|in two) (?:the )?clipboard[,:]? +)(.+)$/#) {
            let value = String(clip.1)
            guard VoiceCommand.usableText(value), value.utf8.count <= 1024 else { throw failure }
            return .init(name:nil,text:value,clarify:true,clipboard:true)
        }
        func command(_ name:String?, _ payload:String, clarify:Bool = false) throws -> Self {
            var value = payload.trimmingCharacters(in:.whitespaces)
            guard !value.isEmpty else { throw failure }
            let quoted = (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("“") && value.hasSuffix("”"))
            if quoted && value.count >= 2 { value = String(value.dropFirst().dropLast()) }
            guard VoiceCommand.usableText(value), !value.trimmingCharacters(in:.whitespaces).isEmpty,
                  value.utf8.count <= 1024,
                  quoted || (
                     value.range(of:#"(?i)\b(?:search (?:bar|box|field)|address bar|url field|password|secret|token|then|and (?:press|click|submit|type|open|send|delete)|press (?:enter|return))\b"#,options:.regularExpression) == nil)
            else { throw failure }
            return Self(name:name,text:value,clarify:clarify)
        }
        func key(_ s:String) -> String { VoiceEndpoint.words(s).replacingOccurrences(of:" ",with:"") }
        func named(_ s:String) throws -> String? {
            let k = key(s)
            guard !k.isEmpty else { return nil }
            let names = apps.filter { key($0) == k }
            guard names.count <= 1 else { throw VoiceFailure("More than one running app has that name.") }
            return names.first
        }
        if let parts = raw.firstMatch(of:#/(?i)^in (.{1,48}?),? type (.+)$/#) {
            guard let name = try named(String(parts.1)) else { throw failure }
            return try command(name,String(parts.2))
        }
        guard let parts = raw.firstMatch(of:#/(?i)^type (.+)$/#) else { return nil }
        let body = String(parts.1)
        if let dest = body.firstMatch(of:#/(?i)^(?:in )?(in two|in|into) (.+)$/#) {
            let rest = String(dest.2)
            let splits = rest.indices.filter { rest[$0].isWhitespace }
            for i in splits.reversed() where rest.distance(from:rest.startIndex,to:i) <= 54 {
                if let name = try named(String(rest[..<i])) {
                    return try command(name,String(rest[rest.index(after:i)...]),clarify:dest.1.lowercased() == "in two")
                }
            }
            guard dest.1.lowercased() == "in", try named(rest) == nil, !rest.lowercased().hasPrefix("into ") else { throw failure }
            return try command(nil,rest,clarify:true)
        }
        if let dest = body.firstMatch(of:#/(?i)^(.+?) (in|into) (.{1,54})$/#) {
            if let name = try named(String(dest.3)) { return try command(name,String(dest.1)) }
            if dest.2.lowercased() == "into" { throw failure }
            return try command(nil,body,clarify:true)
        }
        return try command(nil,body)
    }
}

// A browser draft and a site search are separate capabilities. Query
// text is a span of the final utterance, never text proposed by a model.
struct BrowserInput: Equatable, Sendable {
    enum Mode: Sendable { case address, field, search }
    let mode: Mode
    let scope: String?
    let query: String
    var correction = false

    static func correctedQuery(_ text:String) -> String? {
        guard SpeechChoice.eligible(text), !text.contains("?"), text.count <= 140,
              TabQuery.instructionWords(text) == VoiceEndpoint.words(text) else { return nil }
        let cleaned = text.trimmingCharacters(in:CharacterSet(charactersIn:" .!"))
        let patterns = [#"^(?:i meant|i said|the (?:query|search term) is|type) (.+)$"#,
                        #"^(?:so |actually )?(.+?) is (?:the |a )?(?:company|product|app|person|brand) name$"#]
        for pattern in patterns {
            if let re = try? NSRegularExpression(pattern:pattern,options:.caseInsensitive),
               let match = re.firstMatch(in:cleaned,range:NSRange(cleaned.startIndex...,in:cleaned)),
               let range = Range(match.range(at:1),in:cleaned) {
                let value = String(cleaned[range])
                if safeQuery(value), !value.lowercased().hasPrefix("into ") { return value }
            }
        }
        return nil
    }

    static func parse(_ input: String) -> Self? {
        guard input.count <= 196, !input.contains("?"), SpeechChoice.eligible(input),
              TabQuery.instructionWords(input) == VoiceEndpoint.words(input),
              !VoiceCommand.isDictation(input), !VoiceCommand.isQuestion(input) else { return nil }
        let text = input.trimmingCharacters(in:.whitespaces)
            .replacingOccurrences(of:#"(?i)^(?:(?:well|okay|ok|please|now|so|i said)[, ]+)+"#,with:"",options:.regularExpression)
            .replacingOccurrences(of:#"[.!]+$"#,with:"",options:.regularExpression)
        let owner = #"([\p{L}\p{N}][\p{L}\p{N} .-]{0,36}?)"#
        let bar = #"(?:(?:the |this )?(?:"# + owner + #"(?:['’]s)? )?(?:url(?: bar| field)?|address (?:bar|field)|location bar))"#
        let field = #"(?:the |this )?(?:(?:page|site) )?search (?:bar|box|field|input)"#
        let prefix = #"(?:(?:go to|focus|select|click(?: on)?) )?"#
        let suffix = #"(?:,? (?:and )?)(?:type|enter|put) (.+)"#
        if text.lowercased() == "type search" || text.range(of:"(?i)^" + field + "$",options:.regularExpression) != nil {
            return .init(mode:.field,scope:nil,query:"")
        }
        let namedField = #"(?:(?:in|on) )?(?:the )?"# + owner + #"(?:['’]s)? "# + field
        if let re = try? NSRegularExpression(pattern:"(?i)^" + namedField + "$"),
           let match = re.firstMatch(in:text,range:NSRange(text.startIndex...,in:text)),
           let range = Range(match.range(at:1),in:text), !["type","put","enter","go","focus","click","select"].contains(VoiceEndpoint.words(String(text[range])).split(separator:" ").first ?? "") {
            return .init(mode:.field,scope:String(text[range]),query:"")
        }
        let patterns: [(String,Mode,Int,Int)] = [
            (prefix + bar + suffix,.address,1,2),
            (#"(?:type|enter|put) (?:in|into) "# + bar + #"[, :]? +(.+)"#,.address,1,2),
            (#"(?:in|into) "# + bar + suffix,.address,1,2),
            (namedField + suffix,.field,1,2),
            (#"(?:type|put|enter) (.+?) (?:in|into) "# + bar,.address,2,1),
            (#"(?:in|on) "# + owner + #",? (?:type|enter|put) (?:in )?(?:the )?search(?: box| bar| field)? (.+)"#,.field,1,2),
            (#"(?:in|on) "# + owner + #",? (?:type|enter|put) (.+?) (?:in|into) "# + field,.field,1,2),
            (#"(?:type|put|enter) (.+?) (?:in|into) "# + field,.field,0,1),
            (#"(?:type|put|enter) (.+?) (?:in|into) "# + namedField,.field,2,1),
            (prefix + field + suffix,.field,0,1),
            (#"(?:in|on) "# + owner + #",? search (?:for )?(.+)"#,.search,1,2),
            (#"search (?:on |in )?"# + owner + #" for (.+)"#,.search,1,2),
            (#"search (?:for )?(.+?) (?:on|in) "# + owner,.search,2,1),
            (#"search for (.+)"#,.search,0,1)
        ]
        for (pattern,mode,ownerIndex,queryIndex) in patterns {
            guard let re = try? NSRegularExpression(pattern:"(?i)^" + pattern + "$"),
                  let hit = re.firstMatch(in:text,range:NSRange(text.startIndex...,in:text)),
                  let span = Range(hit.range(at:queryIndex),in:text) else { continue }
            var query = String(text[span]).trimmingCharacters(in:.whitespaces)
            if mode == .field && query.lowercased().hasPrefix("in ") { query = String(query.dropFirst(3)) }
            guard safeQuery(query) else { return nil }
            var scope: String?
            if ownerIndex != 0, let range = Range(hit.range(at:ownerIndex),in:text) { scope = String(text[range]) }
            return Self(mode:mode,scope:scope,query:query)
        }
        return nil
    }

    static func safeQuery(_ query: String) -> Bool {
        guard VoiceCommand.usableText(query), query.count <= 88,
              query.first?.isLetter == true || query.first?.isNumber == true,
              query.allSatisfy({ $0.isLetter || $0.isNumber || " .-+#".contains($0) }),
              query.range(of:#"(?i)\b(?:then|instead|cancel|stop|submit|password|token|secret|paste|press enter|press return|and (?:click|open|close|press|send|type|delete))\b"#,options:.regularExpression) == nil
        else { return false }
        return true
    }

    func matches(site host:String) -> Bool {
        guard let scope else { return true }
        let name = scope.lowercased().replacingOccurrences(of:" ",with:"")
        let domain = host.lowercased().replacingOccurrences(of:#"^www\."#,with:"",options:.regularExpression)
        let parts = domain.split(separator:".")
        return name == domain || (parts.count == 2 && name == String(parts[0]))
    }
}

// Only requests about tab labels use the Accessibility path. Dictated text
// and general questions about how tabs work stay out of this path.
enum TabQuery: Equatable {
    case active, list, find(String)

    // Only unquoted language can express an intent, a window scope or a
    // constraint. The original string is still used to recover the title.
    static func instructionWords(_ input: String) -> String {
        VoiceEndpoint.words(input.replacingOccurrences(
            of: #"[\"“][^\"”]+[\"”]|‘[^’]+’|(?<!\w)'[^']+'(?!\w)"#,
            with: " literal ", options: .regularExpression))
    }

    // Exclude negated, conditional, instructional and action requests before
    // either interpreter can request an Accessibility read. A generated FIND
    // is evidence of intent only when the transcript also passes this gate.
    static func inspectionText(_ input: String) -> String? {
        guard VoiceCommand.usableText(input), !VoiceCommand.isDictation(input) else { return nil }
        let text = instructionWords(input)
        let words = Set(text.split(separator: " "))
        guard !words.isDisjoint(with: ["tab", "tabs", "other", "second", "alternate", "unselected", "inactive"]),
            words.isDisjoint(with: ["if", "unless", "never", "not", "don", "dont", "without",
            "imagine", "hypothetically", "instead", "then", "explain", "paste", "insert", "delete",
            "remove", "close", "click", "switch", "select", "launch", "start", "move", "avoid"]),
            !text.contains("under no circumstances"),
            text.range(of: #"^(?:(?:can|could|would) you )?(?:please )?(?:open|how (?:do|can|to|would|should)|is it possible|what if)\b"#,
                       options: .regularExpression) == nil else { return nil }
        return VoiceEndpoint.words(input)
    }

    static func parse(_ input: String) -> Self? {
        guard let text = inspectionText(input) else { return nil }
        guard text.split(separator:" ").contains(where:{ $0 == "tab" || $0 == "tabs" }) else { return nil }
        if text.range(of:#"^(?:what|which|show|read|name|identify)(?: is| s)? (?:my |the |this )?(?:active |current |selected |front |browser )?tab(?: is (?:open|active|selected)| am i (?:in|on))?$"#,options:.regularExpression) != nil {
            return .active
        }
        if text.range(of:#"^(?:show|list|read|what|which|how many) (?:me |are |my |the |open |all |browser )*tabs(?: are open| do i have| are there| can you see)?$"#,options:.regularExpression) != nil {
            return .list
        }
        // Treat the object of "called/named/titled" as a literal span. In a
        // state question the predicate is outside the title. Explicit quotes
        // keep titles ending in a state word intact.
        if let named = text.firstMatch(of:#/^(?:do i have|is there|is|can you (?:see|find)|find|locate|show me) (?:a |the |my )?tab (?:called|named|titled) (.{1,80})$/#),
           !text.split(separator:" ").contains("window") {
            let literal = String(named.1)
            if let quoted = input.firstMatch(of:#/["“‘']([^"”’']+)["”’']/#) {
                let title = VoiceEndpoint.words(String(quoted.1))
                guard !title.isEmpty, [title,title+" open",title+" active",title+" selected"].contains(literal)
                    else { return nil }
                return .find(title)
            }
            if text.hasPrefix("do i have ") || text.hasPrefix("is ") {
                let name = literal.replacingOccurrences(of:#" (?:open|active|selected)$"#,with:"",options:.regularExpression)
                return .find(name)
            }
            return .find(literal)
        }
        guard let match = text.firstMatch(of:#/^(?:where is|where s|find|locate|point to|show me|do you see|can you see|can you find|is there|which is|which one is) (?:a |an |my |the )?(.{1,80}?) tab(?: open| active| selected)?$/#) else { return nil }
        let name = String(match.1)
        // A relative reference needs the previously observed set. Looking
        // for a literal tab title containing “other” would discard it.
        guard Set(name.split(separator:" ")).isDisjoint(with: ["other", "another", "window", "second", "alternate"]) else { return nil }
        return ["active","current","selected","focused"].contains(name) ? .active : .find(name)
    }

    func resolve(_ titles: [String], selected: Int?) throws -> (String, [Int]) {
        guard !titles.isEmpty else { throw VoiceFailure("No accessible tabs in the front window.") }
        switch self {
        case .active:
            guard let selected, titles.indices.contains(selected) else { throw VoiceFailure("Couldn’t confirm the active tab.") }
            return ("Tab \(selected+1) · " + String(titles[selected].prefix(130)),[selected])
        case .list:
            let indices = Array(titles.indices.prefix(5))
            let labels = indices.map { String($0+1) + ($0 == selected ? " (active) " : " ") + String(titles[$0].prefix(44)) }
            let suffix = titles.count > indices.count ? " · and \(titles.count - indices.count) more" : ""
            return (labels.joined(separator:" · ") + suffix,indices)
        case .find(let query):
            // Speech often inserts spaces within product and model names.
            // Join complete adjacent tokens, never a substring of a token.
            // Preserve collisions across both spellings for clarification.
            let key = VoiceEndpoint.words(query).replacingOccurrences(of:" ",with:"")
            let found = titles.indices.filter { index in
                guard !key.isEmpty else { return false }
                let words = VoiceEndpoint.words(titles[index]).split(separator:" ")
                for start in words.indices where key.hasPrefix(words[start]) {
                    var rest = key[...]
                    for word in words[start...] {
                        guard rest.hasPrefix(word) else { break }
                        rest = rest.dropFirst(word.count)
                        if rest.isEmpty { return true }
                    }
                }
                return false
            }
            guard !found.isEmpty else { throw VoiceFailure("No visible tab title matches “\(query)”.") }
            if found.count == 1, let index = found.first {
                return ("Tab \(index+1)" + (index == selected ? " (active)" : "") + " · " + String(titles[index].prefix(120)),found)
            }
            let positions = found.prefix(8).map { String($0+1) + ($0 == selected ? " (active)" : "") }
            return ("\(found.count) matching tabs · " + positions.joined(separator:", "),Array(found.prefix(8)))
        }
    }
}
