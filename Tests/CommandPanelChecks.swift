import AppKit
import AVFAudio

@main
struct CommandPanelChecks {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let bundle = URL(fileURLWithPath:CommandLine.arguments[1])
        app.applicationIconImage = NSImage(contentsOf:bundle.appendingPathComponent("Contents/Resources/AppIcon.icns"))
        let classifier = GemmaClassifier(executable:bundle.appendingPathComponent("Contents/Helpers/AgentGemma"))
        var actions: [VoiceCommand] = []
        var activeEditor: PiVoiceTarget?
        var draftTarget: PiVoiceTarget?
        let voice = VoiceControl(model:classifier,currentEditor:{ activeEditor }) { command, target in
            actions.append(command)
            if case .paste = command { draftTarget = target }
            return "Test completed"
        }
        let suite = "panel-movement-" + UUID().uuidString
        let prefs = UserDefaults(suiteName:suite)!
        let panel = CommandPanel(voice:voice,preferences:prefs)
        panel.ignoresMouseEvents = true
        panel.reply.appearance = NSAppearance(named:.aqua)
        voice.showPanel = { [weak panel] in panel?.present() }
        Task { @MainActor [voice] in
            func wait(_ ms: UInt64 = 240) async { try? await Task.sleep(nanoseconds:ms*1_000_000) }
            @MainActor func check(_ value:Bool, _ message:String) {
                if !value { print("FAILED",message); voice.shutdown(); exit(1) }
            }
            @MainActor func snapshot(_ name:String, of window:NSPanel? = nil) {
                let view = (window ?? panel).contentView!
                let rep = view.bitmapImageRepForCachingDisplay(in:view.bounds)!
                view.cacheDisplay(in:view.bounds,to:rep)
                try! rep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"build/panel-"+name+".png"))
                print(name, view.frame.size, "key",(window ?? panel).isKeyWindow)
            }
            var reading = ReplyLifetime(Array(repeating:"word",count:30).joined(separator:" "))
            check(reading.remaining == 12 && ReplyLifetime("Opened Safari").remaining == 4,"reading time")
            reading.advance(10,hovering:true)
            check(reading.remaining == 12,"hover paused timer")
            reading.advance(12,hovering:false)
            check(reading.remaining == 0,"resumed timer")
            await wait(500)
            voice.typeCommand()
            for _ in 0..<40 where !panel.isVisible || !(panel.firstResponder is NSTextView) { await wait(50) }
            await wait(190)
            check(panel.isVisible && voice.phase == .idle && voice.transcript.isEmpty,
                  "muted when typing (visible \(panel.isVisible), phase \(voice.phase), length \(voice.transcript.count))")
            snapshot("muted")
            @MainActor func findGrip(_ view:NSView) -> NSView? {
                if view.identifier?.rawValue == "ANEMLL.commandGrip" { return view }
                for child in view.subviews { if let hit = findGrip(child) { return hit } }
                return nil
            }
            guard let grip = findGrip(panel.contentView!) else { print("Missing drag grip"); exit(1) }
            let origin = panel.frame.origin
            let start = grip.convert(NSPoint(x:grip.bounds.midX,y:grip.bounds.midY),to:nil)
            @MainActor func mouse(_ type:NSEvent.EventType,_ point:NSPoint) -> NSEvent {
                NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],timestamp:0,
                                   windowNumber:panel.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
            }
            grip.mouseDown(with:mouse(.leftMouseDown,start))
            grip.mouseDragged(with:mouse(.leftMouseDragged,NSPoint(x:start.x+64,y:start.y-48)))
            grip.mouseUp(with:mouse(.leftMouseUp,start))
            check(panel.frame.origin == NSPoint(x:origin.x+64,y:origin.y-48),"drag moved command panel")
            let moved = panel.frame
            voice.dismiss()
            voice.typeCommand()
            await wait(250)
            check(panel.frame == moved,"reopen remembered drag")
            let small = NSRect(x:-1440,y:40,width:1440,height:860)
            let inside = CommandPanel.placement(NSPoint(x:-1450,y:10),size:NSSize(width:376,height:185),in:small)
            check(small.contains(inside),"clamps on secondary display")
            guard let editor = panel.firstResponder as? NSTextView else {
                print("No text focus", String(describing:panel.firstResponder)); exit(1)
            }
            editor.insertText("Open Safari",replacementRange:NSRange(location:NSNotFound,length:0))
            await wait()
            snapshot("typed")
            check(voice.transcript == "Open Safari","typing")
            editor.insertNewline(nil)
            for _ in 0..<900 where actions.isEmpty && voice.outcome != .error { await wait(100) }
            check(actions == [.open("Safari")],"Return + installed app " + voice.status)
            await wait(2800)
            snapshot("complete")
            check(panel.isVisible && voice.outcome == .success && voice.transcript.isEmpty &&
                  voice.phase == .idle && !panel.isKeyWindow,"stay open, muted, without taking app focus")
            check(panel.reply.isVisible && panel.reply.ignoresMouseEvents && !panel.reply.isKeyWindow,"reply is separate")
            await wait(1650)
            check(panel.isVisible && !panel.reply.isVisible,"only the reply expires")
            voice.edit("What is the capital of France?")
            voice.submit()
            for _ in 0..<50 where voice.phase != .idle { await wait(100) }
            await wait(100)
            let answer = panel.reply.contentView?.subviews.first as? NSTextField
            check(answer?.textColor == .white,"dark bubble in light appearance")
            check(panel.reply.isVisible && answer?.stringValue.contains("Paris") == true &&
                  actions.count == 1, "question is display-only")
            snapshot("answer",of:panel.reply)
            voice.typeCommand()
            await wait()
            check(panel.isKeyWindow && panel.firstResponder is NSTextView,"refocus after success")
            voice.edit("Open Calendar")
            voice.typeCommand()
            check(voice.transcript == "Open Calendar","refocus kept draft")
            voice.dismiss()
            let level = VoiceLevel()
            let format = AVAudioFormat(standardFormatWithSampleRate:16000,channels:1)!
            let pcm = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:320)!
            pcm.frameLength = 320
            func audio(_ value: Float, _ frames:Int) {
                pcm.floatChannelData![0].update(repeating:value,count:320)
                for _ in 0..<frames { level.consume(pcm) }
            }
            audio(0.12,45)
            let receive = voice.simulateInput(level)
            await wait()
            snapshot("listening")
            check(panel.frame.height >= 100,"clipped listening badge")
            receive("Open Safari",false)
            await wait(350)
            snapshot("speech")
            check(abs(panel.frame.midX-moved.midX) <= 1 && panel.frame.maxY == moved.maxY,"resize kept drag anchor")
            check(panel.frame.height > 145 && panel.frame.width >= 370,"clipped transcript")
            audio(0,44)
            voice.simulateTimer()
            check(voice.phase == .finishing,"automatic pause detection")
            receive("Open Safari.",true)
            await wait(500)
            check(actions == [.open("Safari"),.open("Safari")],"automatic launch " + voice.status)
            check(panel.isVisible && voice.phase == .listening && !panel.isKeyWindow &&
                  voice.transcript.isEmpty && panel.reply.isVisible,"listen again without stealing focus or hiding the reply")
            snapshot("continuous")
            receive("mute",true)
            let followup = voice.simulateNextInput(level)
            followup("What is the capital of France?",false)
            voice.submit()
            followup("What is the capital of France?",true)
            for _ in 0..<100 where voice.phase == .interpreting { await wait(50) }
            await wait(200)
            let nextAnswer = panel.reply.contentView?.subviews.first as? NSTextField
            check(nextAnswer?.stringValue.contains("Paris") == true && voice.phase == .listening &&
                  !panel.isKeyWindow, "continuous question and reply")
            var confirmed = 0
            voice.tabLookup = { [weak voice] _,_ in
                voice?.offerTab("Research",undo:false) { confirmed += 1; return "Selected" }
                return "Overview and Research"
            }
            activeEditor = PiVoiceTarget(pid:77,id:"0123456789abcdef")
            let query = voice.simulateNextInput(level)
            query("List tabs",false)
            voice.submit()
            query("List tabs",true)
            await wait(200)
            check(voice.phase == .listening && voice.tabChoice != nil && !panel.isKeyWindow,
                  "confirmation survives continuous listening")
            snapshot("continuous-switch")
            let choice = voice.tabChoice!.id
            voice.chooseTab(choice)
            voice.chooseTab(choice)
            await wait(200)
            check(confirmed == 1 && voice.phase == .listening && !panel.isKeyWindow, "resume after confirmation")
            let secondDraft = voice.simulateNextInput(level)
            secondDraft("Paste into Pi status",false)
            voice.submit()
            secondDraft("Paste into Pi status",true)
            for _ in 0..<100 where voice.phase == .interpreting { await wait(50) }
            check(voice.phase == .listening && actions.last == .paste("status") && actions.count == 3 &&
                  draftTarget == activeEditor && !panel.isKeyWindow,"fresh editor and continued listening after Pi draft")
            voice.toggle()
            await wait()
            check(!voice.voiceSession && !panel.isVisible && !panel.reply.isVisible,"shortcut ends continuous session")
            let revise = voice.simulateInput(level)
            revise("Open Safari",false)
            await wait(350)
            voice.simulateTimer()
            revise("Open Mail",true)
            await wait()
            snapshot("review")
            check(voice.outcome == .error && actions.count == 3,"revised name must require review")
            voice.dismiss()
            let dictate = voice.simulateInput(level)
            dictate("Paste into Pi open Safari",false)
            await wait(350)
            voice.simulateTimer()
            check(voice.phase == .listening,"dictation must wait")
            panel.cancelOperation(nil)
            dictate("Open Safari",true)
            await wait()
            check(panel.isVisible && voice.phase == .idle && actions.count == 3,"Escape and late callback")
            panel.reply.appearance = NSAppearance(named:.darkAqua)
            let mute = voice.simulateInput(level)
            mute("Mute mic",false)
            mute("Open Safari",true)
            await wait()
            check(voice.phase == .idle && panel.isVisible && voice.transcript.isEmpty && actions.count == 3,
                  "mute stops immediately and invalidates late results")
            snapshot("muted-reply",of:panel.reply)
            check((panel.reply.contentView?.subviews.first as? NSTextField)?.textColor == .black,"light bubble in dark appearance")
            var switches = 0
            voice.offerTab("Research", undo:false) { switches += 1; return "Selected" }
            await wait()
            check(voice.tabChoice != nil && panel.frame.height > 70,"switch choice missing")
            snapshot("switch")
            let oldChoice = voice.tabChoice!.id
            voice.submit()
            check(switches == 0, "Return must not confirm a switch")
            voice.offerTab("Notes",undo:false) { switches += 1; return "Selected" }
            let valid = voice.tabChoice!.id
            voice.chooseTab(oldChoice)
            check(voice.tabChoice?.id == valid && switches == 0,"stale switch accepted")
            voice.chooseTab(valid)
            voice.chooseTab(valid)
            await wait()
            check(voice.tabChoice == nil && switches == 1 && !panel.isKeyWindow, "confirmed switch was not single-use")
            voice.offerTab("Research",undo:true) { switches += 1; return "Restored" }
            let inverse = voice.tabChoice!.id
            voice.cancel()
            voice.chooseTab(inverse)
            check(voice.tabChoice == nil && switches == 1, "cancelled inverse executed")
            voice.dismiss()
            check(!panel.isVisible && !panel.reply.isVisible,"explicit dismissal")
            if CommandLine.arguments.contains("--qwen-live") || CommandLine.arguments.contains("--qwen-local") {
                // Production panel and SSH. Only the speech callback, labels
                // and action sink are fixtures. No real microphone or input.
                let rev = UUID()
                voice.qwen.snapshot = { _ in
                    var scene = QwenScene(revision:rev)
                    scene.add(.runningApp,["Safari"],limit:1)
                    scene.add(.tab,["Vanch Ye","Forge Research"],limit:2)
                    scene.add(.terminalTool,["mactop"],limit:1)
                    return scene
                }
                let server: QwenAdvisor.Server = CommandLine.arguments.contains("--qwen-local") ? .m5 : .m6
                voice.selectQwenServer(server)
                voice.setQwenTest(true)
                voice.typeCommand()
                await wait()
                snapshot("qwen-ready")
                @MainActor func finished(_ expected: String) async {
                    for _ in 0..<160 where voice.phase == .interpreting { await wait(50) }
                    for _ in 0..<160 where voice.qwenStatus == "Checking…" { await wait(50) }
                    await wait(100)
                    print("Panel Qwen",voice.qwenServer.rawValue,voice.qwenStatus ?? "disabled",voice.phase)
                    fflush(stdout)
                    check(voice.qwenStatus?.localizedCaseInsensitiveContains(expected) == true,
                          "expected Qwen \(expected): \(voice.qwenStatus ?? "-")")
                }
                voice.edit("Find the Matoian system monitor")
                voice.submit()
                await finished("mactop")
                check(voice.outcome == .success && actions.count == 3,"unknown target must stay advisory")
                snapshot("qwen-suggestion")
                let spoken = voice.simulateInput(level)
                let start = ContinuousClock.now
                spoken("Open Safari",false)
                voice.submit()
                spoken("Open Safari",true)
                for _ in 0..<160 where voice.phase == .interpreting { await wait(10) }
                print("Local dispatch and rearm",start.duration(to:.now),"remote",voice.qwenStatus ?? "off")
                await finished("Safari")
                check(voice.phase == .listening && actions.count == 4 && actions.last == .open("Safari"),
                      "Qwen + local validation + continuous listening")
                snapshot("qwen-live")
                let ask = voice.simulateNextInput(level)
                ask("What is the capital of France?",false)
                voice.submit()
                ask("What is the capital of France?",true)
                await finished("Answer")
                let qwenAnswer = panel.reply.contentView?.subviews.first as? NSTextField
                check(qwenAnswer?.stringValue.contains("Paris") == true && actions.count == 4,"Qwen answer")
                snapshot("qwen-answer",of:panel.reply)
                voice.setQwenTest(false)
                check(!voice.qwenTest && voice.phase == .idle,"panel opt out")
                voice.dismiss()
            }
            voice.shutdown()
            prefs.removePersistentDomain(forName:suite)
            print("Panel checks passed with simulated input and stubbed desktop actions.")
            exit(0)
        }
        app.run()
    }
}
