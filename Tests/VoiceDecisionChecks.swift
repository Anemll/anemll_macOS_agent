// Compile with -D COMMAND_PANEL_TESTS and Voice*.swift. Pass the native
// AgentGemma path and --cc-trace. No desktop, audio, or network access.
import Foundation

@main @MainActor
struct VoiceDecisionChecks {
    struct Index: LabelIndexing {
        var isReady: Bool { true }
        func warm() {}
        func unload() {}
        func prepare(_ names: [String]) async throws {}
        func match(_ query:String,labels:[String],clip:SpeechClip?) async throws -> SpeechReading {
            SpeechReading(id:"test",gemma:"",scores:[0.92,0.8,0.71])
        }
    }

    static func main() async throws {
        let suite = "decision-test-" + UUID().uuidString
        let prefs = UserDefaults(suiteName:suite)!
        let model = GemmaClassifier(executable:URL(fileURLWithPath:CommandLine.arguments[1]))
        var shadow = JeffShadow()
        shadow.rank = { _,_,_,items in
            precondition(items.count == 3)
            return JeffChooser.Choice(index:1,confidence:0.999,modelMilliseconds:70)
        }
        let voice = VoiceControl(model:model,jeff:shadow,whisper:nil,labelWorker:Index(),
                                 preferences:prefs,currentEditor:{ nil }) { _,_ in
            preconditionFailure("No action is authorized by a diagnostic pick")
        }
        defer {
            voice.shutdown()
            prefs.removePersistentDomain(forName:suite)
            if CCTrace.folder.lastPathComponent.hasPrefix("CC-test-") {
                try? FileManager.default.removeItem(at:CCTrace.folder)
            }
        }
        voice.screenLabels = {
            var labels = ScreenLabels(["Drafts","Sent","Inbox"])
            labels.roles = ["Drafts":"AXRow","Sent":"AXRow","Inbox":"AXRow"]
            return labels
        }
        voice.qwen.snapshot = { _ in
            var scene = QwenScene()
            scene.add(.control,["Inbox","Drafts","Sent","password test-should-be-hidden"],limit:4)
            return scene
        }
        voice.qwen.testTransport = { _ in
            Thread.sleep(forTimeInterval:1)
            return Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"2"}}]}"#.utf8)
        }
        voice.logTranscripts = true
        voice.setQwenTest(true)
        voice.typeCommand()
        voice.edit("Find Drafts")
        voice.submit()
        func read() -> String { (try? String(contentsOf:CCTrace.file,encoding:.utf8)) ?? "" }
        for _ in 0..<1000 {
            if read().contains(" chooser ") && voice.phase == .idle { break }
            try await Task.sleep(for:.milliseconds(20))
        }
        let log = read()
        let events = ["panel.command","local.options","qwen.options","jeff.reply","gemma.shortlist",
                      "qwen.reply","chooser","agent.reply","turn.complete"]
        let lines = log.split(separator:"\n")
        let keys = events.map { event -> String in
            guard let line = lines.first(where:{ $0.contains(" " + event + " turn=") }) else {
                preconditionFailure("Missing event " + event + " in " + log)
            }
            print(line)
            return String(line.split(separator:" ")[2])
        }
        precondition(Set(keys).count == 1)
        precondition(!log.contains("test-should-be-hidden") && !log.contains("launch.complete"))
        precondition(log.contains("jeff=2") && log.contains("gemma=1") && log.contains("qwen=1"))
        precondition(voice.status.contains("Drafts") && !voice.status.contains("Sent"))
        voice.cancel()
        voice.logTranscripts = false
        voice.qwen.testTransport = { _ in
            Data(#"{"choices":[{"finish_reason":"length","message":{"content":"private raw payload"}}]}"#.utf8)
        }
        voice.edit("Find Inbox")
        voice.submit()
        for _ in 0..<200 where voice.phase != .idle { try await Task.sleep(for:.milliseconds(20)) }
        try await Task.sleep(for:.milliseconds(120))
        let extra = String(read().dropFirst(log.count))
        precondition(extra.contains("qwen.incomplete") && extra.contains("token_limit=1"))
        precondition(!extra.contains("private raw payload") && !extra.contains("Inbox") && !extra.contains(".options"))
        print("One turn ID, separate option spaces, shadow isolation, truncated reply and private trace passed")
    }
}
