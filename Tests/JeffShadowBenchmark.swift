// Native test with simulated desktop state only. Never instantiate a desktop controller.
// Compile with Tests/run-jeff-shadow-benchmark.sh. Only --qwen contacts loopback Forge.
import Foundation

@main @MainActor
struct JeffShadowBenchmark {
    struct Example: Decodable {
        let request: String
        let targets: [String]
        var roles: [String]?
        var positions: [String]?
        let expected: Int // 1-based, zero means no click fits
        init(_ request: String, _ targets: [String], _ expected: Int) {
            self.request = request
            self.targets = targets
            self.expected = expected
        }
        var snapshot: AgentWorldSnapshot {
            let controls = targets.enumerated().map { i, title in
                AgentWorldSnapshot.ControlItem(id: "c\(i+1)", label: title, role: roles?[i] ?? "AXButton",
                    container: roles == nil ? (i == 0 ? "sidebar" : "toolbar") : nil,
                    pos: positions?[i] ?? (i == 0 ? "left" : "right"))
            }
            let app = roles == nil ? "Studio" : "Application"
            return AgentWorldSnapshot(frontApp: app, frontWindow: "Workspace", tabs: [], controls: controls,
                                      runningApps: [app], installedApps: [], screenText: nil,
                                      frontPID: 888, frontWindowID: 123)
        }
    }
    static let cases: [Example] = [
        .init("Click Preview", ["Library","Preview","Share"], 2),
        .init("Click the Library button", ["Library","Inspector","Effects"], 1),
        .init("Click Add Marker", ["Play","Next Frame","Add Marker"], 3),
        .init("Click the Search button on the right", ["Search","Search","Refresh"], 2),
        .init("Click Select in the sidebar", ["Select","Cancel","Select"], 1),
        .init("Click M6B", ["M5B","M6","M6 Pro"], 0),
        .init("Click the button to start playback", ["Select","Next Frame","Play"], 3),
        .init("Click Redo", ["Undo","Redo","History"], 2),
        .init("Show me Send", ["Send","Forward","Save Draft"], 0),
        .init("Click the Preview button in the sidebar", ["Library","Preview","Help"], 0),
        .init("I can see Play", ["Previous","Play","Next"], 0),
        .init("Click the Billing button", ["Profile","Security","Billing"], 3),
        .init("Click the control for unsent messages", ["Archive","Drafts","Sent"], 2),
        .init("Click M6B", ["M6B","M5B","M6"], 1),
        .init("Click on Export", ["Import","Share","Export"], 3),
        .init("Click the toggle for sound", ["Mute","Theme","Speed"], 1)
    ]

    // Keep follow-ups bounded. Only the first proposal is under test.
    final class First: @unchecked Sendable {
        private let lock = NSLock()
        private var started = false
        private var pick = -2
        func begin() -> Bool { lock.withLock { defer { started = true }; return !started } }
        func record(_ raw: String) {
            lock.withLock {
                guard let step = AgentToolCall.parseStep(raw: raw) else { pick = -1; return }
                if case .click(_, _, _, let id) = step.call {
                    pick = id.flatMap { $0.first == "c" ? Int($0.dropFirst()) : nil } ?? -1
                } else { pick = 0 }
            }
        }
        var proposal: Int { lock.withLock { pick } }
    }

    // Exercise the real planner again after every action. Only the intended
    // control advances the fixture. An incorrect click cannot fake progress.
    static func sequence(local: Bool, enabled: Bool, gemma: InProcessGemmaVision,
                         labels: InProcessLabels) async throws {
        let stages: [Example] = [
            .init("Library", ["Home", "Library", "Help"], 2),
            .init("Albums", ["Albums", "Favorites", "History"], 1),
            .init("Travel", ["Nature", "People", "Travel"], 3),
            .init("Slideshow", ["Details", "Slideshow", "History"], 2)
        ]
        let request = stages.map { "Click " + $0.request }.joined(separator: ", then ")
        let loop = VoiceAgentLoop()
        var stage = 0, wrong = 0, prompts = 0
        var samples = [[String:Int]]()
        var observations = [Int]()
        loop.onJeffSample = { samples.append($0) }
        if enabled {
            loop.parallelJeffChooser = { query, win, env, opts in
                try await InProcessJeff.shared.choose(query, window: win, env: env, options: opts)
            }
            loop.semanticScorer = { query, names in
                await labels.semanticScores(query: query, candidates: names, maxUncached: 6)
            }
        }
        loop.localPlanner = { try await gemma.planJSON(messages: $0) }
        loop.transport = { payload, _ in
            guard !local else { throw VoiceFailure("Unexpected remote request") }
            return try QwenAdvisor.Connection().send(payload, live: false, server: .m6b, timeoutSeconds: 120)
        }
        var view = stages[0].snapshot
        let start = ContinuousClock.now
        let runtime = AgentToolRuntime(observe: { _ in
            if observations.count < stage { observations.append(CCTrace.milliseconds(since: start)) }
            return view
        }, readScreen: { _ in [] }, execute: { call,_,_ in
            guard stage < stages.count, case .click(_,false,_,let id) = call,
                  id == view.controls[stages[stage].expected-1].id else {
                wrong += 1
                throw VoiceFailure("Simulated state unchanged")
            }
            let title = stages[stage].request
            stage += 1
            view.frontWindow = title
            view.sceneRevision += 1
            view.controls = stage == stages.count ? [] : stages[stage].targets.enumerated().map {
                .init(id: "c\(3*stage+$0.offset+1)", label: $0.element, role: "AXButton")
            }
            return "Selected \(title)"
        }, confirm: { _,_ in prompts += 1 }, onProgress: { _ in }, settleDelay: .zero, verifyRetryDelay: .zero)
        let outcome = try await loop.run(request, server: .m6, runtime: runtime, useLocalGemma: local)
        guard outcome != .unavailable else { throw VoiceFailure("Sequence planner unavailable") }
        let report: [String:Any] = ["sequence": 1, "local_gemma": local ? 1 : 0, "shadow": enabled ? 1 : 0,
            "advanced": stage, "wrong": wrong, "confirmations": prompts, "observed_ms": observations,
            "verified": loop.tasks.last?.verifiedSteps.count ?? 0, "samples": samples,
            "total_ms": CCTrace.milliseconds(since: start)]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report), as: UTF8.self)); fflush(stdout)
    }

    static func main() async {
        do { try await benchmark() }
        catch {
            FileHandle.standardError.write(Data("Benchmark stopped: \(error)\n".utf8))
            exit(1)
        }
    }

    // Diagnostic only. Preserve the actual target and one same-screen distractor.
    // Complete the longer lists with other Atlas controls. No planner or retriever
    // is involved, so position and candidate count can be varied independently.
    static func widthProbe(_ examples: [Example]) async throws {
        let present = examples.filter { $0.expected > 0 }
        guard !present.isEmpty, present.allSatisfy({ $0.targets.count >= 2 }) else {
            throw VoiceFailure("Need paired Atlas fixtures")
        }
        let pool = present.flatMap { $0.snapshot.controls }
        for (i, item) in present.enumerated() {
            var others = item.snapshot.controls
            let target = others.remove(at: item.expected - 1)
            for j in pool.indices where others.count < 5 {
                let extra = pool[(j+i) % pool.count]
                if extra.label != target.label && !others.contains(where: { $0.label == extra.label }) {
                    others.append(extra)
                }
            }
            guard others.count >= 5 else { throw VoiceFailure("Too few distinct controls") }
            for n in [1,2,3,5] {
                // Slot zero denotes a removed target. Try both ends of each longer list.
                for slot in n == 1 ? [0,1] : [0,1,n] {
                    var list = Array(others.prefix(slot == 0 ? n : n-1))
                    if slot > 0 { list.insert(target, at: slot-1) }
                    let result = try await InProcessJeff.shared.choose(item.request, window: "Workspace",
                        env: "readable", options: list.map(\.jeffDescription))
                    guard result.scores?.candidates.count == n else { throw VoiceFailure("Trimmed probe") }
                    let row = ["case": i, "width": n, "expected": slot, "picked": (result.index ?? -1)+1]
                    print(String(decoding: try JSONEncoder().encode(row), as: UTF8.self))
                }
            }
            fflush(stdout)
        }
    }

    static func benchmark() async throws {
        let onlyQwen = CommandLine.arguments.contains("--qwen-only")
        let qwen = onlyQwen || CommandLine.arguments.contains("--qwen")
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let atlas = CommandLine.arguments.contains("--atlas")
        let examples = atlas ? try JSONDecoder().decode([Example].self,
            from: Data(contentsOf: root.appendingPathComponent("build/atlas.json"))) : cases
        guard !examples.isEmpty, examples.allSatisfy({ item in
            (0...item.targets.count).contains(item.expected) && !item.targets.isEmpty
                && (!atlas || (item.roles?.count == item.targets.count && item.positions?.count == item.targets.count))
        }) else { throw VoiceFailure("Incomplete benchmark fixtures") }
        guard !JeffShadow.enabled, JeffShadow.profile == .v4,
              let labels = InProcessLabels.available(root: root.appendingPathComponent("EmbeddingGemma2")),
              let gemma = InProcessGemmaVision.available(root: root.appendingPathComponent("ForgeE2B")) else {
            throw VoiceFailure("Require local Jeff v4, Gemma and label models. Use the benchmark launcher.")
        }
        if qwen && ProcessInfo.processInfo.environment["ANEMLL_REMOTE_LAN_URL"] != "http://127.0.0.1:8099" {
            throw VoiceFailure("Expected the local Forge test endpoint.")
        }
        await InProcessJeff.shared.warm()
        guard await InProcessJeff.shared.isLoaded() else { throw VoiceFailure("Jeff failed to load") }
        print("Jeff v4 ready"); fflush(stdout)
        if CommandLine.arguments.contains("--width-probe") {
            guard atlas else { throw VoiceFailure("Use --atlas with --width-probe") }
            try await widthProbe(examples)
            return
        }
        await gemma.warmAndWait()
        guard gemma.isLoaded else { throw VoiceFailure("Gemma failed to load") }
        print("Gemma ready"); fflush(stdout)
        let names = Set(examples.flatMap { $0.snapshot.controls.map(\.jeffDescription) })
        try await labels.prepare(Array(names.sorted().prefix(ScreenLabels.maxLabels)))
        print("Labels ready"); fflush(stdout)
        let final = #"{"tool":"reply","text":"End of simulated step."}"#
        let finalEnvelope = try JSONSerialization.data(withJSONObject: ["choices":[["message":["content":final]]]])
        let planners = onlyQwen ? [false] : qwen ? [true,false] : [true]
        for local in planners {
            if CommandLine.arguments.contains("--sequence") {
                for enabled in [false,true] {
                    try await sequence(local: local, enabled: enabled, gemma: gemma, labels: labels)
                }
                continue
            }
            // Two warmups. Alternate the order of paired trials.
            for i in -1..<examples.count {
                let item = examples[max(i,0)]
                for enabled in (i.isMultiple(of: 2) ? [true,false] : [false,true]) {
                    let first = First()
                    let loop = VoiceAgentLoop()
                    var samples = [[String:Int]]()
                    loop.onJeffSample = { samples.append($0) }
                    if enabled {
                        loop.parallelJeffChooser = { req, win, env, opts in
                            try await InProcessJeff.shared.choose(req, window: win, env: env, options: opts)
                        }
                        loop.semanticScorer = { query, names in
                            await labels.semanticScores(query: query, candidates: names, maxUncached: 6)
                        }
                    }
                    loop.localPlanner = { messages in
                        guard first.begin() else { return final }
                        let result = try await gemma.planJSON(messages: messages)
                        first.record(result)
                        return result
                    }
                    loop.transport = { payload, _ in
                        guard qwen, first.begin() else { return finalEnvelope }
                        // Keep the real M6 model ID and use the loopback-only URL checked above.
                        let data = try QwenAdvisor.Connection().send(payload, live: false, server: .m6b,
                                                                    timeoutSeconds: i < 0 ? 120 : 25)
                        let obj = try JSONSerialization.jsonObject(with: data) as? [String:Any]
                        let message = (obj?["choices"] as? [[String:Any]])?.first?["message"] as? [String:Any]
                        first.record(message?["content"] as? String ?? "")
                        return data
                    }
                    var scene = item.snapshot
                    var actions = 0, confirmations = 0
                    var firstObservation: ContinuousClock.Instant?
                    let runtime = AgentToolRuntime(observe: { _ in
                        if actions > 0 && firstObservation == nil { firstObservation = .now }
                        return scene
                    }, readScreen: { _ in [] },
                        execute: { _,_,_ in
                            actions += 1
                            scene.controls = []
                            scene.frontWindow = "Simulated change"
                            return "Simulated"
                        }, confirm: { _,_ in confirmations += 1 }, onProgress: { _ in },
                        settleDelay: .zero, verifyRetryDelay: .zero)
                    let start = ContinuousClock.now
                    let outcome = try await loop.run(item.request, server: .m6, runtime: runtime, useLocalGemma: local)
                    let elapsed = CCTrace.milliseconds(since: start)
                    guard outcome != .unavailable, first.proposal != -2 else {
                        throw VoiceFailure("Test planner unavailable at case \(i)")
                    }
                    if i < 0 { continue }
                    var result = samples.first ?? [:]
                    result["case"] = i
                    result["atlas"] = atlas ? 1 : 0
                    result["local_gemma"] = local ? 1 : 0
                    result["shadow"] = enabled ? 1 : 0
                    result["total_ms"] = elapsed
                    if let observed = firstObservation, loop.tasks.last?.steps.first?.status == .verified {
                        result["effect_ms"] = Int(start.duration(to: observed) / .milliseconds(1))
                    }
                    result["proposal"] = first.proposal
                    result["expected"] = item.expected
                    result["recorded"] = actions
                    result["confirmations"] = confirmations
                    let data = try JSONEncoder().encode(result)
                    print(String(decoding:data,as:UTF8.self)); fflush(stdout)
                }
            }
        }
    }
}
