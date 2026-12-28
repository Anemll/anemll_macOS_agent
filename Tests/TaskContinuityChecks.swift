// Compile with -swift-version 5 -D COMMAND_PANEL_TESTS and AnemllAgentHost/Voice*.swift.
// No GUI, network or real tools. Test what the model can actually see after each turn.
import Foundation

@main @MainActor
struct TaskContinuityChecks {
    actor Script {
        var inputs: [String] = []
        private var outputs: [String]
        init(_ outputs: [String]) { self.outputs = outputs }
        func respond(_ messages: [[String: String]]) -> String {
            inputs.append(messages.compactMap { $0["content"] }.joined(separator: "\n"))
            precondition(!outputs.isEmpty, "Unexpected planner call")
            return outputs.removeFirst()
        }
    }

    static func main() async throws {
        // Run unchanged against two checkouts to compare the cost of the same scripted
        // turns. Even a baseline with failed assertions must report its failures.
        if CommandLine.arguments.contains("--timing") {
            for _ in 0..<5 { _ = try await replay() }
            var elapsed = [Double]()
            var failures = Set<String>()
            for _ in 0..<100 {
                let start = ContinuousClock.now
                let result = try await replay()
                let t = start.duration(to: .now).components
                elapsed.append(Double(t.seconds) * 1000 + Double(t.attoseconds) / 1e15)
                failures.formUnion(result)
            }
            elapsed.sort()
            print("100 simulated replays, ms p50 \(elapsed[49]) p95 \(elapsed[94]), failed checks \(failures.sorted())")
            return
        }
        let failures = try await replay()
        if !failures.isEmpty { throw NSError(domain: failures.joined(separator: " | "), code: 1) }
        print("PASS: two clarifications, interruption, eight steps, compaction, retry, stale ID rejection, and cleared UI state")
    }

    static func replay() async throws -> [String] {
        var failures = [String]()
        func check(_ ok: Bool, _ reason: String) {
            if !ok { failures.append(reason) }
        }
        let scene = AgentWorldSnapshot(
            frontApp: "Editor", frontWindow: "Episode", frontFullscreen: true,
            tabs: [], controls: [.init(id: "c1", label: "Timeline", role: "AXGroup")],
            menus: ["View → Timeline"],
            windows: [.init(app: "Editor", title: "Episode", visibility: "visible",
                            freshness: "live", ageSeconds: 0, display: nil, rememberedTabs: nil)],
            runningApps: ["Editor", "Notes"], installedApps: ["Editor"],
            screenText: [.init(id: 1, text: "First clip", x: 1, y: 1)],
            focusedContainer: "timeline", frontPID: 42, frontWindowID: 100)
        var next = scene
        next.menus = []; next.windows = []; next.runningApps = ["Editor"]
        next.screenText = nil; next.focusedContainer = nil; next.frontFullscreen = false
        func delta(_ s: AgentWorldSnapshot) throws -> [String: Any] {
            let data = Data(VoiceAgentLoop.encodeDeltaJSON(current: s, previous: scene).utf8)
            return try JSONSerialization.jsonObject(with: data) as! [String: Any]
        }
        let clear = try delta(next)
        check(clear["menus"] as? [String] == [] && clear["windows"] as? [String] == [], "stale lists")
        check(clear["front_fullscreen"] as? Bool == false && clear["focused_container_cleared"] as? Bool == true,
              "stale focus or full screen state")
        check(clear["screen_text"] as? [String] == [] && clear["running_apps"] as? [String] == ["Editor"], "stale OCR or apps")
        next.frontWindowID = 101
        let switched = try delta(next)
        check(switched["controls"] != nil && switched["controls_unchanged"] == nil && switched["frontWindowID"] == nil,
              "identical window title carried old control bindings")

        let loop = VoiceAgentLoop()
        var executed = 0
        let runtime = AgentToolRuntime(
            observe: { _ in scene }, readScreen: { _ in [] },
            execute: { _, _, _ in executed += 1; return "Scrolled" },
            confirm: { _, _ in preconditionFailure("Unexpected confirmation") },
            onProgress: { _ in }, settleDelay: .zero, verifyRetryDelay: .zero)
        func run(_ text: String, _ replies: [String], retry: String? = nil) async throws -> [String] {
            let script = Script(replies)
            loop.localPlanner = { await script.respond($0) }
            _ = try await loop.run(text, server: .m5, runtime: runtime, retryTaskID: retry, useLocalGemma: true)
            return await script.inputs
        }
        let goal = "Find the bridge shot and mark the first frame after the dissolve"
        let first = "Use sequence Sunrise"
        let second = "Track three instead"
        _ = try await run(goal, [#"{"tool":"ask_user","question":"Which sequence?"}"#])
        let id = loop.tasks.last!.id
        _ = try await run(first, [#"{"tool":"ask_user","question":"Which track?","task_relation":"continue","task_id":"\#(id)"}"#])
        _ = try await run("How many windows are open?", [#"{"tool":"reply","text":"One."}"#])
        let other = loop.tasks.last!
        let scroll = #"{"tool":"scroll","direction":"down"}"#
        let linked = #"{"tool":"scroll","direction":"down","task_relation":"continue","task_id":"\#(id)"}"#
        let prompts = try await run(second, [linked, scroll, scroll, scroll, scroll, scroll, scroll,
                                             #"{"tool":"ask_user","question":"Which take?"}"#])
        check(prompts.count == 8, "short replay")
        check(prompts.dropFirst(4).allSatisfy { $0.contains(goal) && $0.contains(first) && $0.contains(second) },
              "lost goal or clarification after compaction")
        check(loop.recentTasks.first?.id == id, "continued task was buried under an interruption")
        let retry = try await run(goal, [#"{"tool":"ask_user","question":"Still which take?"}"#], retry: id)
        check(retry[0].contains(first) && retry[0].contains(second), "retry lost corrections")
        let count = executed
        _ = try await run("Carry on", [#"{"tool":"scroll","direction":"down","done":true,"task_relation":"continue","task_id":"\#(other.id)"}"#])
        check(executed == count && loop.task(id: other.id) == other, "action attached to unoffered task")
        return failures
    }
}
