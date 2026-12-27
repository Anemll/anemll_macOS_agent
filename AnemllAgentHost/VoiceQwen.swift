import Foundation

/// Only completed commands and bounded names cross this boundary. A Pi
/// operation, including a partial dictation, is entirely local.
enum QwenPrivacy {
    private static func safe(_ text: String) -> Bool {
        guard VoiceCommand.usableText(text), text.utf8.count <= 512,
              !text.contains("@"), !text.contains("/"), !text.contains("\\"),
              !text.unicodeScalars.contains(where:{ $0.properties.generalCategory == .format }),
              text.range(of:#"(?i)(?:\b(?:cc-|pass(?:word|code|phrase)|secret|credential|token|bearer|api[ _-]?key|private key|access key|otp|verification code|security code|pin\b)|[a-z0-9_-]{24,}|\b[a-f0-9]{8}-[a-f0-9]{4}-|\d{5,}|[a-z0-9]+[=:][a-z0-9_-]{6,})"#,
                         options:.regularExpression) == nil else { return false }
        return true
    }

    static func allows(_ command: String) -> Bool {
        guard safe(command), !VoiceCommand.isMute(command), !VoiceCommand.isDictation(command) else { return false }
        let words = Set(VoiceEndpoint.words(command).split(separator:" "))
        return !words.isEmpty && words.isDisjoint(with:["paste","type","insert","dictate","copy","clipboard","draft","put"])
    }

    // Keep long, ordinary tab topics useful without forwarding a path or
    // weakening the checks for URLs, drafts, credentials or private fields.
    static func tabTopic(_ title: String) -> String? {
        if let short = name(title) { return short }
        guard title.utf8.count <= 512 else { return nil }
        // Discard an entire trailing owner/repository component. Never split
        // a URL or filesystem path into a potentially identifying basename.
        let cleaned = title.replacingOccurrences(of:#" · [\p{L}\p{N}_.-]+/[\p{L}\p{N}_.-]+$"#,with:"",options:.regularExpression)
        guard safe(cleaned) else { return nil }
        let topic = cleaned.components(separatedBy:" · ").first ?? ""
        if let short = name(topic) { return short }
        guard topic.count > 64, let end = topic.prefix(63).lastIndex(of:" ") else { return nil }
        return name(String(topic[..<end]) + "…")
    }

    static func name(_ source: String) -> String? {
        guard source.utf8.count < 256 else { return nil }
        let name = source.trimmingCharacters(in:.whitespacesAndNewlines)
            .replacingOccurrences(of:" / ",with:" · ")
        guard safe(name), name.utf8.count <= 160, SpeechScene.eligible(name) else { return nil }
        return name
    }

    /// Strict privacy gate before capturing any exposed window pixels for Vision.
    /// Blocks secure text entry (password fields), password managers, auth dialogs,
    /// and private/banking/checkout windows.
    static func allowsVisualCapture(app: String, window: String, secureInput: Bool) -> Bool {
        guard !secureInput else { return false }
        let normApp = app.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let blockedApps: Set<String> = [
            "1password", "1password 7", "passwords", "keychain access",
            "bitwarden", "keepassxc", "lastpass", "dashlane", "proton pass",
            "securityagent", "coreservicesuiagent", "authy", "authenticator", "wallet"
        ]
        if blockedApps.contains(normApp) || blockedApps.contains(where: { normApp.contains($0) }) {
            return false
        }
        let normWin = window.lowercased()
        let blockedWindowHints = [
            "password", "passkey", "private browsing", "incognito",
            "keychain", "recovery key", "credit card", "checkout",
            "payment", "two-factor", "2fa", "verification code", "one-time"
        ]
        if blockedWindowHints.contains(where: { normWin.contains($0) }) {
            return false
        }
        return true
    }
}

struct QwenScene {
    typealias Candidate = QwenAdvisor.Candidate
    var names: [Candidate] = []
    var tabSummary: QwenAdvisor.TabSummary?

    mutating func addTabs(_ titles: [String], selected: Int?, command: String) {
        let topics = titles.map(QwenPrivacy.tabTopic)
        let active = selected.flatMap { topics.indices.contains($0) ? topics[$0] : nil }
        let valid = topics.compactMap { $0 }
        // A shortened topic must identify exactly one tab to be a candidate.
        let counts = Dictionary(grouping:valid,by:{ $0.lowercased() })
        let unique = valid.filter { counts[$0.lowercased()]?.count == 1 }
        let first = active.flatMap { unique.contains($0) ? $0 : nil }
        let remaining = unique.filter { $0 != first }
        let ordered = [first].compactMap { $0 } + Self.shortlist(remaining,for:command,limit:first == nil ? 6 : 5)
        add(.tab,ordered,limit:6)
        let included = names.filter { $0.kind == .tab }
        let activeName = included.first { $0.name == first }?.name
        tabSummary = .init(total:titles.count,omitted:titles.count-included.count,selected:activeName)
    }
    var revision: UUID?
    var current: @MainActor (Candidate?) async -> Bool = { _ in true }

    // A short, local filter only when a source overflows its allowance.
    // Reuse source order for ties so an unchanged scene stays cacheable.
    static func shortlist(_ source: [String], for command: String, limit: Int) -> [String] {
        let valid = source.compactMap(QwenPrivacy.name)
        guard valid.count > limit else { return valid }
        let words: [Substring] = VoiceEndpoint.words(command).split(separator:" ").filter { $0.count >= 3 }
        func score(_ name: String) -> Int {
            var best = 0
            for term in VoiceEndpoint.words(name).split(separator:" ") where term.count >= 3 {
                for word in words {
                    if word == term { return 100 }
                    let prefix = zip(term,word).prefix(while:{ $0.0 == $0.1 }).count
                    if prefix >= 2 { best = max(best,prefix) }
                }
            }
            return best
        }
        let ranked = valid.enumerated().map { (index:$0.offset,score:score($0.element)) }
        let indices = ranked.sorted { $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score }
            .prefix(limit).map(\.index).sorted()
        return indices.map { valid[$0] }
    }

    // Prefer a few names from each source. Keep stable order for exact
    // prefix reuse. Include an explicitly named app even if it is not open.
    mutating func add(_ kind: Candidate.Kind, _ source: [String], limit: Int) {
        var count = 0
        for raw in source {
            guard count < limit, names.count < QwenAdvisor.limit else { break }
            guard let name = QwenPrivacy.name(raw),
                  !names.contains(where:{ $0.kind == kind && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { continue }
            names.append(Candidate(kind:kind,name:name))
            count += 1
        }
    }
}

@MainActor
final class QwenSession {
    var snapshot: (@MainActor (String) async -> QwenScene)?
    #if COMMAND_PANEL_TESTS
    var testTransport: QwenAdvisor.Transport?
    #endif
    private var advisor = QwenAdvisor()
    private var forget: Task<Void,Never>?
    private var epoch = UUID()

    func reset() {
        epoch = UUID()
        forget?.cancel()
        forget = nil
        advisor.reset()
    }

    struct Result {
        let label: String
        var suggestion: String?
        var suggestionKind: QwenAdvisor.Candidate.Kind?
        var answer: String?
        var abstained = false
        var availability: QwenAdvisor.Availability? = .online
        // A slow local lookup can outlive a fast remote reply. Recheck the
        // original observation before promoting such a reply to the bubble.
        var stillCurrent: (@MainActor () async -> Bool)?
    }

    func ask(_ text: String, question: Bool, hints: Bool, server: QwenAdvisor.Server,
             logNames: @MainActor () -> Bool = { false }) async throws -> Result {
        guard QwenPrivacy.allows(text) else {
            reset()
            return Result(label:"Local only · private or long input",availability:nil)
        }
        let start = ContinuousClock.now
        let turn = UUID()
        epoch = turn
        let scene = hints ? await snapshot?(text) ?? QwenScene() : QwenScene()
        try Task.checkCancellation()
        guard epoch == turn else { throw CancellationError() }
        let client = advisor, names = scene.names, revision = scene.revision
        let traceID = CCTrace.turn
        let tabSummary = scene.tabSummary
        CCTrace.event("qwen.context",["items":names.count,"question":question ? 1:0,
            "tabs_total":tabSummary?.total ?? -1,"tabs_omitted":tabSummary?.omitted ?? -1])
        if let traceID, logNames() {
            let labels = names.enumerated().map { index,item in
                "\(index+1) \(item.kind.rawValue) · \(QwenPrivacy.name(item.name) ?? "[filtered]")"
            }
            CCTrace.transcript("qwen.options",turn:traceID,text:labels.joined(separator:" | "))
        }
        let connection = QwenAdvisor.Connection()
        let send: QwenAdvisor.Transport = { try connection.send($0,live:true,server:server) }
        #if COMMAND_PANEL_TESTS
        let transport = testTransport ?? send
        #else
        let transport = send
        #endif
        let task = Task.detached(priority:.userInitiated) {
            var next = client
            let choice = try next.request(text,approved:names,revision:revision,question:question,server:server,
                                          useShortPrompt:server == .m5,tabSummary:tabSummary,diagnostic:{ event,fields in
                                              CCTrace.event(event,fields,turn:traceID)
                                          },transport:transport)
            return (next,choice)
        }
        func elapsed() -> String {
            let time = start.duration(to:.now).components
            return "\(time.seconds * 1000 + time.attoseconds / 1_000_000_000_000_000) ms"
        }
        do {
            let (next,choice) = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
                connection.stop()
            }
            try Task.checkCancellation()
            guard epoch == turn else { throw CancellationError() }
            let match: QwenAdvisor.Candidate?
            if case .match(let picked) = choice { match = picked } else { match = nil }
            let valid = await scene.current(match)
            try Task.checkCancellation()
            guard epoch == turn else { throw CancellationError() }
            guard valid else {
                reset()
                CCTrace.event("qwen.stale",["server":server.number])
                return Result(label:"Window changed · ignored · " + elapsed())
            }
            advisor = next
            forget?.cancel()
            forget = Task { [weak self] in
                do { try await Task.sleep(for:.seconds(30)) } catch { return }
                self?.advisor.reset()
            }
            let timing = elapsed() + ((next.cachedTokens ?? 0) > 0 ? " · cached" : "")
            switch choice {
            case .match(let target):
                CCTrace.event("qwen.reply",["pick":names.firstIndex(of:target).map { $0+1 } ?? -1])
                return Result(label:target.name + " · " + timing, suggestion:target.name, suggestionKind:target.kind,
                              stillCurrent:{ await scene.current(target) })
            case .answer(let sentence):
                CCTrace.event("qwen.answer",["chars":sentence.count])
                if let traceID,logNames(),QwenPrivacy.allows(sentence) {
                    CCTrace.transcript("qwen.answer_text",turn:traceID,text:sentence)
                }
                return Result(label:"Answer · " + timing,answer:sentence)
            case .none:
                CCTrace.event("qwen.abstained")
                return Result(label:"No match · " + timing,abstained:true)
            }
        } catch {
            try Task.checkCancellation()
            guard epoch == turn else { throw CancellationError() }
            reset()
            let reason: String
            let availability: QwenAdvisor.Availability?
            switch error {
            case QwenAdvisor.Failure.timeout: reason = "Timeout"; availability = .timeout
            case QwenAdvisor.Failure.disconnected: reason = "Offline"; availability = .offline
            default:
                reason = "No valid reply"
                availability = nil
                CCTrace.event("qwen.invalid",["server":server.number])
            }
            return Result(label:reason + " · local only · " + elapsed(),availability:availability)
        }
    }
}
