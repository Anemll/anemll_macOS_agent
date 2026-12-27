import Foundation

/// Synthetic labels only. Exercise the real native index and local chooser
/// without touching a microphone, window, browser, or the remote advisor.
@main @MainActor
struct ToolbarDescriptionChecks {
    static func main() async throws {
        guard CommandLine.arguments.count == 2,
              let bundle = Bundle(url:URL(fileURLWithPath:CommandLine.arguments[1])),
              let runtime = SpeechWorker.Runtime.nativeIndex(bundle) else {
            throw VoiceFailure("Supply the host bundle with its native index.")
        }
        let labels = SpeechWorker(runtime)
        let model = GemmaClassifier(executable:bundle.bundleURL.appendingPathComponent("Contents/Helpers/AgentGemma"))
        let key = UUID().uuidString
        let pref = UserDefaults(suiteName:key)!
        let voice = VoiceControl(model:model,whisper:nil,speechWorker:nil,labelWorker:labels,preferences:pref,currentEditor:{ nil }) { _,_ in
            preconditionFailure("Suggestions cannot act.")
        }
        defer { voice.shutdown(); pref.removePersistentDomain(forName:key) }
        labels.warm()
        for _ in 0..<500 where !labels.isReady { try await Task.sleep(for:.milliseconds(50)) }
        guard labels.isReady else { throw VoiceFailure("AgentLabels failed to load.") }
        let items = ["Home","Search and explore","Notifications","Direct Messages","Calls","Settings","New Post","Help"].sorted()
        let examples:[(String,String?)] = [
            ("looking glass","Search and explore"),("magnifying glass","Search and explore"),
            ("bell","Notifications"),("chat balloon","Direct Messages"),("phone","Calls"),
            ("purple banana",nil),("don't click the bell",nil)
        ]
        var misses = 0
        for (label,expected) in examples {
            let pick = try await voice.pageSuggestion(label,names:items)
            print(label,"→",pick ?? "abstain")
            if pick != expected { misses += 1 }
        }
        if misses != 0 { throw VoiceFailure("\(misses) failed toolbar description checks.") }
    }
}
