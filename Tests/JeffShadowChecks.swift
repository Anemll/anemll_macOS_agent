// Offline. Compile with -D COMMAND_PANEL_TESTS, Voice*.swift and this file.
import Foundation
import CoreGraphics

@main @MainActor
struct JeffShadowChecks {
    typealias Pick = JeffChooser.Choice
    typealias Scorer = VoiceAgentLoop.ParallelJeffChooser
    static let click = #"{"tool":"click","target":"Preview","control_id":"c2","done":true}"#
    nonisolated static let reply = #"{"tool":"reply","text":"Finished"}"#
    static let scene = AgentWorldSnapshot(frontApp: "Studio", frontWindow: "Workspace", tabs: [],
        controls: [.init(id:"c1",label:"Preview",role:"AXButton",container:"sidebar"),
                   .init(id:"c2",label:"Preview",role:"AXButton",container:"toolbar"),
                   .init(id:"c3",label:"Send",role:"AXButton")],
        runningApps: [], installedApps: [], screenText: nil, frontPID: 92, frontWindowID: 52, sceneRevision: 9)
    nonisolated static let complete: Scorer = { _,_,_,_ in
        Pick(index:0,confidence:0.94,modelMilliseconds:71,
             scores:try .init([0.94,0.03,0.02,0.01],count:3))
    }
    actor Script {
        var replies: [String]
        init(_ replies:[String]) { self.replies = replies }
        func next() async throws -> String {
            try await Task.sleep(for:.milliseconds(25))
            return replies.isEmpty ? JeffShadowChecks.reply : replies.removeFirst()
        }
    }
    @MainActor final class Recorder {
        var samples = [[String:Int]]()
        var actions = [AgentToolCall]()
        var confirmations = 0
        var current = true
        var snapshot = JeffShadowChecks.scene
        func run(_ loop:VoiceAgentLoop, _ replies:[String], request:String = "Choose Preview",
                 scorer: Scorer? = JeffShadowChecks.complete, preview:Bool = false) async throws -> VoiceAgentLoop.Outcome {
            let script = Script(replies)
            loop.parallelJeffChooser = scorer
            loop.localPlanner = { _ in try await script.next() }
            loop.onJeffSample = { self.samples.append($0) }
            let runtime = AgentToolRuntime(observe:{ _ in self.snapshot },readScreen:{ _ in [] },
                execute:{ call,_,_ in
                    self.actions.append(call)
                    self.snapshot.frontWindow += "!"
                    return "Recorded"
                },confirm:{ _,_ in self.confirmations += 1 },onProgress:{ _ in },
                shadowSnapshotCurrent:{ _ in self.current }, settleDelay:.zero,verifyRetryDelay:.zero)
            return try await loop.run(request,server:.m5,runtime:runtime,previewOnly:preview,useLocalGemma:true)
        }
    }

    static func main() async throws {
        let store = DesktopWorldStore()
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        func show(_ id: CGWindowID) {
            let window = DesktopWorldModel.RawWindow(id: id, pid: 92, appName: "Studio",
                                                     title: "Workspace", bounds: bounds)
            store.reconcile(onScreen: [window], all: [window],
                displays: DesktopWorldStore.classifyDisplays([(id:1,frame:bounds,isMain:true)]),
                runningApps: [(pid:92,name:"Studio",bundleID:nil,isHidden:false)],
                frontPID: 92, installedApps: [], terminalTools: [])
        }
        show(52)
        var original = scene
        original.observationRevision = store.model.frontWindow?.observationRevision
        original.spaceEpoch = Int(store.model.currentSpaceEpoch)
        precondition(original.matchesShadowScene(store.model, activePID:92, revision:9))
        precondition(!original.matchesShadowScene(store.model, activePID:93, revision:9))
        precondition(!original.matchesShadowScene(store.model, activePID:92, revision:10))
        var otherSpace = store.model
        otherSpace.currentSpaceEpoch += 1
        precondition(!original.matchesShadowScene(otherSpace, activePID:92, revision:9))
        store.recordControls(pid:92,windowID:52,count:3,reasons:[])
        precondition(!original.matchesShadowScene(store.model, activePID:92, revision:9))
        show(53)
        original.observationRevision = store.model.frontWindow?.observationRevision
        precondition(!original.matchesShadowScene(store.model, activePID:92, revision:9))
        for p: [Double] in [[0.2,0.4], [0.3,0.1,0.1], [0.1,0.2,.nan], [0.1,1,-0.1]] {
            precondition((try? JeffChooser.Scores(p,count:2)) == nil)
        }
        let baseline = Recorder()
        let reference = try await baseline.run(VoiceAgentLoop(),[click],scorer:nil)
        precondition(baseline.samples.isEmpty && baseline.actions.count == 1)
        let live = Recorder()
        let result = try await live.run(VoiceAgentLoop(),[click])
        precondition(reference == result && baseline.actions == live.actions)
        let s = live.samples[0]
        precondition(s["proposed_slot"] == 2 && s["proposed_pct"] == 3 && s["alternative_pct"] == 94
                     && s["none_pct"] == 1 && s["scored"] == 3 && s["agreed"] == 0 && s["verified"] == 1, "\(s)")
        let reordered = Recorder()
        reordered.snapshot.controls.swapAt(0,1)
        _ = try await reordered.run(VoiceAgentLoop(),[click])
        precondition(reordered.samples[0]["agreed"] == 1 && reordered.samples[0]["proposed_slot"] == 1)
        let abstain = Recorder()
        _ = try await abstain.run(VoiceAgentLoop(),[click],scorer:{ _,_,_,_ in
            Pick(index:nil,confidence:0.94,modelMilliseconds:64,scores:try .init([0.01,0.03,0.02,0.94],count:3))
        })
        precondition(abstain.samples[0]["none_pct"] == 94 && abstain.samples[0]["agreed"] == 0)
        let trimmed = Recorder()
        _ = try await trimmed.run(VoiceAgentLoop(),[click],scorer:{ _,_,_,_ in
            Pick(index:0,confidence:0.9,modelMilliseconds:68,scores:try .init([0.9,0.1],count:1))
        })
        precondition(trimmed.samples[0]["scored"] == 1 && trimmed.samples[0]["reason"] == 4
                     && trimmed.samples[0]["agreed"] == -1 && trimmed.samples[0]["proposed_pct"] == nil)
        for output in [reply,#"{"tool":"click","target":"Preview","done":true}"#] {
            let r = Recorder()
            _ = try await r.run(VoiceAgentLoop(),[output])
            precondition(r.samples[0]["agreed"] == -1 && r.samples[0]["proposed_pct"] == nil)
        }
        let preview = Recorder()
        _ = try await preview.run(VoiceAgentLoop(),[click],preview:true)
        precondition(preview.samples.isEmpty && preview.actions.isEmpty)
        let stale = Recorder()
        stale.current = false
        _ = try await stale.run(VoiceAgentLoop(),[click])
        precondition(stale.samples[0]["reason"] == 7 && stale.samples[0]["agreed"] == -1)
        let continuation = VoiceAgentLoop(), linked = Recorder()
        _ = try await linked.run(continuation,[#"{"tool":"ask_user","question":"Which preview?"}"#])
        let id = continuation.tasks.last!.id
        _ = try await linked.run(continuation,[#"{"tool":"click","control_id":"c2","task_relation":"continue","task_id":"\#(id)","done":true}"#],request:"The other preview")
        precondition(linked.samples.last?["reason"] == 7 && linked.samples.last?["agreed"] == -1)
        let multi = Recorder()
        let scroll = #"{"tool":"scroll","direction":"down"}"#
        _ = try await multi.run(VoiceAgentLoop(),[scroll,scroll,scroll,click])
        precondition(multi.samples.compactMap { $0["step"] } == [1,2,4] && multi.samples.last?["proposed_pct"] == 3)
        let fail = Recorder()
        let unavailable = try await fail.run(VoiceAgentLoop(),[click],scorer:{ _,_,_,_ in throw JeffChooser.Failure.offline })
        precondition(fail.actions == baseline.actions && unavailable == reference && fail.samples[0]["reason"] == 5)
        let malformed = Recorder()
        let bad = try await malformed.run(VoiceAgentLoop(),[click],scorer:{ _,_,_,_ in
            Pick(index:7,confidence:0.9,modelMilliseconds:1,scores:try .init([0.9,0.1],count:1))
        })
        precondition(malformed.actions == baseline.actions && bad == reference && malformed.samples[0]["reason"] == 5)
        let risky = Recorder()
        _ = try await risky.run(VoiceAgentLoop(),[#"{ "tool":"click","target":"Send","control_id":"c3","done":true }"#],request:"Click Send")
        precondition(risky.confirmations == 1 && risky.actions.isEmpty && risky.samples[0]["verified"] == -1)

        // Ignore cancellation until explicitly released. A waiting implementation
        // cannot finish this replay before the watchdog.
        let stalled = Recorder(), loop = VoiceAgentLoop()
        let block = AsyncStream<Void>.makeStream()
        let watchdog = Task { try await Task.sleep(for:.seconds(3)); block.continuation.finish() }
        let start = ContinuousClock.now
        let firstClick = #"{"tool":"click","target":"Preview","control_id":"c2"}"#
        _ = try await stalled.run(loop,[firstClick,click],scorer:{ _,_,_,_ in
            await Task.detached { for await _ in block.stream {} }.value
            return try await complete("","",nil,[])
        })
        let elapsed = CCTrace.milliseconds(since:start)
        block.continuation.finish()
        watchdog.cancel()
        precondition(elapsed < 1500 && stalled.actions.count == 2 && stalled.samples.compactMap { $0["reason"] } == [6,8],
                     "Expected a late score and a busy worker, got \(stalled.samples)")
        try await Task.sleep(for:.milliseconds(30))
        precondition(stalled.samples.count == 2)
        let aborted = Recorder()
        let run = Task { try await aborted.run(VoiceAgentLoop(), [click]) }
        try await Task.sleep(for:.milliseconds(8))
        run.cancel()
        do { _ = try await run.value; preconditionFailure("missed cancellation") } catch is CancellationError {}
        precondition(aborted.actions.isEmpty && aborted.samples.first?["reason"] == 9)
        print("PASS: full scores, trimming, ordering, missing IDs, abstain, disabled/preview, stale observation, task link, sampled steps, outage, confirmation, cancellation. Stalled observer: \(elapsed) ms for two 25 ms steps.")
    }
}
