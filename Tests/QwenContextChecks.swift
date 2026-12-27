import AppKit

/// Real panel context and inference, no execute, mic or UI. Explicit opt-in
/// required. Do not log the labels or any content from the foreground window.
@main
struct QwenContextChecks {
    @MainActor static func main() async throws {
        let server: QwenAdvisor.Server
        switch Array(CommandLine.arguments.dropFirst()) {
        case ["--local-only"]: server = .m5
        case ["--send-approved-names"]: server = .m6
        default:
            print("Use --local-only for M5, or --send-approved-names to send eligible names to M6.")
            exit(2)
        }
        let voice = VoiceControl(speechWorker:nil,currentEditor:{ nil }) { _,_ in
            preconditionFailure("This probe has no action dispatcher")
        }
        let controller = PanelTabController(voice:voice,model:GemmaClassifier())
        defer { voice.shutdown(); controller.invalidate() }
        guard let snapshot = voice.qwen.snapshot else { exit(1) }
        var seen = 0
        var included = false
        voice.qwen.snapshot = { text in
            let scene = await snapshot(text)
            seen = scene.names.count
            included = scene.names.contains { $0.name.lowercased() == (text.contains("Safari") ? "safari" : "mactop") }
            return scene
        }
        for command in ["Open Safari", "Launch Safari", "Find the Matoian system monitor"] {
            let reply = try await voice.qwen.ask(command,question:false,hints:true,server:server)
            let timing = reply.label.split(separator:"·").suffix(2).filter { $0.hasSuffix(" ms ") || $0.hasSuffix(" ms") || $0 == " cached" }
            print(server.rawValue,"candidates", seen,"included",included,"chosen",reply.suggestion != nil,
                  "invalid",reply.label.hasPrefix("No valid"),"expected match",reply.suggestion?.lowercased() == (command.contains("Safari") ? "safari" : "mactop"),
                  "timeout",reply.label.hasPrefix("Timeout"),"stale",reply.label.hasPrefix("Window changed"),timing.joined())
            fflush(stdout)
        }
    }
}
