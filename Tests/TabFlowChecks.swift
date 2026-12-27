import AppKit
import AVFAudio

private struct FinalSwitchReading: SpeechTranscribing {
    func warm() {}
    func unload() {}
    func transcribe(_ clip: SpeechClip,hints: [String]) async throws -> WhisperReading {
        WhisperReading(id:"test",transcript:"Switch to the Forge Research tab.",confidence:0.96,silence:0.01)
    }
}

extension TabWindowChecks {
    /// The same process that owns the test tabs counts the selection attempts.
    /// Only this test binary can substitute its own nonactive child for the
    /// front app. The production path independently checks the foreground.
    static func checkPanelSelection(_ child: Process, change: (String) async throws -> Void) async throws {
        let pid = child.processIdentifier
        guard let owner = NSRunningApplication(processIdentifier:pid) else { throw Failure("Fixture closed") }
        let modelPath = CommandLine.arguments.drop(while:{ $0 != "--worker" }).dropFirst().first
        let worker = GemmaClassifier(executable:URL(fileURLWithPath:modelPath ?? "/unavailable"))
        let voice = VoiceControl(model:worker,currentEditor:{ nil }) { _,_ in throw Failure("Unexpected app or draft command") }
        var runtime = PanelTabController.Runtime()
        var now = ContinuousClock.now
        runtime.now = { now }
        runtime.applications = { [owner] }
        runtime.foreground = { owner }
        runtime.active = { pid }
        runtime.select = { target, before, index in
            guard target == pid else { throw Failure("Wrong target") }
            return try AgentPointer.selectFixtureTab(in:child,expected:before,index:index,isCurrent:{ !Task.isCancelled })
        }
        let controller = PanelTabController(voice:voice,model:worker,runtime:runtime)
        defer { voice.shutdown(); controller.invalidate() }
        voice.typeCommand()
        func choose(_ id: UUID) async throws {
            voice.chooseTab(id)
            voice.chooseTab(id)
            for _ in 0..<150 where voice.phase != .idle { try await Task.sleep(for:.milliseconds(10)) }
            guard voice.phase == .idle else { throw Failure("Switch did not finish") }
        }
        func list() async throws -> VoiceControl.TabChoice {
            let reply = try await voice.tabLookup?(.list,"List tabs")
            guard let reply, reply.contains("Overview"), reply.contains("Research"),
                  let choice = voice.tabChoice, !choice.undo, choice.title == "Research" else {
                throw Failure("Expected a named, unconfirmed alternate tab")
            }
            return choice
        }

        try await change("native")
        try await change("resetCount")
        guard let scene = await voice.speechContext?(), scene.tabs.contains("Research"), await scene.current(),
              let labels = await voice.screenLabels?(), !labels.labels.isEmpty, await labels.current()
            else { throw Failure("Missing live speech context") }
        guard let qwen = await voice.qwen.snapshot?("Find Research"),
              let target = qwen.names.first(where:{ $0.name == "Research" && $0.kind == .tab }),
              await qwen.current(target) else { throw Failure("Missing Qwen tab context") }
        try await change("rename")
        guard await !qwen.current(target) else { throw Failure("Stale Qwen tab context accepted") }
        guard await !scene.current(), await !labels.current() else { throw Failure("Stale speech context accepted") }
        try await change("native")
        try await change("attempts0")
        print("Voice tab hints and read-only screen labels invalidated after rename without pressing a control")
        let first = try await list()
        try await change("attempts0")
        try await choose(first.id)
        guard voice.outcome == .success, voice.status.contains("Research"), let inverse = voice.tabChoice,
              inverse.undo, inverse.title == "Overview" else { throw Failure("Missing inverse: " + voice.status) }
        try await change("attempts1")
        try await choose(inverse.id)
        guard voice.outcome == .success, voice.status.contains("Overview"), voice.tabChoice == nil
        else { throw Failure("Inverse not verified: " + voice.status) }
        try await change("attempts2")
        let stale = try await list()
        try await change("rename")
        try await choose(stale.id)
        guard voice.outcome == .error, voice.tabChoice == nil else { throw Failure("Accepted a changed tab") }
        try await change("attempts2")
        try await change("native")
        let navigated = try await list()
        try await change("navigate")
        try await choose(navigated.id)
        guard voice.outcome == .error, voice.tabChoice == nil else { throw Failure("Accepted a changed document") }
        try await change("attempts2")
        let pending = try await list()
        controller.invalidate()
        try await choose(pending.id)
        try await change("attempts2")
        let forgotten = try await list()
        voice.dismiss()
        try await choose(forgotten.id)
        try await change("attempts2")
        print("Panel confirmation, double-submit guard, verified inverse, name drift, invalidation and dismissal passed")

        try await change("focusGreen")
        try await change("many")
        try await change("resetCount")
        voice.typeCommand()
        func native(_ request: String, _ fragment: String, offered: String? = nil) async throws {
            voice.edit(request)
            voice.submit()
            for _ in 0..<300 where voice.phase != .idle { try await Task.sleep(for:.milliseconds(10)) }
            guard voice.outcome == .success, voice.status.contains(fragment), voice.tabChoice?.title == offered else {
                throw Failure("Unexpected native reply for \(request): \(voice.status)")
            }
        }
        try await native("Look at the tabs", "3 tabs")
        try await native("How many opens?", "3 tabs open")
        try await native("What the name?", "3 Forge Research")
        try await native("Switch to the Research tab","Specify a tab number")
        try await native("Switch to three","Confirm",offered:"Forge Research")
        try await change("attempts0")
        guard let third = voice.tabChoice else { throw Failure("Missing numbered target") }
        try await choose(third.id)
        guard voice.outcome == .success, voice.status.contains("Forge Research"), let back = voice.tabChoice,
              back.undo, back.title == "Overview" else { throw Failure("Missing multi-tab inverse: \(voice.status)") }
        try await choose(back.id)
        try await change("attempts2")
        try await native("Switch to the Forge Research tab","Confirm",offered:"Forge Research")
        try await change("rename")
        guard let drift = voice.tabChoice else { throw Failure("Missing named target") }
        try await choose(drift.id)
        guard voice.outcome == .error, voice.tabChoice == nil else { throw Failure("Accepted a changed inventory") }
        try await change("attempts2")
        try await native("Select tab 3","Confirm",offered:"Forge Research")
        now += .seconds(120)
        guard try await voice.tabTurn?("How many opens?") == nil, voice.tabChoice == nil else {
            throw Failure("Expired context survived")
        }
        try await native("Which tabs are open?", "3 tabs")
        try await change("focusBlue")
        do {
            _ = try await voice.tabTurn?("What the name?")
            throw Failure("Follow-up read a different window")
        } catch is VoiceFailure {}
        try await change("focusGreen")
        try await change("many")
        try await native("List all tabs","3 tabs")
        try await change("rename")
        do {
            _ = try await voice.tabTurn?("Switch to three")
            throw Failure("Accepted an ordinal after the inventory changed")
        } catch is VoiceFailure {}
        do {
            _ = try await voice.tabTurn?("How many tabs are open in Missing App?")
            throw Failure("Accepted an unresolved app")
        } catch is VoiceFailure {}
        try await change("attempts2")
        voice.dismiss()
        try await change("history")
        try await change("resetCount")
        voice.typeCommand()
        try await native("Switch to the missing tab","Which tab?")
        try await native("Qwen 4","Confirm",offered:"Qwen4-35B")
        try await native("No","Cancelled")
        try await change("attempts0")
        for retry in ["switch to Qwen 4 tab","switch to top 35B","switch to tap 35B",
                      "No, I don't mean new tab. I meant switch to tab 35B"] {
            try await native(retry,"Confirm",offered:"Qwen4-35B")
            try await native("No","Cancelled")
            try await change("attempts0")
        }
        try await native("ok, switch to GitHub","Which tab?")
        try await native("tab two","Confirm",offered:"Qwen4-35B")
        try await native("No","Cancelled")
        try await change("attempts0")
        try await native("switch to GitHub tab","Which tab?")
        now += .seconds(8)
        try await native("yeah, I meant 35B, it has GitHub icon","Confirm",offered:"Qwen4-35B")
        try await change("attempts0")
        try await native("go ahead","Selected",offered:"Overview")
        try await change("attempts1")
        guard let priorTab = voice.tabChoice, priorTab.undo else { throw Failure("No correction inverse") }
        try await choose(priorTab.id)
        try await change("attempts2")
        try await native("Switch to the missing tab","Which tab?")
        guard try await voice.tabTurn?("wait a moment please") == nil else { throw Failure("Unrelated text handled as tab") }
        now += .seconds(119)
        try await native("I meant research","Confirm",offered:"Research")
        try await native("No","Cancelled")
        guard try await voice.tabTurn?("I meant research") == nil else { throw Failure("Declined task survived") }
        try await native("Switch to the missing tab","Which tab?")
        now += .seconds(121)
        guard try await voice.tabTurn?("I meant research") == nil else { throw Failure("Expired correction accepted") }
        try await native("Switch to the missing tab","Which tab?")
        try await change("rename")
        do {
            _ = try await voice.tabTurn?("I meant research")
            throw Failure("Correction used a changed tab inventory")
        } catch is VoiceFailure {}
        try await change("attempts2")
        voice.dismiss()
        print("Tab task retention, exact correction, explicit approval, intervening remark, decline, expiry and changed inventory passed")
        try await change("many")
        try await change("resetCount")
        voice.typeCommand()
        try await native("Switch to the Research tab","first or second")
        try await native("second","Selected",offered:"Overview")
        try await change("attempts1")
        guard let undo = voice.tabChoice, undo.undo else { throw Failure("No choice inverse") }
        try await choose(undo.id)
        try await change("attempts2")
        voice.dismiss()
        try await change("resetCount")
        let speech = VoiceControl(model:worker,whisper:FinalSwitchReading(),labelWorker:nil,currentEditor:{nil}) {
            _,_ in throw Failure("Unexpected launch")
        }
        let spokenController = PanelTabController(voice:speech,model:worker,runtime:runtime)
        let level = VoiceLevel(collectAudio:true,maxSeconds:24)
        let format = AVAudioFormat(standardFormatWithSampleRate:16000,channels:1)!
        let sample = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:8000)!
        sample.frameLength = 8000
        sample.floatChannelData![0].update(repeating:0.2,count:8000)
        level.consume(sample)
        sample.floatChannelData![0].update(repeating:0,count:8000)
        for _ in 0..<3 { level.consume(sample) }
        speech.simulateWhisperInput(level)
        for _ in 0..<300 where speech.tabChoice?.undo != true || speech.phase != .listening { try await Task.sleep(for:.milliseconds(10)) }
        guard speech.phase == .listening, speech.tabChoice?.undo == true, !speech.showRunButton
        else { throw Failure("Final spoken switch failed (\(speech.phase), \(speech.status), choice=\(speech.tabChoice?.title ?? "none"))") }
        try await change("attempts1")
        speech.dismiss()
        spokenController.invalidate()
        print("Spoken switch without Send, automatic rearm, two-candidate choice and inverse passed")
        try await change("native")
        try await change("resetCount")
        print("Three-tab panel route, names, count, ambiguity, ordinal, confirmation, inverse and stale context passed")

        if modelPath != nil {
            try await change("scene")
            voice.typeCommand()
            try await native("Switch to X tab","3 matching tabs")
            now += .seconds(11)
            try await native("X-stop is right of ANEMLL FORGE TEMP","Confirm",offered:"Local AI on X")
            try await change("attempts0")
            try await Task.sleep(for:.seconds(6))
            try await native("yes","Selected",offered:"Anemll/anemll-forge")
            try await change("attempts1")
            guard let undo = voice.tabChoice else { throw Failure("No inverse for contextual selection") }
            try await choose(undo.id)
            try await change("attempts2")
            try await native("Switch to X tab","3 matching tabs")
            try await change("rename")
            try await native("the home one","Tabs changed")
            try await change("attempts2")
            try await native("cancel","No pending question")
            guard try await voice.tabTurn?("the home one") == nil else { throw Failure("Retained a cancelled task") }
            print("Signed Gemma resolved the 11-second tab correction. Six-second yes, undo, drift and stop passed")
            voice.dismiss()
            try await change("native")
            try await change("resetCount")
            var reply: String?
            voice.showReply = { reply = $0 }
            func ask(_ text: String, expecting prefix: String, offered: Bool) async throws {
                reply = nil
                let start = ContinuousClock.now
                voice.edit(text)
                voice.submit()
                for _ in 0..<6000 where voice.phase != .idle { try await Task.sleep(for:.milliseconds(10)) }
                guard voice.outcome == .success, let reply, reply.hasPrefix(prefix),
                      (voice.tabChoice != nil) == offered else {
                    throw Failure("Unexpected response for \(text): \(reply ?? voice.status)")
                }
                print(text, "→", reply, start.duration(to:.now))
            }
            voice.typeCommand()
            try await ask("Which tabs are open in my other window?", expecting:"Other window · 1 (active) Overview",offered:false)
            try await ask("Which is the other tab?",expecting:"Other window · Other tab · Research",offered:false)
            try await ask("List all tabs",expecting:"1 (active) Overview",offered:true)
            try await ask("Point to the other one",expecting:"Other tab · Research",offered:true)
            try await change("attempts0")
            voice.dismiss()
            print("On-device Gemma, foreground and background AX reads and contextual replies passed with no press")
        }

        guard CommandLine.arguments.contains("--soak") else { return }
        voice.typeCommand()
        var seed: UInt64 = 610
        var durations = [Double]()
        func measured(_ choice: VoiceControl.TabChoice) async throws {
            let start = ContinuousClock.now
            try await choose(choice.id)
            let d = start.duration(to: .now).components
            guard voice.outcome == .success, voice.status.hasSuffix(choice.title) else {
                throw Failure("Selection \(durations.count + 1) failed: " + voice.status)
            }
            durations.append(Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15)
        }
        for round in 0..<150 {
            seed = 6364136223846793005 &* seed &+ 1442695040888963407
            let blue = seed >> 63 == 0
            try await change("resetCount")
            try await change(blue ? "focusBlue" : "focusGreen")
            try await Task.sleep(for:.milliseconds(10))
            try await measured(list())
            guard let undo = voice.tabChoice, undo.undo else { throw Failure("Missing inverse") }
            try await measured(undo)
            try await change("attempts2")
            let unconfirmed = try await list()
            if round % 3 == 0 {
                try await change(blue ? "focusGreen" : "focusBlue")
            } else if round % 3 == 1 {
                controller.invalidate()
            } else {
                voice.cancel()
            }
            try await choose(unconfirmed.id)
            guard voice.tabChoice == nil else { throw Failure("Stale confirmation remained available") }
            try await change("attempts2")
            if round % 25 == 24 {
                let sorted = durations.sorted()
                let median = sorted[sorted.count / 2]
                let p95 = sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]
                print("Confirmed",durations.count,"blocked",round + 1,"median ms",median,"p95 ms",p95)
                fflush(stdout)
            }
        }
    }
}
