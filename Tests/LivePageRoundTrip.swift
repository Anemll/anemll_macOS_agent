import AppKit
import AVFAudio

/// Opt-in live smoke check, restricted to the public issue and project that
/// prompted the report. This is the only site-specific part of the test.
@main @MainActor
struct LivePageRoundTrip {
    static func back(_ root:AXUIElement) -> AXUIElement? {
        func attr(_ node:AXUIElement,_ key:String) -> AnyObject? {
            var value:CFTypeRef?
            AXUIElementCopyAttributeValue(node,key as CFString,&value)
            return value
        }
        var queue = [root], i = 0, buttons = [AXUIElement]()
        while i < queue.count && i < 150 {
            let node = queue[i]
            i += 1
            let role = attr(node,"AXRole") as? String ?? ""
            if ["AXWebArea","AXTextField","AXTextArea","AXTabGroup"].contains(role) { continue }
            if role == "AXButton", attr(node,"AXIdentifier") as? String == "BackButton",
               attr(node,"AXDescription") as? String == "Go back" { buttons.append(node) }
            queue.append(contentsOf:(attr(node,"AXChildren") as? [AXUIElement] ?? []).prefix(32))
        }
        return buttons.count == 1 ? buttons[0] : nil
    }

    static func offline() {
        for request in ["switch to Project tab in Safari browser","switch to Project tab is in Safari","switch to Project tap in Safari"] {
            let input = TabIntent.repair(request,recent:false) ?? request
            let intent = TabIntent.parse(input,apps:["Safari"],recent:false)
            precondition(intent?.goal == .named("project") && intent?.owner == "safari" && intent?.select == true)
        }
        precondition((try? DesktopRead.validateScope(request:"switch to Project tab in Safari browser",appName:"Safari")) != nil)
        precondition((try? DesktopRead.validateScope(request:"switch to Project tab in Safari browser",appName:"Mail")) == nil)
        let fixture = AgentPointer.AXIdentity(AXUIElementCreateApplication(getpid()))
        let base = URL(string:"https://example.org/labs/spring-report/discussion/9")!
        let id = AgentPointer.DocumentID(window:fixture,surface:.init(id:1,pid:1),area:fixture,address:base)
        func link(_ name:String,_ path:String) -> AgentPointer.DocumentLink {
            .init(identity:fixture,name:name,destination:URL(string:path,relativeTo:base)!.absoluteURL,
                  position:.window(id:1,pid:1,offset:CGPoint(x:100,y:100)))
        }
        let links = [link("Home","/"),link("Labs","/labs"),link("spring-report","/labs/spring-report"),
                     link("Overview","/labs/spring-report"),link("Notes","/notes"),link("Notes","/other")]
        let doc = AgentPointer.Document(id:id,title:"Questions · Labs / Spring Report",links:links,partial:false,excerpt:"")
        for input in ["Go to the main page of Spring Report","Where is the Spring Report homepage?",
                      "Click the Overview link","Go to the project root","Go to the main page"] {
            precondition(PageRequest.parse(input)?.matches(in:doc).map(\.destination) == [links[2].destination],input)
        }
        let absent = PageRequest.parse("Open YouTube")
        precondition(absent?.needsNamedDestination == true && absent?.matches(in:doc).isEmpty == true)
        precondition(PageRequest.parse("Click the house icon")?.needsNamedDestination == false)
        let indirect = "There is only one active website in Safari, there is Home button there, click on that"
        let home = PageRequest.parse(indirect)
        precondition(home?.target == "home" && home?.kind == .navigate && home?.confirmOnly == true)
        precondition(home?.matches(in:doc).map(\.name) == ["Home"])
        precondition(PageRequest.parse("Click on Home")?.matches(in:doc).map(\.name) == ["Home"])
        precondition(PageRequest.parse("There is a Home button, don't click on that")?.kind != .navigate)
        precondition(TabIntent.parse("2",apps:[],recent:true)?.goal == .position(2))
        precondition(TabIntent.parse("2",apps:[],recent:false) == nil)
        precondition(PageRequest.parse("Click Notes")?.matches(in:doc).count == 2)
        precondition(PageRequest.parse("Tell me what you see on 45 bit app")?.kind == .overview)
        for input in ["okay, analyze content of the screen","Analyze screen","What do you see?",
                      "Analyze the whole screen", "Summarize what's on both displays"] {
            precondition(PageRequest.parse(input)?.kind == .screen,input)
        }
        precondition(PageRequest.parse("Analyze this window")?.kind == .window)
        precondition(PageRequest.parse("Analyze this page")?.kind == .question)
        for input in ["Do not analyze the screen","Switch to the screen tab","Open Screen Sharing",
                      "Read this page","Paste into active Pi analyze screen","How many tabs are open?"] {
            precondition(PageRequest.parse(input)?.kind != .screen,input)
        }
        let full = CGRect(x:-1000,y:80,width:1000,height:600)
        let regions = [DisplayReading.Region(id:1,app:"Notes",bounds:CGRect(x:-1000,y:80,width:600,height:600)),
                       DisplayReading.Region(id:2,app:"Browser",bounds:full),
                       DisplayReading.Region(id:3,app:"Covered",bounds:full)]
        let sample = DisplayReading.group(display:2,bounds:full,windows:regions,lines:[
            .init(text:"Project notes",x:5,y:10,w:100,h:18,confidence:1),
            .init(text:"Report",x:750,y:30,w:100,h:18,confidence:1),
            .init(text:"password 424242",x:5,y:30,w:130,h:18,confidence:1)
        ],request:"What is on the screen?")
        let summary = DisplayReading.evidence([sample])
        precondition(sample.lines == 2 && summary.contains("Notes (left): Project notes") &&
                     summary.contains("Browser (right): Report") && !summary.contains("Covered") && !summary.contains("424242"))
        for request in ["scroll down","Scroll the window down","Please scroll down a little","Can you scroll down?",
                        "You should know what I'm asking. I ask you to scroll down in the window we currently see on the screen of the web browser."] {
            precondition(ScrollRequest.parse(request)?.down == true,request)
        }
        for request in ["Don't scroll down","You don't know how to scroll down?","Scroll down in the other window",
                        "How do I scroll down?","Scroll up and then down","If I ask you to scroll down","Click scroll down",
                        "Scroll down in Terminal","You have command to scroll down for window"] {
            precondition(ScrollRequest.parse(request) == nil,request)
        }
        precondition(PageRequest.parse("Yes, so I ask you to go there")?.kind == .follow)
        precondition(PageRequest.parse("yes it's not a tab it's link on the website page")?.kind == .correction)
        for input in ["Don't click the Overview link","Click Notes if available","Paste into active Pi click Overview",
                      "Click Notes and send","Switch to tab two","I said ‘click Overview’","Click Notes or Overview",
                      "Can you click the Overview link?", "click the Delete link", "Do not go there"] {
            let kind = PageRequest.parse(input)?.kind
            precondition(kind != .navigate && kind != .follow,input)
        }
        precondition(!AgentPointer.safeNavigation(from:base,to:base))
        precondition(AgentPointer.safeNavigation(from:base,to:base,allowReselect:true))
        let unsafe = URL(string:"https://example.org/logout")!
        precondition(!AgentPointer.safeNavigation(from:unsafe,to:unsafe,allowReselect:true))
        for bad in ["http://example.org/","https://other.org/labs","https://user@example.org/",
                    "https://example.org/action?delete=1","https://example.org:8443/labs","https://example.org/logout",
                    "https://example.org/projects/delete/3","https://example.org/confirm","file:///tmp/anything"] {
            precondition(!AgentPointer.safeNavigation(from:base,to:URL(string:bad)!),bad)
        }
        let person = link("Mario Zechner","/user")
        for spoken in ["Mario Zetcher","Mario Zegner","Jordan Becken"] {
            let request = PageRequest.parse("Click on "+spoken)!
            let candidates = [person,link("Jordan Becker","/other")]
            precondition(request.nearMatches(candidates).count == 1,spoken)
        }
        for phrase in ["I said click on notifications","okay, analyze webpage content, find Mario, click on that",
                       "Click on Mario, there is only Mario on the webpage"] {
            let parsed = PageRequest.parse(phrase)
            precondition(parsed?.kind == .navigate && parsed?.confirmOnly == true,phrase)
        }
        precondition(PageRequest.parse("OK can you see Mario Zechner?")?.target == "mario zechner")
        precondition(PageRequest.parse("point mouse there")?.kind == .point)
        for phrase in ["what's visible?", "analyze what you see"] {
            precondition(PageRequest.parse(phrase)?.kind == .screen, phrase)
        }
        for phrase in ["Finally, now scroll down","scroll down middle, main content","okay, good, scroll down more"] {
            precondition(ScrollRequest.parse(phrase)?.down == true,phrase)
        }
        print("Transcript replay passed for scroll variants, repeat requests, point, screen and approximate names")
        let scene = PanelDesktopScene()
        let world = scene.world
        let desktop = DesktopWorldStore.classifyDisplays([(1,CGRect(x:0,y:0,width:1000,height:600),true),(2,full,false)])
        func mockWindow(_ id:CGWindowID, _ x:Double) -> DesktopWorldModel.RawWindow {
            .init(id:id,pid:65000,appName:"Editor",title:"Sample",bounds:CGRect(x:x,y:120,width:500,height:350))
        }
        let a = mockWindow(351,-320), b = mockWindow(356,150)
        func reconcile(_ current:[DesktopWorldModel.RawWindow],_ all:[DesktopWorldModel.RawWindow],now:ContinuousClock.Instant = .now) {
            world.reconcile(onScreen:current,all:all,displays:desktop,runningApps:[(65000,"Editor",nil,false)],
                            frontPID:65000,installedApps:[],terminalTools:[],now:now)
        }
        reconcile([a,b],[a,b])
        precondition(world.model.apps[65000]?.windows[351]?.displayID == 2 && world.model.apps[65000]?.windows[356]?.displayID == 1)
        world.recordTabs(pid:65000,windowID:a.id,titles:["Overview","Weekly Rollup"],activeIndex:0,partial:false)
        let remembered = world.model.apps[65000]!.windows[351]!
        let cover = mockWindow(357,-320)
        reconcile([b,a],[a,b])
        precondition(world.model.apps[65000]?.windows[351]?.visibility == .partlyCovered)
        reconcile([cover,a],[a,cover])
        precondition(world.model.apps[65000]?.windows[351]?.visibility == .covered)
        world.recordTabs(pid:65000,windowID:a.id,titles:["Unseen"],activeIndex:0,partial:false)
        reconcile([a,b],[a,b])
        reconcile([a,b],[a,b])
        let exposed = world.model.apps[65000]!.windows[351]!
        precondition(!exposed.canActDirectly && exposed.freshness == .remembered)
        precondition(exposed.observedAt == remembered.observedAt && exposed.tabs?.observedAt == remembered.tabs?.observedAt)
        precondition(exposed.tabs?.titles == remembered.tabs?.titles)
        let epoch = world.model.currentSpaceEpoch
        world.recordControls(pid:65000,windowID:a.id,count:2,reasons:[])
        precondition(world.model.apps[65000]?.windows[351]?.tabKnowledge(in:epoch,watched:true) == .remembered)
        world.recordTabs(pid:65000,windowID:a.id,titles:["Changed","Weekly Rollup"],activeIndex:0,partial:false)
        precondition(world.model.apps[65000]?.windows[351]?.tabKnowledge(in:epoch,watched:true) == .live)
        print("Cover and reveal, hidden reads, unrelated reads and fresh replacement passed")
        world.recordSpaceChange()
        reconcile([b],[a,b])
        precondition(world.model.currentSpaceEpoch == epoch+1 && world.model.offSpaceWindows.first?.tabs?.observedEpoch == epoch)
        precondition(scene.locate("weekly rollup")?.contains("off screen") == true)
        reconcile([b],[a,b],now:.now + .seconds(121))
        precondition(scene.locate("weekly rollup") == nil)
        reconcile([],[])
        precondition(world.model.allWindows.isEmpty)
        print("Two displays, Space changes, retained discovery, expiry and window removal passed")
        print("Generic navigation, aliases, questions, ambiguity, negation, follow-ups and destination guards passed")
    }

    static func main() async throws {
        let args = CommandLine.arguments
        offline()
        if Array(args.dropFirst()) == ["--offline"] { return }
        if args.count == 3 && args[1] == "--screen" {
            let model = GemmaClassifier(executable:URL(fileURLWithPath:args[2]))
            let voice = VoiceControl(model:model,whisper:nil,speechWorker:nil,labelWorker:nil,currentEditor:{nil}) { _,_ in
                throw VoiceFailure("Unexpected write")
            }
            let controller = PanelTabController(voice:voice,model:model)
            defer { controller.invalidate(); voice.shutdown() }
            guard !voice.qwenTest else { exit(2) }
            let original = NSWorkspace.shared.frontmostApplication
            let point = NSEvent.mouseLocation
            voice.typeCommand()
            // Exercise the full panel router. A store-only test will miss
            // inventory questions being diverted into screen capture.
            voice.edit("What displays are connected?")
            voice.submit()
            for _ in 0..<200 where voice.phase == .interpreting { try await Task.sleep(for:.milliseconds(10)) }
            guard voice.outcome == .success, voice.status.hasPrefix("\(NSScreen.screens.count) display") else {
                throw VoiceFailure("Display inventory was intercepted by another handler.")
            }
            print("Panel display count matches macOS")
            for text in ["okay, analyze content of the screen","What else is there?"] {
                let start = ContinuousClock.now
                voice.edit(text)
                voice.submit()
                for _ in 0..<1600 where voice.phase == .interpreting { try await Task.sleep(for:.milliseconds(10)) }
                let answer = voice.status
                print("Scope",answer.hasPrefix("Whole screen ·"),answer.hasPrefix("Previous screen ·"),
                      "analysis chars",answer.count,"elapsed",start.duration(to:.now))
                guard voice.phase == .idle, voice.outcome == .success,
                      answer.hasPrefix("Whole screen ·"),
                      !answer.contains("couldn’t verify"), voice.tabChoice == nil else {
                    print("Read failed",answer.hasPrefix("Whole screen") || answer.hasPrefix("Previous screen") ? "no grounded answer" : String(answer.prefix(90)))
                    exit(1)
                }
            }
            print("Foreground unchanged",NSWorkspace.shared.frontmostApplication == original,"pointer unchanged",point == NSEvent.mouseLocation)
            return
        }
        guard args.count == 4, ["--read","--navigate-and-restore","--scroll-and-restore"].contains(args[1]), AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.Safari").first else { exit(2) }
        let pid = app.processIdentifier
        let source = URL(string:"https://github.com/Anemll/anemll-forge/issues/48")!
        let goal = URL(string:"https://github.com/Anemll/anemll-forge")!
        let previous = NSWorkspace.shared.frontmostApplication
        func focused() -> Bool { NSWorkspace.shared.frontmostApplication == app }
        func current() -> AgentPointer.DocumentID? { try? AgentPointer.documentID(pid:pid) }
        let scrollTest = args[1] == "--scroll-and-restore"
        guard let original = current(), original.address == (scrollTest ? goal:source) else { print("Inactive fixture. Skipping."); exit(2) }
        let helpers = URL(fileURLWithPath:args[2])
        let model = GemmaClassifier(executable:helpers.appendingPathComponent("AgentGemma"))
        let worker = SpeechWorker(.init(executable:helpers.appendingPathComponent("AgentWhisper"),arguments:[
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/AnemllAgentHost/WhisperSmallEN").path],labelsOnly:false))
        let voice = VoiceControl(model:model,whisper:worker,speechWorker:nil,labelWorker:nil,currentEditor:{nil}) { _,_ in
            throw VoiceFailure("Unexpected launch or draft")
        }
        var answers = [String]()
        voice.showReply = { answers.append($0) }
        guard !voice.qwenTest else { exit(2) }
        let controller = PanelTabController(voice:voice,model:model)
        defer {
            voice.shutdown()
            controller.invalidate()
            if focused(), previous != app { previous?.activate(options:.activateIgnoringOtherApps) }
        }
        app.activate(options:.activateIgnoringOtherApps)
        try await Task.sleep(for:.milliseconds(450))
        if scrollTest {
            guard focused(),current() == original else { throw VoiceFailure("Focus changed") }
            func position() throws -> Double { try AgentPointer.scrollTarget(pid:pid,webOnly:true).value }
            let start = try position()
            guard start == 0 else { throw VoiceFailure("Start at the top of the public project fixture.") }
            let pointer = NSEvent.mouseLocation
            let overview = try await controllerRead("okay, analyze content of the page")
            print("Page analysis used page evidence",overview.hasPrefix("On this page") || overview.contains("anemll-forge"))
            let question = try await controllerRead("You don't know how to scroll down?")
            guard question.contains("Nothing moved"),try position() == start else { throw VoiceFailure("Question moved the page") }
            let timer = ContinuousClock.now
            let reply = try await controllerRead("You should know what I'm asking. I ask you to scroll down in the window we currently see on the screen of the web browser.")
            let moved = try position()
            print("Scroll response",reply.prefix(100),"position",start,moved,"elapsed",timer.duration(to:.now))
            guard focused(),current() == original,moved > start else { throw VoiceFailure("No movement") }
            let restored = try await controllerRead("Scroll to the top")
            let after = try position()
            print("Restored",after == start,"pointer unchanged",NSEvent.mouseLocation == pointer)
            guard reply.contains("Scrolled down"),restored.contains("Scrolled up"),after == start else { throw VoiceFailure("Incomplete scroll roundtrip") }
            return
        }
        guard focused(), current() == original, let page = try AgentPointer.document(pid:pid,readText:true),
              let action = PageRequest.parse("Go to the main page of ANEMLL Forge"),
              action.matches(in:page).map(\.destination) == [goal],
              PageRequest.parse("Click Code")?.matches(in:page).map(\.destination) == [goal] else {
            throw VoiceFailure("Preflight mismatch")
        }
        print("Visible links",page.links.filter{$0.position != nil}.count,"excerpt",page.excerpt.count,
              "main page and Code uniquely match the same destination")
        voice.typeCommand()
        func controllerRead(_ text:String) async throws -> String {
            let count = answers.count
            voice.typeCommand()
            voice.edit(text)
            voice.submit()
            for _ in 0..<1200 where voice.phase == .interpreting { try await Task.sleep(for:.milliseconds(10)) }
            guard voice.phase == .idle, answers.count == count+1, current() == original,
                  let value = answers.last else { throw VoiceFailure("Read failed") }
            return value
        }
        let view = try await controllerRead("Tell me what you see on 45 bit app")
        print("Overview contains 35B",view.contains("35B"),"project",view.contains("anemll-forge"))
        let detail = try await controllerRead("What is the issue on this page about?")
        print("Local page answer",detail.hasPrefix("On this page"),"mentions subject",detail.lowercased().contains("qwen") || detail.contains("35B"))
        let answer = try await controllerRead("Do you understand what is main page of ANEMLL Forge GitHub?")
        print("Question identified project",answer.contains("anemll-forge"),"no page change",current() == original)
        guard view.contains("35B"),view.contains("anemll-forge"),answer.contains("anemll-forge"),answer.contains("go there"),
              focused(), current() == original else { throw VoiceFailure("Read-only check failed") }
        if args[1] == "--read" { return }
        let file = try AVAudioFile(forReading:URL(fileURLWithPath:args[3]))
        let pcm = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length))!
        try file.read(into:pcm)
        let level = VoiceLevel(collectAudio:true,maxSeconds:24)
        level.consume(pcm)
        let count = AVAudioFrameCount(file.processingFormat.sampleRate * 1.35)
        let silence = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:count)!
        silence.frameLength = count
        silence.floatChannelData![0].update(repeating:0,count:Int(count))
        level.consume(silence)
        let prior = answers.count
        let pointer = NSEvent.mouseLocation
        let start = ContinuousClock.now
        voice.simulateWhisperInput(level)
        for _ in 0..<1300 where answers.count == prior { try await Task.sleep(for:.milliseconds(10)) }
        let verified = answers.last?.contains("verified on this site") == true
        print("Verified by panel",verified,"elapsed",start.duration(to:.now),"rearmed",voice.phase == .listening,
              "pointer unchanged",NSEvent.mouseLocation == pointer)
        guard let after = current(), after.window == original.window, after.address == goal,
              after.surface == original.surface, focused() else {
            throw VoiceFailure("No project navigation verified")
        }
        print("Destination independently verified")
        try await Task.sleep(for:.milliseconds(850))
        var root:CFTypeRef?
        let ax = AXUIElementCreateApplication(pid)
        guard AXUIElementCopyAttributeValue(ax,kAXFocusedWindowAttribute as CFString,&root) == .success, let root,
              let button = back(root as! AXUIElement), focused(), current()?.address == goal,
              current()?.window == original.window else { throw VoiceFailure("Cannot verify Back") }
        guard AXUIElementPerformAction(button,kAXPressAction as CFString) == .success else { throw VoiceFailure("Back failed") }
        for _ in 0..<50 where current()?.address != source { try await Task.sleep(for:.milliseconds(100)) }
        let restored = current()?.address == source && current()?.window == original.window
        print("Original restored",restored)
        guard restored, verified else { throw VoiceFailure("Round trip incomplete") }
    }
}
