import Foundation

/// Production native helper and action handler. Fixed screen, no microphone,
/// no Qwen connection, no input or Accessibility permissions required.
@main
struct NativePanelIndexChecks {
    @MainActor static func main() async {
        do { try await run() }
        catch { print("Native panel checks failed",error); exit(1) }
    }

    @MainActor static func run() async throws {
        guard let bundle = Bundle(url:URL(fileURLWithPath:CommandLine.arguments[1])),
              let runtime = SpeechWorker.Runtime.nativeIndex(bundle) else {
            throw VoiceFailure("Missing native index data or helper")
        }
        precondition(bundle.url(forResource:"speech",withExtension:"py") == nil)
        let model = GemmaClassifier(executable:bundle.bundleURL.appendingPathComponent("Contents/Helpers/AgentGemma"))
        let index = SpeechWorker(runtime)
        let suite = "index-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        let voice = VoiceControl(model:model,speechWorker:nil,labelWorker:index,preferences:defaults,currentEditor:{ nil }) { _,_ in
            preconditionFailure("A local match cannot start an action.")
        }
        defer { voice.shutdown(); defaults.removePersistentDomain(forName:suite) }
        let names = ["Zoom In","Zoom Out","Settings","Find…","Search","Save","Save As…","Undo","Redo",
                     "Back","Forward","Reload This Page","Next Track","Compose New Message","Reply","Reply All"]
        var fresh = true, reads = 0, validations = 0
        var visible = false
        voice.showPanel = { visible = true }
        voice.closePanel = { visible = false }
        voice.screenLabels = {
            reads += 1
            return ScreenLabels(names) { validations += 1; return fresh }
        }
        guard voice.hasNativeIndex && voice.useNativeIndex && !voice.useGemmaSpeech && !voice.qwenTest else {
            throw VoiceFailure("Unexpected default runtime")
        }
        let started = ContinuousClock.now
        voice.typeCommand()
        for _ in 0..<1200 where !index.isReady { try await Task.sleep(for:.milliseconds(50)) }
        guard index.isReady else { throw VoiceFailure("Worker did not load") }
        print("Native helper ready",started.duration(to:.now))
        // Wait for the scheduled preload to finish a full window of labels.
        try await Task.sleep(for:.milliseconds(1500))
        guard reads == 1 else { throw VoiceFailure("Incorrect number of speculative reads") }
        print("Index primed for",names.count,"labels")
        let t = ContinuousClock.now
        let controls = await voice.relevantControls(names,for:"Refresh",limit:6)
        precondition(controls.contains("Reload This Page") && controls.count == 6)
        print("Native shortlist included underlying control",t.duration(to:.now))
        let removed = await voice.relevantControls(names.filter { $0 != "Reload This Page" },for:"Refresh",limit:6)
        precondition(!removed.contains("Reload This Page"))
        @MainActor func submit(_ text: String, expecting: String, ok: Bool) async throws {
            let t = ContinuousClock.now
            voice.edit(text)
            voice.submit()
            for _ in 0..<1200 where voice.phase != .idle { try await Task.sleep(for:.milliseconds(25)) }
            print(text,"→",voice.status,t.duration(to:.now))
            guard voice.phase == .idle, (voice.outcome == .success) == ok, voice.status.contains(expecting) else {
                throw VoiceFailure("No verified result for \(text)")
            }
        }
        try await submit("Make it bigger", expecting:"Zoom In",ok:true)
        try await submit("Turn the text size down", expecting:"Zoom Out",ok:true)
        try await submit("Refresh", expecting:"Reload This Page",ok:true)
        fresh = false
        try await submit("Refresh",expecting:"window changed",ok:false)
        let before = reads
        try await submit("Don't delete it",expecting:"No matching action",ok:false)
        guard validations == 4 && reads == before else { throw VoiceFailure("Negation entered retrieval") }
        if CommandLine.arguments.contains("--idle") {
            let wait = ContinuousClock.now
            print("Checking two-minute worker expiry with the muted panel open")
            fflush(stdout)
            for _ in 0..<140 where index.isReady { try await Task.sleep(for:.seconds(1)) }
            guard !index.isReady, visible, reads == before else {
                throw VoiceFailure("Idle panel held the worker open or read the screen")
            }
            print("Idle worker unloaded",wait.duration(to:.now))
            fresh = true
            voice.edit("R")
            for _ in 0..<200 where !index.isReady { try await Task.sleep(for:.milliseconds(50)) }
            guard index.isReady && reads == before else { throw VoiceFailure("Typing failed to warm privately") }
            try await submit("Refresh",expecting:"Reload This Page",ok:true)
        }
        let readsBeforeOptOut = reads
        voice.setNativeIndex(false)
        for _ in 0..<100 where index.isReady { try await Task.sleep(for:.milliseconds(20)) }
        try await submit("Refresh",expecting:"No matching action",ok:false)
        guard !index.isReady && reads == readsBeforeOptOut else { throw VoiceFailure("Index stayed on after opt out") }
        print("Verified native label ranking, stale context rejection, negation, opt-out and zero desktop actions")
    }
}
