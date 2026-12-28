import Foundation
import AVFAudio

@main
struct VoiceChecks {
    private struct MockAudio: SpeechComparing {
        var isReady: Bool { true }
        func warm() {}
        func unload() {}
        func compare(_ clip: SpeechClip, candidates: [String]) async throws -> SpeechReading {
            try await Task.sleep(for:.milliseconds(15))
            return SpeechReading(id:"test",gemma:"Can you see the X tab?",scores:[0.844,0.832])
        }
        func match(_ query: String, labels: [String], clip: SpeechClip?) async throws -> SpeechReading {
            preconditionFailure("Invalid screen lookup")
        }
    }

    @MainActor static func fusionChecks() async throws {
        let suite = "speech-check-" + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let mock = MockAudio()
        let voice = VoiceControl(speechWorker:mock,preferences:defaults,currentEditor:{nil}) { _,_ in
            preconditionFailure("Speech fusion must not invent an action")
        }
        precondition(voice.useGemmaSpeech && voice.useDesktopHints)
        voice.setGemmaSpeech(false)
        voice.setDesktopHints(false)
        voice.setVocabulary("MacTop, Core ML, https://example.org, , me@invalid")
        let saved = VoiceControl(speechWorker:mock,preferences:defaults)
        precondition(!saved.useGemmaSpeech && !saved.useDesktopHints && saved.vocabulary == ["MacTop","Core ML"])
        voice.setGemmaSpeech(true)
        voice.setDesktopHints(true)
        let hints = SpeechScene.hints(applications:["mactop"],windows:["LiteRT project"],tabs:["Docs","CC-01234567abcdef89"],
                                      custom:voice.vocabulary)
        precondition(hints.contains("MacTop") && hints.contains("LiteRT") && hints.contains("Docs"))
        precondition(!hints.contains("mactop") && !hints.contains(where:{ $0.contains("CC-") }))
        for text in ["don't delete it","do not send","if available click","paste into Pi text hello","mute mic","stop"] {
            precondition(!ScreenLabels.accepts(text))
        }
        let labels = ScreenLabels(["Volume","Help","Help","Zoom In","Mail"])
        let scores = SpeechReading(id:"test",gemma:"",scores:[0.65,0.73,0.70,0.5],audio:[0.57,0.55,0.87,0.55])
        precondition(labels.shortlist(scores) == ["Zoom In","Help","Volume"])
        precondition(labels.shortlist(SpeechReading(id:"t",gemma:"",scores:[0.5,0.6,0.6,0.5])).isEmpty)
        precondition(labels.shortlist(SpeechReading(id:"t",gemma:"",scores:[.nan])).isEmpty)
        let apple = "Can you see VX time?"
        let scene = SpeechScene(tabs:["X · Research","Notes"])
        func pick(_ a:String, _ g:String, _ read:Bool = true, _ margin:Double = 0.03) -> SpeechChoice {
            SpeechChoice.choose([a],reading:SpeechReading(id:"t",gemma:g,scores:[0.81+margin,0.81]),
                                tabs:scene.tabs,readOnly:read)
        }
        precondition(pick("Open Safari","Open Mail",false) == .review)
        precondition(pick("Open Safari","Open Safari.",false) == .original)
        precondition(pick("Paste into Pi status","Open Mail",false) == .original)
        precondition(pick(apple,"Can you see the X tab?",true,0.001) == .review)
        precondition(pick(apple,"Can you see the X tab?") == .read("Can you see the X tab?"))
        precondition(pick(apple,"Don't open the X tab") == .review)
        precondition(pick(apple,"Mute mic") == .mute)
        let response = SpeechReading(id:"t",gemma:"Can you see the X tab?",scores:[0.88,0.76])
        precondition(SpeechChoice.choose([apple],reading:response,tabs:["X","X news"],readOnly:true) == .review)
        let format = AVAudioFormat(standardFormatWithSampleRate:48000,channels:1)!
        let pcm = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:960)!
        pcm.frameLength = 960
        func capture(_ enabled:Bool = true) -> VoiceLevel {
            let level = VoiceLevel(collectAudio:enabled)
            pcm.floatChannelData![0].update(repeating:0.13,count:960)
            for _ in 0..<30 { level.consume(pcm) }
            pcm.floatChannelData![0].update(repeating:0,count:960)
            for _ in 0..<65 { level.consume(pcm) }
            return level
        }
        precondition(capture(false).audioSnapshot() == nil)
        let source = capture()
        let bytes = try source.audioSnapshot()!.pcm16()
        precondition(abs(bytes.count - 60800) < 100)
        for _ in 0..<310 { source.consume(pcm) }
        let rolledBytes = try source.audioSnapshot()!.pcm16()
        precondition(!source.captureFailed && source.rolledCount >= 1 && rolledBytes.count <= 8 * 16000 * 2)
        var reads = 0
        voice.tabLookup = { query,_ in precondition(query == .find("x")); reads += 1; return "Matched" }
        for trial in 0..<3 {
            let clip = capture()
            let callback = voice.simulateInput(clip,context:trial == 1 ? SpeechScene(tabs:scene.tabs,current:{ false }) : scene)
            callback(apple,false)
            voice.simulateTimer(stableFor:.milliseconds(350))
            precondition(voice.phase == .finishing)
            callback(apple,true)
            if trial == 2 { voice.dismiss() }
            try await Task.sleep(for:.milliseconds(85))
            precondition(reads == 1 && clip.audioSnapshot() == nil)
            if trial != 2 { precondition(voice.phase == .listening); voice.dismiss() }
            else { precondition(voice.phase == .idle) }
        }
        print("Speech fusion, 48 kHz conversion, opt-out, stale context, negation and cancellation passed")
    }
    // Drive the production timing and finalization logic with audio-relative
    // intervals. These are variations of fixtures, not independent mic trials.
    static func replayInterruptions() {
        let apps = ["Safari","Mail","Calculator"]
        let literals = ["stop","mute","mute mic","over","don’t stop","look over the changes"]
        let quotes = [("“","”"),("\"","\""),("‘","’"),("'","'")]
        let stable = Duration.milliseconds(300)
        func known(_ app: String) -> Bool { apps.contains(app) }
        for i in 0..<30 {
            let offset = Double(i) / 200
            let first = apps[i % apps.count], second = apps[(i+1) % apps.count]
            let initial = "Open " + first, corrected = "Open " + second
            var timing = VoiceEndpoint()
            timing.add(seconds:0.6+offset,voiced:true)
            timing.add(seconds:0.84-offset,voiced:false)
            precondition(timing.pause(initial,stableFor:stable,installed:known) == nil)
            timing.add(seconds:0.012+offset,voiced:false)
            let stop = timing.pause(initial,stableFor:stable,installed:known)
            precondition(stop == .launch(first))
            var ending = VoiceEndpoint.Ending.pause(stop!)
            func final(_ text:String, _ reason:VoiceEndpoint.Ending?, previous:String) -> VoiceEndpoint.Decision? {
                timing.decide(text,ending:reason,previous:previous,stableFor:stable,
                              gap:nil,precedingText:nil,installed:known)
            }
            precondition(final(initial+".",ending,previous:initial) == .command(initial+"."))
            precondition(final(corrected,ending,previous:initial) == nil)
            precondition(final(corrected,.manual(initial),previous:initial) == nil)
            precondition(final(initial,nil,previous:"") == nil)
            precondition(final(initial,nil,previous:initial) == .command(initial))
            ending.observe(corrected)
            ending.observe(initial)
            precondition(final(initial,ending,previous:initial) == nil)

            // Speech resumed while an installed-app lookup was running.
            let prior = timing
            timing.add(seconds:0.15+offset,voiced:true)
            precondition(timing.heardMoreSpeech(than:prior))
            precondition(final(initial,.pause(.launch(first)),previous:initial) == nil)
            timing.add(seconds:0.86+offset,voiced:false)
            precondition(timing.pause(corrected,stableFor:.milliseconds(299-i),installed:known) == nil)
            precondition(timing.pause(corrected,stableFor:stable,installed:known) == .launch(second))
            precondition(final(initial,nil,previous:corrected) == nil)
            precondition(final(corrected,.pause(.launch(second)),previous:corrected) == .command(corrected))
            let reference = "Bring back the previous one"
            precondition(timing.pause(reference,stableFor:stable,installed:known) == nil)
            timing.add(seconds:0.35,voiced:false)
            precondition(timing.pause(reference,stableFor:stable,installed:known) == .readOnly(reference))
            precondition(final(corrected,.pause(.readOnly(reference)),previous:reference) == nil)

            let (left,right) = quotes[i % quotes.count]
            let payload = literals[i % literals.count]
            let prefix = "Paste into Pi " + left + payload + right
            let terminated = prefix + " over"
            precondition(!VoiceCommand.isMute(prefix))
            precondition(timing.pause(prefix,stableFor:stable,installed:known) == nil)
            precondition(final(prefix,.manual(prefix),previous:prefix) == .command(prefix))
            timing.add(seconds:0.21+offset,voiced:true)
            timing.add(seconds:0.64-offset,voiced:false)
            precondition(timing.command(terminated,gap:1.2,precedingText:prefix) == nil)
            timing.add(seconds:0.015+offset,voiced:false)
            precondition(timing.command(terminated,gap:nil,precedingText:prefix) == prefix)
            precondition(timing.command(terminated,gap:0.49-offset,precedingText:prefix) == nil)
            precondition(timing.command("Paste into Pi " + left + "stop mute over",gap:1.2,precedingText:nil) == nil)
            let draft = timing.decide(terminated,ending:.dictation(prefix),previous:terminated,stableFor:stable,
                                      gap:1.2,precedingText:prefix,installed:known)
            precondition(draft == .command(prefix))
            precondition((try? VoiceCommand.resolve(prefix,label:"PASTE")) == .paste(payload))
            // Punctuation is significant in a draft even if all words match.
            let originalDraft = "Paste into Pi \(i)+10", revisedDraft = "Paste into Pi \(i)-10"
            precondition(VoiceEndpoint.words(originalDraft) == VoiceEndpoint.words(revisedDraft))
            precondition(!VoiceEndpoint.Ending.manual(originalDraft).accepts(revisedDraft))
            precondition(!VoiceEndpoint.Ending.dictation(originalDraft).accepts(revisedDraft + " over"))
            precondition(timing.command(revisedDraft + " over",gap:nil,precedingText:originalDraft) == nil)
            precondition(timing.decide(revisedDraft + " over",ending:.dictation(revisedDraft),
                                       previous:revisedDraft,stableFor:stable,gap:1.2,
                                       precedingText:originalDraft,installed:known) == nil)
        }
        print("Voice replay passed across 30 timing variations with corrections, changing targets and quoted drafts.")
    }

    private struct FailingIndex: LabelIndexing {
        var isReady: Bool { true }
        func warm() {}
        func unload() {}
        func prepare(_ names: [String]) async throws {}
        func match(_ query: String, labels: [String], clip: SpeechClip?) async throws -> SpeechReading {
            throw VoiceFailure("Index interrupted")
        }
    }

    @MainActor static func qwenChecks() async throws {
        let suite = "qwen-check-" + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let voice = VoiceControl(speechWorker:nil,labelWorker:FailingIndex(),preferences:defaults,currentEditor:{ nil }) { _,_ in
            preconditionFailure("Qwen must have no dispatch path")
        }
        defer { voice.shutdown() }
        let revision = UUID()
        var coverage = QwenScene()
        let long = "Running Qwen4-35B server mode in an editor with feedback from the developer · Issue #48 · owner/project"
        coverage.addTabs(["Home",long,"https://private.test","password secret","Search"],selected:1,command:"find 35B")
        precondition(coverage.tabSummary?.total == 5 && coverage.tabSummary?.omitted == 2)
        precondition(coverage.tabSummary?.selected?.contains("35B") == true)
        precondition(coverage.names.allSatisfy { !$0.name.contains("/") && $0.name.count <= 64 })
        precondition(QwenPrivacy.tabTopic("Home · /Users/me/private") == nil)
        precondition(QwenPrivacy.tabTopic("Home · password test · org/project") == nil)
        _ = try await Task.detached { [coverage] in
            var client = QwenAdvisor()
            return try client.request("What is selected?",approved:coverage.names,revision:nil,question:true,
                                      tabSummary:coverage.tabSummary,transport:{ data in
                let request = try JSONSerialization.jsonObject(with:data) as! [String:Any]
                let messages = request["messages"] as! [[String:String]]
                let input = messages.last!["content"]!
                let object = try JSONSerialization.jsonObject(with:Data(input.utf8)) as! [String:Any]
                let context = object["tabs"] as! [String:Any]
                precondition(context["not_shown"] as? Int == 2 && context["total"] as? Int == 5)
                precondition(!input.contains("private.test") && !input.contains("password") && !input.contains("owner/project"))
                return Data(#"{"choices":[{"message":{"content":"0"},"finish_reason":"stop"}]}"#.utf8)
            })
        }.value
        var sharedNames = QwenScene()
        sharedNames.add(.tab,["Home"],limit:1)
        sharedNames.add(.control,["Home","Home"],limit:2)
        precondition(sharedNames.names.map(\.kind) == [.tab,.control])
        let few = QwenScene.shortlist(["One","Two","Three","Four","mactop"],for:"Find Matoian",limit:2)
        precondition(few == ["One","mactop"])
        var calls = 0
        var fresh = true
        var invalidateAfterCheck = false
        voice.qwen.snapshot = { _ in
            calls += 1
            var scene = QwenScene(revision:revision,current:{ _ in
                defer { if invalidateAfterCheck { fresh = false } }
                return fresh
            })
            scene.add(.control,["Search","Search","CC-abcdef0123456789","secret key",
                                "user@example.test","https://invalid.test","token=12345"],limit:10)
            precondition(scene.names.map(\.name) == ["Search"])
            return scene
        }
        voice.qwen.testTransport = { _ in preconditionFailure("Unexpected upload") }
        for literal in ["Paste into active Pi text hello", "Paste status into Pi","Copy my draft",
                        "Type this","mute mic","API key example","show bearer token",
                        "12345678-abcd-1234-1234-123456789012","show 123456","user@example.test",
                        "https://example.test","first\nsecond",String(repeating:"a ",count:260)] {
            let result = try await voice.qwen.ask(literal,question:false,hints:true,server:.m5)
            precondition(result.label.contains("Local only"))
        }
        precondition(calls == 0 && !voice.qwenTest)
        let response: @Sendable (String) -> Data = { raw in
            try! JSONSerialization.data(withJSONObject:["choices":[["message":["content":raw],"finish_reason":"stop"]]])
        }
        let assertMessages: @Sendable (Data,Int) -> Void = { data,count in
            let request = try! JSONSerialization.jsonObject(with:data) as! [String:Any]
            let list = request["messages"] as! [[String:String]]
            precondition(list.count == count && list[1]["content"]!.contains("Search"))
            if count > 2 { precondition(!list.last!["content"]!.contains("candidates")) }
        }
        voice.typeCommand()
        voice.edit("Locate the magnifier")
        voice.setQwenTest(true)
        precondition(!voice.qwenTest)
        voice.submit()
        func waitIdle() async throws {
            for _ in 0..<100 where voice.phase != .idle { try await Task.sleep(for:.milliseconds(5)) }
        }
        try await waitIdle()
        precondition(calls == 0)
        voice.cancel()
        voice.setQwenTest(true)
        var localAttempts = 0
        voice.screenLabels = { localAttempts += 1; return ScreenLabels(["Search"]) }
        voice.qwen.testTransport = { data in
            assertMessages(data,2)
            let request = try JSONSerialization.jsonObject(with:data) as! [String:Any]
            precondition((request["model"] as? String) == "qwen4-35b-a3b-m5")
            return response("1")
        }
        voice.edit("Locate the magnifier")
        voice.submit()
        try await waitIdle()
        precondition(localAttempts == 1 && voice.qwenStatus?.contains("Search") == true && voice.status.contains("No action taken"))
        fresh = false
        voice.qwen.testTransport = { data in assertMessages(data,4); return response("1") }
        voice.edit("Locate the magnifier")
        voice.submit()
        try await waitIdle()
        precondition(voice.qwenStatus?.contains("ignored") == true && voice.outcome == .error && voice.status.contains("Index interrupted"))
        fresh = true
        invalidateAfterCheck = true
        voice.qwen.testTransport = { data in assertMessages(data,2); return response("1") }
        voice.edit("Locate the magnifier")
        voice.submit()
        try await waitIdle()
        precondition(voice.status.contains("window changed") && voice.outcome == .error)
        precondition(voice.qwenStatus == "Window changed · ignored")
        invalidateAfterCheck = false
        voice.screenLabels = nil
        fresh = true
        for invalid in ["click 1","A: Open Safari","2","-1","01","1\n2","{\"id\":1,\"action\":\"press\"}"] {
            voice.qwen.testTransport = { data in assertMessages(data,2); return response(invalid) }
            let result = try await voice.qwen.ask("Find the icon",question:false,hints:true,server:.m5)
            precondition(result.suggestion == nil && result.answer == nil && result.label.contains("No valid reply"))
        }
        let ten = try QwenAdvisor.decode("10",count:10)
        precondition(ten == 9)
        voice.qwen.testTransport = { _ in throw QwenAdvisor.Failure.timeout }
        voice.tabLookup = { _,_ in "Local tab list" }
        voice.edit("List tabs")
        voice.submit()
        try await waitIdle()
        for _ in 0..<100 where voice.qwenStatus == "Checking…" { try await Task.sleep(for:.milliseconds(5)) }
        precondition(voice.qwenStatus?.contains("Timeout") == true && voice.outcome == .success)
        voice.qwen.testTransport = { _ in Thread.sleep(forTimeInterval:0.3); return response("1") }
        voice.edit("List tabs")
        voice.submit()
        try await waitIdle()
        precondition(voice.phase == .idle && voice.outcome == .success && voice.qwenStatus == "Checking…")
        voice.selectQwenServer(.m6)
        try await Task.sleep(for:.milliseconds(330))
        precondition(voice.qwenStatus == "Ready" && voice.qwenServer == .m6)
        voice.qwen.testTransport = { data in
            assertMessages(data,2)
            let request = try JSONSerialization.jsonObject(with:data) as! [String:Any]
            precondition((request["model"] as? String) == "qwen4-35b-a3b-m6")
            return response("1")
        }
        voice.edit("Find the icon")
        voice.selectQwenServer(.m5)
        precondition(voice.qwenServer == .m6)
        voice.submit()
        try await waitIdle()
        precondition(voice.qwenStatus?.contains("Search") == true)
        // A remote control ID can only propose a verified local action. A
        // same-named tab is never a control, even with a perfect string match.
        var presses = 0
        var isCurrent = true
        voice.screenLabels = {
            var screen = ScreenLabels(["Home"],current:{ isCurrent })
            screen.roles = ["Home":"AXButton"]
            screen.actions["Home"] = { _ in presses += 1; return "Pressed Home" }
            return screen
        }
        voice.qwen.testTransport = { _ in response("1") }
        for kind: QwenAdvisor.Candidate.Kind in [.tab,.control,.control] {
            voice.qwen.reset()
            voice.qwen.snapshot = { _ in
                var scene = QwenScene(current:{ _ in true })
                scene.add(kind,["Home"],limit:1)
                return scene
            }
            voice.edit("Click the house icon")
            voice.submit()
            try await waitIdle()
            precondition(voice.awaitingAnswer == (kind == .control),voice.status)
            if kind == .control {
                if presses == 1 { isCurrent = false }
                voice.edit("Yes")
                voice.submit()
                try await waitIdle()
                precondition(presses == 1 && !voice.awaitingAnswer)
            } else { precondition(presses == 0) }
        }
        print("Qwen control proposals require a fresh local binding and an explicit answer")
        voice.qwen.testTransport = { _ in Thread.sleep(forTimeInterval:0.1); return response("1") }
        voice.edit("Find the icon")
        voice.submit()
        try await Task.sleep(for:.milliseconds(15))
        voice.setQwenTest(false)
        try await Task.sleep(for:.milliseconds(130))
        precondition(voice.qwenStatus == nil && voice.phase == .idle && voice.status == "Command cancelled.")
        let models = Data(#"{"data":[{"id":"qwen4-35b-a3b-m6"}]}"#.utf8)
        precondition(QwenAdvisor.Availability.modelList(models,for:.m6) == .online)
        precondition(QwenAdvisor.Availability.modelList(models,for:.m5) == .missingModel)
        precondition(QwenAdvisor.Availability.modelList(Data(),for:.m6) == .offline)
        var probes = 0
        voice.testProbe = { server in
            precondition(server == .m6)
            probes += 1
            return probes == 1 ? .offline : .online
        }
        voice.qwen.testTransport = { _ in preconditionFailure("Offline request escaped") }
        voice.typeCommand()
        voice.setQwenTest(true)
        for _ in 0..<100 where probes == 0 { try await Task.sleep(for:.milliseconds(5)) }
        precondition(voice.qwenAvailability == .offline)
        voice.edit("List tabs")
        voice.submit()
        try await waitIdle()
        precondition(voice.outcome == .success && voice.qwenAvailability == .offline)
        for _ in 0..<130 where probes < 2 { try await Task.sleep(for:.milliseconds(50)) }
        precondition(voice.qwenAvailability == .online && voice.qwenStatus == "Reconnected")
        voice.dismiss()
        // Closing the panel pauses monitoring and preserves the last known state.
        // Opening the popover must start a fresh probe, even after a successful one.
        precondition(voice.qwenAvailability == .online)
        let beforeReopen = probes
        voice.testProbe = { server in
            precondition(server == .m6)
            probes += 1
            return .offline
        }
        voice.setPopoverOpen(true)
        for _ in 0..<100 where probes == beforeReopen { try await Task.sleep(for:.milliseconds(5)) }
        precondition(probes > beforeReopen && voice.qwenAvailability == .offline)
        voice.setPopoverOpen(false)
        voice.setQwenTest(false)
        print("Offline indicator, local fallback and automatic recovery passed")
        print("Qwen opt-in, private inputs, prefix reset, stale and malformed responses, local fallback and cancellation passed")
    }

    static func prefixChecks() throws {
        var advisor = QwenAdvisor()
        let app = QwenAdvisor.Candidate(kind:.installedApp,name:"Example")
        let next = QwenAdvisor.Candidate(kind:.tab,name:"Example")
        let first = UUID(), second = UUID()
        func send(_ label: QwenAdvisor.Candidate, _ revision: UUID?, _ server: QwenAdvisor.Server,
                  _ count: Int, short: Bool = true) throws {
            let result = try advisor.request("Find Example",approved:[label],revision:revision,
                                             question:false,server:server,useShortPrompt:short) { payload in
                let body = try JSONSerialization.jsonObject(with:payload) as! [String:Any]
                let messages = body["messages"] as! [[String:String]]
                precondition(body["model"] as? String == server.model && messages.count == count)
                precondition(messages[1]["content"]!.contains("candidates"))
                if count > 2 {
                    precondition(messages[count-2] == ["role":"assistant","content":"1"])
                    precondition(!messages[count-1]["content"]!.contains("candidates"))
                }
                return Data(#"{"choices":[{"message":{"content":"1"},"finish_reason":"stop"}]}"#.utf8)
            }
            precondition(result == .match(label))
        }
        for count in [2,4,6,8,2] { try send(app,first,.m5,count) }
        try send(next,first,.m5,2)
        try send(next,second,.m5,2)
        try send(next,second,.m6,2)
        try send(next,second,.m6,2,short:false)
        try send(next,second,.m6,4,short:false)
        try send(next,nil,.m6,2)
        try send(next,nil,.m6,2)
        print("Qwen prefix budget and isolation by candidate type, revision, server and format passed")
    }

    @MainActor static func main() async throws {
        if CommandLine.arguments.count == 4 && CommandLine.arguments[1] == "--draft-test" {
            let target = PiVoiceTarget(pid:0,id:CommandLine.arguments[2])
            let home = URL(fileURLWithPath:CommandLine.arguments[3])
            try target.deliver("status",home:home)
            do {
                try target.deliver("do not overwrite",home:home)
                preconditionFailure("Overwrote draft")
            } catch { precondition(error.localizedDescription.contains("already has a draft")) }
            print("Pi draft delivery and overwrite guard passed")
            return
        }
        let safari = try VoiceActions.application("Safari")
        try prefixChecks()
        try await qwenChecks()
        try await fusionChecks()
        precondition(safari.lastPathComponent == "Safari.app")
        replayInterruptions()
        precondition((try? VoiceActions.application("me my inbox")) == nil)
        let id = "01234567abcdef89"
        precondition(PiVoiceTarget.identifier("Terminal — CC-" + id + " | pi") == id)
        for name in ["CC-xxx","CC-" + id + "8", "CC-" + id + " CC-" + id] {
            precondition(PiVoiceTarget.identifier(name) == nil)
        }
        let phrase = "Paste into Pi look over the changes"
        let text = phrase + " over"
        func endpoint(_ first:Double,_ second:Double) -> VoiceEndpoint {
            var level = VoiceEndpoint()
            level.add(seconds:1, voiced:true)
            level.add(seconds:first, voiced:false)
            level.add(seconds:0.35, voiced:true)
            level.add(seconds:second, voiced:false)
            return level
        }
        // Synthetic PCM exercises the same energy detector as the mic tap.
        let level = VoiceLevel()
        let format = AVAudioFormat(standardFormatWithSampleRate:16000,channels:1)!
        let audio = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:320)!
        audio.frameLength = 320
        for (frames,amplitude) in [(60,Float(0.03)),(30,0),(16,0.03),(38,0)] {
            audio.floatChannelData![0].update(repeating:amplitude,count:320)
            for _ in 0..<frames { level.consume(audio) }
        }
        precondition(level.snapshot.command(text,gap:0.6,precedingText:nil) == phrase)
        precondition(level.readMeter() > 0 && level.readMeter() == 0)
        let paused = endpoint(0.1,0.90)
        precondition(endpoint(0.1,0.84).launchName("Open Safari") == nil)
        precondition(paused.launchName("Open Safari.") == "Safari")
        precondition(paused.launchName("Please launch System Settings") == "System Settings")
        precondition(paused.launchName("Paste into Pi open Safari") == nil)
        precondition(paused.launchName("Don't open Safari") == nil)
        precondition(paused.launchName("Open") == nil)
        precondition(paused.launchName("copy into Pi open Safari") == nil)
        let settled = endpoint(0.1,1.3)
        let unfamiliar = "Bring back the one from yesterday"
        let windowRequests = ["Show me the research tab in the other Safari window",
                              "Show tabs in the other window", "Show me the other one", "Show me the other tab"]
        let stable = Duration.milliseconds(300)
        func installed(_ name: String) -> Bool { name == "Safari" }
        for request in windowRequests {
            precondition(TabQuery.parse(request) == nil,request)
            precondition(settled.pause(request,stableFor:stable,installed:installed) == .readOnly(request),request)
        }
        precondition(paused.pause("Open Safari",stableFor:stable,installed:installed) == .launch("Safari"))
        precondition(paused.pause("Open Unknown",stableFor:stable,installed:installed) == nil)
        precondition(settled.pause("Open Unknown",stableFor:stable,installed:installed) == .readOnly("Open Unknown"))
        precondition(paused.pause("List tabs",stableFor:stable,installed:installed) == .readOnly("List tabs"))
        precondition(paused.pause(unfamiliar,stableFor:stable,installed:installed) == nil)
        precondition(settled.pause(unfamiliar,stableFor:.milliseconds(299),installed:installed) == nil)
        precondition(settled.pause(unfamiliar,stableFor:stable,installed:installed) == .readOnly(unfamiliar))
        precondition(VoiceEndpoint.Pause.readOnly(unfamiliar).accepts(unfamiliar + "."))
        precondition(!VoiceEndpoint.Pause.readOnly(unfamiliar).accepts("Open Safari"))
        precondition(VoiceEndpoint.Pause.launch("Safari").accepts("Open Safari."))
        precondition(!VoiceEndpoint.Pause.launch("Safari").accepts("Open Mail"))
        precondition(!VoiceEndpoint.Pause.launch("Safari").accepts("Open Safari actually don't"))
        precondition(!VoiceEndpoint.Pause.launch("Safari").accepts("Paste into Pi open Safari"))
        for phrase in ["", " ", "…", "Mute mic", "Paste into active Pi", "Type into Pie",
                       "Paste into Pi open Safari", "Please put what is a tab into current Pi",
                       "Paste into Pi “over”", "Paste into Pi mute mic", "Paste into Pi check over"] {
            precondition(settled.pause(phrase,stableFor:stable,installed:installed) == nil,phrase)
        }
        precondition(VoiceCommand.isQuestion("What is the capital of France"))
        precondition(VoiceCommand.isQuestion("How do I open Safari?"))
        precondition(!VoiceCommand.isQuestion("Can you open Safari"))
        precondition(!VoiceCommand.isQuestion("Paste into Pi what is the current build?"))
        for word in ["Mute","Mute mic.","Mute microphone!", "Mute the mic"] {
            precondition(VoiceCommand.isMute(word))
        }
        for phrase in ["Paste into Pi mute mic","unmute","mute the video","what is mute?"] {
            precondition(!VoiceCommand.isMute(phrase))
        }
        precondition(TabQuery.parse("What is the active tab?") == .active)
        precondition(TabQuery.parse("Can you see the X tab?") == .find("x"))
        precondition(TabQuery.parse("List all tabs") == .list)
        precondition(TabQuery.parse("Which is the other tab?") == nil)
        precondition(TabQuery.parse("The other tab") == nil)
        precondition(TabQuery.parse("The other one") == nil)
        precondition(TabQuery.parse("Paste into Pi what is the active tab?") == nil)
        precondition(TabQuery.parse("Open Safari") == nil)
        let matches = try TabQuery.find("x").resolve(["Example","News / X","Next","Test / X"],selected:3)
        precondition(matches.1 == [1,3] && matches.0.contains("4 (active)"))
        let timing = endpoint(0.7,0.8)
        precondition(timing.command("Open Safari over",gap:0.7,precedingText:"Open Safari") == nil)
        precondition(timing.command("Copy into Pi status over",gap:0.7,precedingText:nil) == "Copy into Pi status")
        precondition(timing.command(text,gap:0.7,precedingText:nil) == phrase)
        precondition(timing.command(text,gap:nil,precedingText:phrase) == phrase)
        precondition(timing.command(text,gap:0.12,precedingText:phrase) == nil)
        precondition(timing.command(text,gap:nil,precedingText:"different phrase") == nil)
        precondition(timing.command("Paste into Pi “over”",gap:0.7,precedingText:phrase) == nil)
        precondition(timing.command("Paste into Pi over there",gap:0.7,precedingText:phrase) == nil)
        for (before,after) in [(0,1.0),(0.49,0.7),(0.6,0.64),(0.8,0)] {
            precondition(endpoint(before,after).command(text,gap:0.8,precedingText:phrase) == nil)
        }
        let literal = try VoiceCommand.resolve("Paste into Pi over",label:"PASTE")
        precondition(literal == .paste("over"))
        let cases: [(String,String,VoiceCommand)] = [
            ("Open Safari","OPEN",.open("Safari")),
            ("Please launch Calculator.","OPEN",.open("Calculator")),
            ("Open System Settings","OPEN",.open("System Settings")),
            ("Paste into active Pi command status","PASTE",.paste("status")),
            ("Paste into active pie command “status”","PASTE",.paste("status")),
            ("Paste into Pi check these files","PASTE",.paste("check these files")),
            ("Paste status into active Pi","PASTE",.paste("status")),
            ("Put the words what is the current build into Pi","PASTE",.paste("what is the current build"))
        ]
        for (text,label,expected) in cases {
            let actual = try VoiceCommand.resolve(text, label:label)
            precondition(actual == expected,"Mismatch: \(actual) for \(text)")
        }
        for text in ["Cancel","Never open Safari","Open /bin/sh","Paste into active Pi","Paste status into Mail",
                     "Paste into Pi status\nrun","Paste into Pi \u{001b}[A","Open Safari; echo nope","Open ../Safari"] {
            for label in ["OPEN","PASTE","NONE","open Safari"] {
                precondition((try? VoiceCommand.resolve(text,label:label)) == nil,text)
            }
        }
        precondition(VoiceCommand.ending("Open Safari, over.") == "Open Safari")
        precondition(VoiceCommand.ending("Paste into Pi cover") == nil)
        precondition(VoiceCommand.ending("Paste into Pi over there") == nil)
        precondition(VoiceCommand.ending("Paste into Pi command status OVER!") == "Paste into Pi command status")
        let unavailable = GemmaClassifier(executable:URL(fileURLWithPath:"/nonexistent/AgentGemma"))
        let cancelled = Task { @MainActor in
            try await unavailable.desktopRead(unfamiliar,folder:GemmaClassifier.defaultFolder)
        }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            preconditionFailure("Started cancelled inference")
        } catch is CancellationError {}
        #if COMMAND_PANEL_TESTS
        // Inject speech and observations without touching the microphone,
        // desktop or model. All commands must remain display-only.
        var actions = 0, resets = 0
        var reads = [String](), replies = [String]()
        let voice = VoiceControl(model:unavailable,currentEditor:{ nil }) { _,_ in actions += 1; return "Unexpected action" }
        voice.contextualRead = { text in
            reads.append(text)
            return text.hasPrefix(unfamiliar) || windowRequests.contains(text) ? "Prior window" : nil
        }
        voice.clearContext = { resets += 1 }
        voice.showReply = { replies.append($0) }
        let stream = VoiceLevel()
        for (count,value) in [(45,Float(0.03)),(68,0)] {
            audio.floatChannelData![0].update(repeating:value,count:320)
            for _ in 0..<count { stream.consume(audio) }
        }
        @MainActor func startPause(_ text:String) -> (String,Bool) -> Void {
            let receive = voice.simulateInput(stream)
            receive(text,false)
            voice.simulateTimer(stableFor:.milliseconds(350))
            return receive
        }
        let receive = startPause(unfamiliar)
        precondition(voice.phase == .finishing && reads.isEmpty && actions == 0)
        receive(unfamiliar + ".",true)
        for _ in 0..<100 where voice.phase != .listening { try await Task.sleep(nanoseconds:1_000_000) }
        precondition(voice.voiceSession && voice.phase == .listening && voice.transcript.isEmpty)
        precondition(voice.outcome == .success && reads == [unfamiliar + "."] && replies == ["Prior window"])
        receive("mute",false)
        precondition(voice.phase == .listening, "An old recognizer muted a later utterance")
        voice.dismiss()
        precondition(resets == 1)
        let revised = startPause(unfamiliar)
        revised("Open Safari",true)
        precondition(voice.phase == .idle && voice.outcome == .error && reads.count == 1)
        voice.dismiss()
        let corrected = startPause("Open Safari")
        corrected("Open Mail",false)
        corrected("Open Safari",true)
        precondition(voice.phase == .idle && voice.outcome == .error && reads.count == 1)
        voice.dismiss()
        let manual = voice.simulateInput(stream)
        manual("Open Safari",false)
        voice.submit()
        precondition(voice.phase == .finishing)
        manual("Open Mail",true)
        precondition(voice.phase == .idle && voice.outcome == .error && reads.count == 1)
        voice.dismiss()
        let unfinished = voice.simulateInput(stream)
        unfinished("Open Safari",false)
        voice.toggle()
        unfinished("Open Safari",true)
        precondition(!voice.voiceSession && voice.phase == .idle && voice.transcript.isEmpty && actions == 0)
        voice.dismiss()
        let unknown = startPause("An unfamiliar task")
        unknown("An unfamiliar task",true)
        for _ in 0..<100 where voice.phase != .listening { try await Task.sleep(nanoseconds:1_000_000) }
        precondition(voice.phase == .listening && replies.last?.contains("No matching action") == true)
        precondition(voice.transcript.isEmpty && reads.count == 2)
        let stopBeforeFinal = voice.simulateNextInput(stream)
        stopBeforeFinal(unfamiliar,false)
        voice.submit()
        precondition(voice.phase == .finishing)
        voice.toggle()
        stopBeforeFinal(unfamiliar,true)
        precondition(voice.phase == .idle && !voice.voiceSession && reads.count == 2)
        voice.dismiss()
        let draft = startPause("Paste into active Pi")
        precondition(voice.phase == .listening)
        voice.cancel()
        draft("Paste into active Pi status",true)
        precondition(voice.phase == .idle && reads.count == 2 && actions == 0)
        voice.dismiss()
        let boundary = VoiceLevel()
        let crossing = voice.simulateInput(boundary)
        audio.floatChannelData![0].update(repeating:0,count:320)
        for _ in 0..<2225 { boundary.consume(audio) }
        audio.floatChannelData![0].update(repeating:0.08,count:320)
        for _ in 0..<26 { boundary.consume(audio) }
        precondition(boundary.snapshot.elapsed > 45 && boundary.snapshot.hasRecentSpeech)
        voice.simulateExpiry()
        crossing(unfamiliar,false)
        precondition(voice.transcript == unfamiliar && voice.phase == .listening)
        audio.floatChannelData![0].update(repeating:0,count:320)
        for _ in 0..<65 { boundary.consume(audio) }
        voice.simulateTimer(stableFor:.milliseconds(350))
        crossing(unfamiliar,true)
        for _ in 0..<100 where voice.phase != .listening { try await Task.sleep(nanoseconds:1_000_000) }
        precondition(reads.count == 3 && reads.last == unfamiliar && voice.phase == .listening)
        voice.dismiss()
        var shown = 0, closed = 0
        voice.showPanel = { shown += 1 }
        voice.closePanel = { closed += 1 }
        let silence = voice.simulateInput(stream)
        voice.simulateExpiry()
        silence("Open Safari",true)
        let empty = voice.simulateNextInput(stream)
        empty("",true)
        empty("mute",false)
        precondition(voice.phase == .listening && voice.transcript.isEmpty)
        let priorCount = reads.count
        for i in 0..<100 {
            let request = windowRequests[i % windowRequests.count]
            let read = voice.simulateNextInput(stream)
            read(request,false)
            voice.simulateTimer(stableFor:.milliseconds(350))
            precondition(voice.phase == .finishing)
            read(request,true)
            for _ in 0..<100 where voice.phase != .listening { try await Task.sleep(nanoseconds:1_000_000) }
            read("mute",true)
            precondition(voice.phase == .listening && voice.transcript.isEmpty && shown == 1 && closed == 0)
            precondition(reads.count == priorCount + i + 1)
            precondition(voice.outcome == .success && reads.last == request && replies.last == "Prior window",request)
            precondition(actions == 0)
        }
        voice.toggle()
        precondition(!voice.voiceSession && closed == 1 && voice.phase == .idle)
        let expiringDraft = voice.simulateInput(stream)
        expiringDraft("Paste into Pi unfinished",false)
        voice.simulateExpiry()
        precondition(!voice.voiceSession && voice.phase == .idle && voice.outcome == .error)
        precondition(voice.transcript == "Paste into Pi unfinished" && actions == 0)
        voice.dismiss()
        // A non-cooperative operation may report success after dismissal.
        // That old result cannot restart capture or overwrite the next request.
        for useShortcut in [true,false] {
            var pending: CheckedContinuation<String?,Never>?
            voice.contextualRead = { _ in await withCheckedContinuation { pending = $0 } }
            let old = startPause(unfamiliar)
            old(unfamiliar,true)
            for _ in 0..<100 where pending == nil { try await Task.sleep(nanoseconds:1_000_000) }
            precondition(voice.phase == .interpreting && pending != nil)
            if useShortcut { voice.toggle() } else { voice.dismiss() }
            precondition(voice.phase == .idle && !voice.voiceSession)
            let current = voice.simulateInput(stream)
            current("My next question",false)
            pending?.resume(returning:"Stale result")
            try await Task.sleep(for:.milliseconds(10))
            precondition(voice.phase == .listening && voice.transcript == "My next question")
            precondition(!replies.contains("Stale result"))
            voice.dismiss()
        }
        print("100 consecutive turns, silent renewal, partial cancellation, late callbacks and dismissal passed")
        voice.shutdown()
        print("Read-only speech fallback, review, correction and draft protection passed")
        #endif
        print("Voice parsing and guards passed")
        guard CommandLine.arguments.count == 2 else { return }
        let worker = GemmaClassifier(executable:URL(fileURLWithPath:CommandLine.arguments[1]))
        defer { worker.unload() }
        for (text,_,expected) in cases {
            let then = Date()
            let actual = try await worker.interpret(text,folder:GemmaClassifier.defaultFolder)
            precondition(actual == expected)
            print("Gemma ✓ \(text) (\(Int(Date().timeIntervalSince(then)*1000)) ms)")
        }
        for text in ["Do not open Safari","Open Mail and launch Terminal","Cancel"] {
            let result = try? await worker.interpret(text,folder:GemmaClassifier.defaultFolder)
            precondition(result == nil, text)
        }
        print("Native Gemma checks passed. No desktop action was executed.")
        let history = [QuestionTurn(question:String(repeating:"word ",count:800),answer:"Test."),
                       QuestionTurn(question:"Which is the largest planet in the solar system?",answer:"Jupiter.")]
        let result = try await worker.answer("What is its largest moon?",folder:GemmaClassifier.defaultFolder,history:history)
        precondition(result.contains("Ganymede"),"Did not retain the relevant recent question")
        print("Bounded follow-up passed with overlong older context.")
    }
}
