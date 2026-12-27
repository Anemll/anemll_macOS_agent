import AppKit
import AVFAudio

private struct TestAudio: SpeechTranscribing {
    let worker: SpeechWorker
    func warm() { worker.warm() }
    func unload() { worker.unload() }
    func transcribe(_ clip:SpeechClip,hints:[String]) async throws -> WhisperReading {
        let result = try await worker.transcribe(clip,hints:hints)
        print("Fixture",result.transcript,"confidence",result.confidence)
        return result
    }
}

/// Opt-in foreground test. Exercise the panel's native routing and confirmation
/// path, then use its scoped inverse. Never emit tab names or touch a page.
@main @MainActor
struct LiveTabRoundTrip {
    static func main() async {
        let monitor = ProcessInfo.processInfo.environment["CC_TEST_ACTIVITY"] == "1"
        guard CommandLine.arguments.dropFirst().first == "--switch-and-restore",
              let app = NSRunningApplication.runningApplications(withBundleIdentifier:monitor ? "com.apple.ActivityMonitor":"com.apple.Safari").first,
              AXIsProcessTrusted() else { print("Requires --switch-and-restore, Safari and Accessibility."); exit(2) }
        let previous = NSWorkspace.shared.frontmostApplication
        let pid = app.processIdentifier
        let context = ProcessInfo.processInfo.environment["CC_TEST_CONTEXT_GEMMA"]
        let model = GemmaClassifier(executable:URL(fileURLWithPath:context ?? "/unavailable"))
        // Optional replay arguments after the unique title fragment:
        // AgentWhisper, weights, initial request, follow-up. No real input tap.
        let args = CommandLine.arguments
        guard [2,3,7,8].contains(args.count) else { exit(2) }
        let audio = args.count >= 7
        let worker = audio ? SpeechWorker(.init(executable:URL(fileURLWithPath:args[3]),arguments:[args[4]],labelsOnly:false)) : nil
        let voice = VoiceControl(model:model,whisper:worker.map(TestAudio.init),speechWorker:nil,labelWorker:nil,currentEditor:{ nil }) {
            _,_ in throw VoiceFailure("Unexpected action.")
        }
        var replies = 0
        voice.showReply = { _ in replies += 1 }
        func speak(_ path:String) async throws {
            let file = try AVAudioFile(forReading:URL(fileURLWithPath:path))
            let pcm = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length))!
            try file.read(into:pcm)
            let level = VoiceLevel(collectAudio:true,maxSeconds:24)
            level.consume(pcm)
            let count = AVAudioFrameCount(file.processingFormat.sampleRate * 1.35)
            let silence = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:count)!
            silence.frameLength = count
            silence.floatChannelData![0].update(repeating:0,count:Int(count))
            level.consume(silence)
            let previousCount = replies
            voice.simulateWhisperInput(level)
            for _ in 0..<800 where replies == previousCount { try await Task.sleep(for:.milliseconds(10)) }
            print("Spoken response",replies,"rearmed",voice.phase == .listening,"offered",voice.tabChoice != nil)
            guard replies == previousCount+1, voice.phase == .listening else { throw VoiceFailure("No reply") }
        }
        let active = { NSWorkspace.shared.frontmostApplication == app }
        func wait() async {
            for _ in 0..<400 where voice.phase == .interpreting { try? await Task.sleep(for:.milliseconds(5)) }
        }
        func run() async -> Bool {
            guard !voice.qwenTest else { return false }
            if !active() {
                app.activate(options:.activateIgnoringOtherApps)
                try? await Task.sleep(for:.milliseconds(600))
            }
            guard active(), let original = try? AgentPointer.observeTabs(pid:pid), !original.partial,
                  let initial = original.tabs.firstIndex(where:\.selected),
                  original.tabs.filter({ $0.title == original.tabs[initial].title }).count == 1 else { return false }
            let fragment = CommandLine.arguments.dropFirst(2).first
            // If the user already selected the desired tab, the spoken
            // operation itself must restore it. Stage only an explicitly
            // designated, unique alternate, never a random page.
            let alternate = ProcessInfo.processInfo.environment["CC_TEST_ALTERNATE"]
            let stage = audio && fragment.map { original.tabs[initial].title.localizedCaseInsensitiveContains($0) } == true
            defer {
                if stage, let alternate, active(), let live = try? AgentPointer.observeTabs(pid:pid),
                   live.identity == original.identity, live.tabs.map(\.identity) == original.tabs.map(\.identity),
                   live.tabs.first(where:\.selected)?.title.localizedCaseInsensitiveContains(alternate) == true,
                   live.tabs[initial].title == original.tabs[initial].title, live.canSelectNativeTab(at:initial) {
                    _ = try? AgentPointer.selectNativeTab(pid:pid,expected:live,index:initial,isCurrent:active)
                    print("Restored initial tab after incomplete test",
                          (try? AgentPointer.observeTabs(pid:pid).tabs.first(where:\.selected)?.identity) == original.tabs[initial].identity)
                }
            }
            if stage {
                guard let alternate else { return false }
                let ids = original.tabs.indices.filter { original.tabs[$0].title.localizedCaseInsensitiveContains(alternate) }
                guard ids.count == 1, let ix = ids.first, original.canSelectNativeTab(at:ix),
                      (try? AgentPointer.selectNativeTab(pid:pid,expected:original,index:ix,isCurrent:active)) != nil
                else { return false }
            }
            guard let before = try? AgentPointer.observeTabs(pid:pid), before.identity == original.identity,
                  before.tabs.map(\.identity) == original.tabs.map(\.identity),
                  let old = before.tabs.firstIndex(where:\.selected) else { return false }
            let eligible = before.tabs.indices.filter { index in
                before.canSelectNativeTab(at:index) &&
                    (context == nil || index == old+1) &&
                    (fragment.map { before.tabs[index].title.localizedCaseInsensitiveContains($0) } ?? true)
            }
            print("Inventory",before.tabs.count,"original",old+1,"candidates",eligible.count,"exposed",before.tabs.indices.filter(before.inView).map{$0+1})
            guard before.inView(old), let next = eligible.first, fragment == nil || eligible.count == 1,
                  !stage || next == initial else { return false }
            var runtime = PanelTabController.Runtime()
            let select = runtime.select
            runtime.select = { owner, observed, index in
                guard owner == pid, observed.identity == before.identity,
                      observed.tabs.map(\.identity) == before.tabs.map(\.identity),
                      (index == next && observed.tabs[old].selected) || (index == old && observed.tabs[next].selected) else {
                    throw VoiceFailure("Refusing unexpected selection.")
                }
                return try select(owner,observed,index)
            }
            let controller = PanelTabController(voice:voice,model:model,runtime:runtime)
            defer { controller.invalidate() }
            func selected(_ index: Int) -> AgentPointer.TabObservation? {
                guard active(), let observed = try? AgentPointer.observeTabs(pid:pid),
                      !observed.partial, observed.identity == before.identity,
                      observed.tabs.map(\.identity) == before.tabs.map(\.identity),
                      observed.tabs[index].selected, observed.tabs.filter(\.selected).count == 1
                else { return nil }
                return observed
            }
            let start:ContinuousClock.Instant
            if audio {
                try? await speak(args[5])
                start = .now
                if selected(old) != nil && voice.phase == .listening {
                    try? await speak(args[6])
                }
                if args.count == 8, selected(old) != nil, voice.tabChoice?.title == before.tabs[next].title,
                   voice.tabChoice?.undo == false, voice.phase == .listening {
                    try? await speak(args[7])
                }
            } else {
                voice.typeCommand()
                let request = fragment.map { monitor ? "Switch to \($0) tab" : "Switch to the \($0) tab in Safari" } ?? "Switch to tab \(next+1) in Safari"
                if context != nil {
                    guard !monitor, old == 0, next == 1, before.tabs.count == 5,
                          VoiceEndpoint.words(before.tabs[old].title).contains("anemll forge"),
                          VoiceEndpoint.words(before.tabs[next].title).split(separator:" ").contains("x") else { return false }
                    voice.edit("Switch to X tab")
                    voice.submit()
                    await wait()
                    guard voice.status.contains("3 matching tabs"),voice.tabChoice == nil,selected(old) != nil else { return false }
                    voice.edit("X-stop is right of ANEMLL FORGE TEMP")
                } else { voice.edit(request) }
                voice.submit()
                await wait()
                guard voice.outcome == .success, voice.tabChoice?.title == before.tabs[next].title,
                      selected(old) != nil else { print("No verified offer. Candidate",before.tabs.firstIndex(where:{$0.title == voice.tabChoice?.title}).map{$0+1} ?? 0,"ambiguous",voice.status.contains("distinguish"),"drift",voice.status.contains("changed"),"timeout",voice.phase == .interpreting); return false }
                start = .now
                voice.edit("go ahead")
                voice.submit()
                await wait()
            }
            let switched = selected(next) != nil
            if let actual = selected(next) {
                print("Post-switch checks: surface",actual.surface == before.surface,
                      "same labels",actual.tabs.map(\.title) == before.tabs.map(\.title),
                      "identifiers",actual.tabs.map(\.identifier) == before.tabs.map(\.identifier),
                      "original selectable",actual.canSelectNativeTab(at:old))
            }
            let confirmed = switched && voice.outcome == .success && voice.tabChoice?.undo == true
            print("Target",next+1,"selected",switched,"verified inverse",confirmed,"elapsed",start.duration(to:.now))
            if stage {
                let restored = selected(initial) != nil
                print("Original restored by spoken command",restored)
                return restored && confirmed
            }
            if confirmed, let inverse = voice.tabChoice, inverse.title == before.tabs[old].title {
                voice.chooseTab(inverse.id)
                await wait()
            }
            let undone = confirmed && voice.outcome == .success && selected(old) != nil
            if !undone, let live = selected(next), live.tabs[old].title == before.tabs[old].title,
               live.canSelectNativeTab(at:old) {
                print("Using verified fallback to restore original.")
                _ = try? AgentPointer.selectNativeTab(pid:pid,expected:live,index:old,isCurrent:active)
            }
            let restored = selected(old) != nil
            print("Original restored",restored,"via panel",undone)
            return undone && restored
        }
        let passed = await run()
        voice.shutdown()
        if previous != app && active() { previous?.activate(options:.activateIgnoringOtherApps) }
        if !passed { exit(1) }
    }
}
