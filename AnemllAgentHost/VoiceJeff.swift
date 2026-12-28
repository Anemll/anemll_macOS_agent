import Foundation
import OSLog

/// Experimental client for a local System 1 (Jeff) decision server.
/// It ranks a caller-approved shortlist. It cannot see the desktop or act.
struct JeffChooser {
    struct Candidate: Equatable {
        let name: String
        let kind: String
    }
    /// The native model may trim a suffix before scoring. Only the prefix below was
    /// actually shown. A missing distribution (legacy client) cannot score a runner-up.
    struct Scores: Equatable, Sendable {
        let candidates: [Double]
        let none: Double

        init(_ probabilities: [Double], count: Int) throws {
            guard (1...JeffChooser.limit).contains(count), probabilities.count == count + 1,
                  probabilities.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
                  abs(probabilities.reduce(0, +) - 1) < 0.001 else { throw Failure.malformedReply }
            candidates = Array(probabilities.prefix(count))
            none = probabilities[count]
        }
    }
    struct Choice: Equatable, Sendable {
        let index: Int?            // nil: Jeff chose "none" or was not confident
        let confidence: Double     // top probability, 0...1
        let modelMilliseconds: Double
        var scores: Scores? = nil
    }
    enum Failure: Error { case invalidInput, offline, malformedReply }

    static let limit = 10          // ten candidates keep the prompt in one 256-token call
    enum Profile: Int, Sendable {
        case seed = 1, v2 = 2, v3 = 3, v4 = 4
        static let selected: Self = {
            if CommandLine.arguments.contains("--jeff-seed") { return .seed }
            if CommandLine.arguments.contains("--jeff-v2") || CommandLine.arguments.contains("--jeff-http") { return .v2 }
            if CommandLine.arguments.contains("--jeff-v3") { return .v3 }
            if CommandLine.arguments.contains("--jeff-v4") { return .v4 }
            #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
            if #available(macOS 27, *), let paths = InProcessJeff.resolvePaths() {
                return paths.adapterVersion >= 4 ? .v4 : .v3
            }
            #endif
            return .v2
        }()
        var port: Int {
            switch self {
            case .seed: return 8796
            case .v2: return 8797
            case .v3, .v4: return 0
            }
        }
        var isNative: Bool { self == .v3 || self == .v4 }
        var endpoint: URL { URL(string:"http://127.0.0.1:\(port)/v1/systemone")! }
    }
    var profile: Profile = .selected
    var adapter: String?
    var threshold = 0.7
    var timeout: TimeInterval = 0.5

    /// The request body. Field order matters: `request` is last so the
    /// server's live-last layout can reuse the window and options as a prefix.
    static func body(_ request: String, app: String, window: String, shown: [Candidate],
                     adapter: String?, profile: Profile = .selected) throws -> Data {
        guard (1...limit).contains(shown.count), (1...512).contains(request.utf8.count),
              shown.allSatisfy({ (1...160).contains($0.name.utf8.count) }) else { throw Failure.invalidInput }
        func text(_ value: String) -> String {
            String(decoding:try! JSONSerialization.data(withJSONObject:value,options:[.fragmentsAllowed]),as:UTF8.self)
        }
        // Built by hand: JSONSerialization does not keep key order.
        var options = shown.enumerated().map { "\(text("c\($0.offset + 1)")):\(text($0.element.name + " (" + $0.element.kind + ")"))" }
        options.append("\"none\":\"No listed control fits, or the user asked not to act\"")
        // Match each adapter's training layout. The v2 rows have only a
        // window and a request. A missing title may use the approved app name.
        let context = profile == .seed ? "\"app\":\(text(app))," : ""
        let title = profile == .v2 && window.isEmpty ? app : window
        var json = "{\"state\":{\(context)\"window\":\(text(title)),\"request\":\(text(request))},"
        json += "\"questions\":{\"target\":{\"type\":\"choice\",\"instructions\":\"Which control does the user mean?\","
        json += "\"criteria\":{\(options.joined(separator:","))}}}"
        if let adapter { json += ",\"adapter\":\(text(adapter))" }
        json += "}"
        return Data(json.utf8)
    }

    static func decode(_ reply: Data, count: Int, threshold: Double) throws -> Choice {
        struct Reply: Decodable {
            struct Answer: Decodable { let choice: String; let probabilities: [String:Double] }
            struct Timings: Decodable { let total_ms: Double }
            let answers: [String:Answer]
            let timings: Timings
        }
        guard let reply = try? JSONDecoder().decode(Reply.self,from:reply), let answer = reply.answers["target"],
              let top = answer.probabilities[answer.choice], top.isFinite, (0...1.001).contains(top),
              (0...60000).contains(reply.timings.total_ms)
        else { throw Failure.malformedReply }
        if answer.choice == "none" {
            return Choice(index:nil,confidence:top,modelMilliseconds:reply.timings.total_ms)
        }
        guard answer.choice.hasPrefix("c"), let number = Int(answer.choice.dropFirst()),
              answer.choice == "c\(number)", (1...count).contains(number) else { throw Failure.malformedReply }
        return Choice(index:top < threshold ? nil : number - 1,confidence:top,modelMilliseconds:reply.timings.total_ms)
    }

    /// Loopback only. Nothing here can reach another machine.
    func choose(_ request: String, app: String, window: String, shown: [Candidate]) async throws -> Choice {
        var call = URLRequest(url:profile.endpoint)
        call.httpMethod = "POST"
        call.timeoutInterval = timeout
        call.setValue("application/json",forHTTPHeaderField:"Content-Type")
        call.httpBody = try Self.body(request,app:app,window:window,shown:shown,adapter:adapter,profile:profile)
        let data: Data
        do {
            let config = URLSessionConfiguration.ephemeral
            config.connectionProxyDictionary = [:]
            config.httpShouldSetCookies = false
            config.urlCache = nil
            config.timeoutIntervalForResource = timeout
            let session = URLSession(configuration:config,delegate:NoRedirect(),delegateQueue:nil)
            defer { session.invalidateAndCancel() }
            let (bytes,response) = try await session.bytes(for:call)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.offline }
            var frame = Data()
            for try await byte in bytes {
                guard frame.count < 16384 else { throw Failure.malformedReply }
                frame.append(byte)
            }
            data = frame
        } catch let error as Failure { throw error } catch { throw Failure.offline }
        return try Self.decode(data,count:shown.count,threshold:threshold)
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Diagnostic sink & direct in-process Apple Neural Engine Jeff client.
/// Inputs live for one comparison. The only output is a numeric observation.
struct JeffShadow: Sendable {
    static func kind(_ role: String?) -> String {
        switch role {
        case "AXButton", "AXRadioButton", "AXMenuButton", "AXDisclosureTriangle": return "button"
        case "AXTab": return "tab"
        case "AXCheckBox", "AXSwitch": return "checkbox"
        case "AXPopUpButton", "AXMenu": return "menu"
        case "AXMenuItem": return "menu item"
        case "AXComboBox", "AXTextField": return "field"
        case "AXRow": return "row"
        case "AXLink": return "link"
        case "AXSlider": return "slider"
        case "AXApplication": return "app"
        case "AXWindow": return "window"
        default: return "control"
        }
    }
    typealias Pick = JeffChooser.Choice
    typealias Candidate = JeffChooser.Candidate
    typealias Rank = @Sendable (String,String,String,[Candidate]) async throws -> Pick
    struct Measurement: Sendable {
        let turn: UInt64
        let count: Int
        let jeff: Int
        let confidence: Double
        let milliseconds: Double
        let gemma: Int
        let qwen: Int
    }
    static let enabled = CommandLine.arguments.contains("--jeff-shadow")
    static let profile = JeffChooser.Profile.selected
    init() {
        #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
        if #available(macOS 27, *),
           (Self.enabled || VoiceModelPaths.isBalancedJeffV4Installed()) && Self.profile.isNative {
            Task.detached(priority: .utility) {
                await InProcessJeff.shared.warm()
            }
        }
        #endif
    }
    var feedback = CommandLine.arguments.contains("--suggestion-feedback")
    private static let logger = Logger(subsystem:"com.anemll.AnemllAgentHost",category:"JeffShadow")
    var rank: Rank = { request,app,window,items in
        #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
        if #available(macOS 27, *), profile.isNative {
            let title = window.isEmpty ? app : window
            let options = items.map { "\($0.name) (\($0.kind))" }
            let envLine = profile == .v4 ? "readable" : nil
            return try await InProcessJeff.shared.choose(request, window: title, env: envLine, options: options, threshold: 0)
        }
        #endif
        let local = JeffChooser(profile:profile,adapter:"macos",threshold:0)
        return try await local.choose(request,app:app,window:window,shown:items)
    }
    var record: @Sendable (Measurement) -> Void = { row in
        CCTrace.event("chooser",["measurement":Int(truncatingIfNeeded:row.turn),"items":row.count,"jeff":row.jeff,
            "jeff_version":profile.rawValue,"jeff_port":profile.port,
            "jeff_pct":row.jeff < 0 ? -1 : Int((row.confidence*100).rounded()),"jeff_ms":Int(row.milliseconds.rounded()),
            "gemma":row.gemma,"qwen":row.qwen])
        logger.info("turn=\(row.turn,privacy:.public) n=\(row.count,privacy:.public) jeff=\(row.jeff,privacy:.public) confidence=\(row.confidence,privacy:.public) ms=\(row.milliseconds,privacy:.public) gemma=\(row.gemma,privacy:.public) qwen=\(row.qwen,privacy:.public)")
    }
    var reportUse: @Sendable (UInt64,Bool) -> Void = { id, used in
        CCTrace.event("reported_use",["measurement":Int(truncatingIfNeeded:id),"used":used ? 1:0])
        logger.info("turn=\(id,privacy:.public) used=\(used ? 1 : 0,privacy:.public)")
    }
    var reportIntent: @Sendable (UInt64,Bool) -> Void = { id, confirmed in
        CCTrace.event("reported_intent",["measurement":Int(truncatingIfNeeded:id),"confirmed":confirmed ? 1:0])
        logger.info("turn=\(id,privacy:.public) meant=\(confirmed ? 1 : 0,privacy:.public)")
    }

    // Start before Gemma. The foreground code supplies its result and returns
    // immediately. The observer never asks Qwen for an additional opinion.
    func start(_ request: String, app: String, window: String, items: [Candidate]) -> Task<Pick?,Never> {
        Task.detached(priority:.utility) { [turn = CCTrace.turn] in
            guard !Task.isCancelled else { return nil }
            do {
                let result = try await rank(request,app,window,items)
                guard !Task.isCancelled else { return nil }
                CCTrace.event("jeff.reply",["version":Self.profile.rawValue,"pick":result.index.map { $0+1 } ?? 0,
                    "confidence_pct":Int((result.confidence*100).rounded()),"ms":Int(result.modelMilliseconds.rounded())],turn:turn)
                return result
            }
            catch {
                if !Task.isCancelled {
                    CCTrace.event("jeff.unavailable",["version":Self.profile.rawValue,"port":Self.profile.port],turn:turn)
                }
                return nil
            }
        }
    }

    func finish(_ work: Task<Pick?,Never>, turn: UInt64, count: Int, gemma: Int?,
                existingOpinion: (@MainActor () async -> Int)?) {
        Task { @MainActor in
            let choice = await work.value
            guard !work.isCancelled else { return }
            let other = await existingOpinion?()
            // Indices are one-based. Zero is abstention, -1 unavailable,
            // -2 a Qwen suggestion outside the evaluated shortlist.
            let index = choice.map { $0.index.map { $0+1 } ?? 0 } ?? -1
            record(Measurement(turn:turn,count:count,jeff:index,confidence:choice?.confidence ?? -1,
                milliseconds:choice?.modelMilliseconds ?? -1,gemma:gemma.map { $0+1 } ?? 0,
                qwen:other ?? -1))
        }
    }
}

/// The normal timeline is content-free. Full text requires an explicit local
/// opt-in, separate from --cc-trace. Never forward text to unified logging.
enum CCTrace {
    @TaskLocal static var turn: UUID?
    #if COMMAND_PANEL_TESTS
    static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CC-test-" + UUID().uuidString)
    #else
    static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/AnemllAgentHost",isDirectory:true)
    #endif
    static let file = folder.appendingPathComponent("CC.log")
    static let enabled = CommandLine.arguments.contains("--cc-trace") ||
        CommandLine.arguments.contains("--cc-transcripts") ||
        (Bundle.main.bundleIdentifier == "com.anemll.AnemllAgentHost" && _isDebugAssertConfiguration())
    private static let queue = DispatchQueue(label:"com.anemll.command.trace",qos:.utility)
    static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let d = start.duration(to:.now).components
        return Int(d.seconds*1000 + d.attoseconds/1_000_000_000_000_000)
    }

    static func event(_ name: StaticString, _ fields: [String:Int] = [:], turn:UUID? = CCTrace.turn) {
        guard enabled else { return }
        let prefix = turn.map { "turn=\($0.uuidString.prefix(8)) " } ?? ""
        append(name,prefix + fields.keys.sorted().map { "\($0)=\(fields[$0]!)" }.joined(separator:" "))
    }

    static func transcript(_ name: StaticString, turn: UUID, text: String) {
        // One line even for dictated newlines, quotes and terminal escapes.
        guard let data = try? JSONEncoder().encode(text) else { return }
        append(name,"turn=\(turn.uuidString.prefix(8)) text=" + String(decoding:data,as:UTF8.self))
    }

    private static func append(_ name: StaticString, _ detail: String) {
        let stamp = Date()
        queue.async {
            let fm = FileManager.default
            do {
                try fm.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                if let size = try? fm.attributesOfItem(atPath:file.path)[.size] as? Int, size >= 1_048_576 {
                    let backup = folder.appendingPathComponent("CC.log.1")
                    _ = rename(file.path,backup.path)
                }
                let fd = open(file.path,O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK,0o600)
                guard fd >= 0 else { return }
                let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
                defer { try? handle.close() }
                var info = stat()
                guard fstat(fd,&info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                      info.st_uid == geteuid(), info.st_nlink == 1, fchmod(fd,0o600) == 0 else { return }
                let date = stamp.formatted(.iso8601.timeZone(separator:.omitted).time(includingFractionalSeconds:true))
                try handle.write(contentsOf:Data("\(date) \(name) \(detail)\n".utf8))
            } catch { /* Logging cannot block or change an action. */ }
        }
    }
}
