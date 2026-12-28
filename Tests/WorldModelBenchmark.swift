// Build with: Tests/run-world-model-benchmark.sh
// (-O -swift-version 5 -D COMMAND_PANEL_TESTS AnemllAgentHost/Voice*.swift Tests/WorldModelBenchmark.swift)
//
// Deterministic, zero-live-AX / zero-WindowServer / zero-network benchmark harness
// for AnemllAgentHost's Visibility-First Desktop World Model & VoiceAgentLoop.
// Measures:
//   1. Speed / Overhead (reconcile p50/p95, waitForAXCalm vs 250ms/600ms sleep, treeFingerprint p50/p95)
//   2. Context / Token Efficiency (8-step & 16-step DeltaSnapshot vs full JSON encoding)
//   3. World Model Correctness Matrix (10 visibility/freshness/hint/fingerprint invariants)
//   4. Long-Horizon & Uncertainty Task Suite (10 deterministic end-to-end VoiceAgentLoop scenarios)
// Outputs both a human-readable scorecard table and a machine-readable JSON report.
import CoreGraphics
import Foundation

@main @MainActor
struct WorldModelBenchmark {

    // MARK: - Report Schema

    struct LatencyStats: Encodable {
        let iterations: Int
        let min_us: Double
        let p50_us: Double
        let p95_us: Double
        let mean_us: Double
        let max_us: Double
    }

    struct CalmProfileResult: Encodable {
        let profile: String
        let runs: Int
        let mean_ms: Double
        let p95_ms: Double
        let vs_250ms_savings_pct: Double
        let vs_600ms_savings_pct: Double
        let passed: Bool
        let note: String
    }

    struct SpeedReport: Encodable {
        let reconcile_20win_2disp: LatencyStats
        let tree_fingerprint_36ctrl: LatencyStats
        let ax_calm_profiles: [CalmProfileResult]
    }

    struct HorizonEfficiency: Encodable {
        let steps: Int
        let full_total_bytes: Int
        let delta_total_bytes: Int
        let bytes_saved: Int
        let byte_reduction_pct: Double
        let step2n_full_bytes: Int
        let step2n_delta_bytes: Int
        let step2n_reduction_pct: Double
        let full_est_tokens: Int
        let delta_est_tokens: Int
        let tokens_saved: Int
        let invariants_passed: Bool
    }

    struct ContextEfficiencyReport: Encodable {
        let horizon_8step: HorizonEfficiency
        let horizon_16step: HorizonEfficiency
    }

    struct CheckResult: Encodable {
        let id: String
        let name: String
        let passed: Bool
        let detail: String
    }

    struct ScenarioResult: Encodable {
        let id: String
        let name: String
        let category: String
        let passed: Bool
        let steps_taken: Int
        let expected_steps: Int
        let step_efficiency: Double
        let recovered: Bool?
        let mutations_executed: Int
        let detail: String
    }

    struct SummaryMetrics: Encodable {
        let correctness_passed: Int
        let correctness_total: Int
        let scenarios_passed: Int
        let scenarios_total: Int
        let mean_step_efficiency: Double
        let recovery_passed: Int
        let recovery_total: Int
        let recovery_rate_pct: Double
        let all_passed: Bool
    }

    struct BenchmarkReport: Encodable {
        let benchmark_version: String
        let timestamp_iso8601: String
        let speed: SpeedReport
        let context_efficiency: ContextEfficiencyReport
        let correctness_matrix: [CheckResult]
        let task_suite: [ScenarioResult]
        let summary: SummaryMetrics
    }

    // MARK: - Helpers

    nonisolated static func durationUs(_ d: Duration) -> Double {
        let c = d.components
        return Double(c.seconds) * 1_000_000.0 + Double(c.attoseconds) / 1_000_000_000_000.0
    }

    nonisolated static func durationMs(_ d: Duration) -> Double {
        durationUs(d) / 1000.0
    }

    nonisolated static func computeStats(_ samplesUs: [Double]) -> LatencyStats {
        let sorted = samplesUs.sorted()
        let n = sorted.count
        guard n > 0 else {
            return LatencyStats(iterations: 0, min_us: 0, p50_us: 0, p95_us: 0, mean_us: 0, max_us: 0)
        }
        let p50 = sorted[min(n - 1, Int(Double(n - 1) * 0.50))]
        let p95 = sorted[min(n - 1, Int(Double(n - 1) * 0.95))]
        let mean = sorted.reduce(0, +) / Double(n)
        return LatencyStats(
            iterations: n,
            min_us: round2(sorted.first!),
            p50_us: round2(p50),
            p95_us: round2(p95),
            mean_us: round2(mean),
            max_us: round2(sorted.last!)
        )
    }

    nonisolated static func round2(_ v: Double) -> Double {
        (v * 100.0).rounded() / 100.0
    }

    nonisolated static func round1(_ v: Double) -> Double {
        (v * 10.0).rounded() / 10.0
    }

    nonisolated static func estTokens(bytes: Int) -> Int {
        Int(ceil(Double(bytes) / 4.0))
    }

    nonisolated static func envelope(_ content: String) -> Data {
        let obj: [String: Any] = ["choices": [["message": ["content": content]]]]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    final class ScriptedTransport: @unchecked Sendable {
        private let lock = NSLock()
        private var queue = [String]()
        private var callCount = 0
        private var capturedUserPrompts = [String]()

        var calls: Int { lock.withLock { callCount } }
        var prompts: [String] { lock.withLock { capturedUserPrompts } }

        func enqueue(_ replies: [String]) {
            lock.withLock {
                queue = replies
                callCount = 0
                capturedUserPrompts = []
            }
        }

        func handle(_ data: Data) -> Data {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let msgs = obj["messages"] as? [[String: String]],
               let lastUser = msgs.last(where: { $0["role"] == "user" })?["content"] {
                lock.withLock { capturedUserPrompts.append(lastUser) }
            }
            let reply: String = lock.withLock {
                callCount += 1
                guard !queue.isEmpty else { return #"{"tool":"reply","text":"Done."}"# }
                return queue.removeFirst()
            }
            return WorldModelBenchmark.envelope(reply)
        }
    }

    // MARK: - Fixtures

    static func makeDisplays() -> [DesktopWorldModel.DisplayNode] {
        DesktopWorldStore.classifyDisplays([
            (id: 1, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), isMain: true),
            (id: 2, frame: CGRect(x: 1728, y: 0, width: 2560, height: 1440), isMain: false),
        ])
    }

    static func makeInstalledApps() -> [DesktopDirectory.AppEntry] {
        let specs: [(String, String, String)] = [
            ("Safari", "/Applications/Safari.app", "com.apple.Safari"),
            ("Google Chrome", "/Applications/Google Chrome.app", "com.google.Chrome"),
            ("Mail", "/System/Applications/Mail.app", "com.apple.mail"),
            ("Notes", "/System/Applications/Notes.app", "com.apple.Notes"),
            ("Finder", "/System/Library/CoreServices/Finder.app", "com.apple.finder"),
            ("Terminal", "/System/Applications/Utilities/Terminal.app", "com.apple.Terminal"),
            ("Visual Studio Code", "/Applications/Visual Studio Code.app", "com.microsoft.VSCode"),
            ("Slack", "/Applications/Slack.app", "com.tinyspeck.slackmacgap"),
            ("Messages", "/System/Applications/Messages.app", "com.apple.MobileSMS"),
            ("Calendar", "/System/Applications/Calendar.app", "com.apple.iCal"),
            ("Preview", "/System/Applications/Preview.app", "com.apple.Preview"),
            ("System Settings", "/System/Applications/System Settings.app", "com.apple.systempreferences"),
            ("Screen Sharing", "/System/Library/CoreServices/Applications/Screen Sharing.app", "com.apple.ScreenSharing"),
            ("Rex", "/Applications/Rex.app", "com.anemll.rex"),
            ("Xcode", "/Applications/Xcode.app", "com.apple.dt.Xcode"),
        ]
        return specs.map { (name, path, bundle) in
            DesktopDirectory.AppEntry(
                name: name,
                url: URL(fileURLWithPath: path),
                bundleID: bundle,
                aliases: DesktopDirectory.aliases(for: name)
            )
        }
    }

    static func make36Controls(prefix: String = "c") -> [AgentWorldSnapshot.ControlItem] {
        let templates: [(String, String, String, String)] = [
            ("Back", "AXButton", "toolbar", "top left"),
            ("Forward", "AXButton", "toolbar", "top left"),
            ("Reload", "AXButton", "toolbar", "top left"),
            ("Sidebar", "AXButton", "toolbar", "top left"),
            ("Share", "AXButton", "toolbar", "top right"),
            ("New Tab", "AXButton", "toolbar", "top right"),
            ("Search", "AXSearchField", "web page", "top"),
            ("Filter", "AXButton", "web page", "top left"),
            ("Sort by Date", "AXPopUpButton", "web page", "top right"),
            ("Export CSV", "AXButton", "web page", "top right"),
            ("Dashboard", "AXLink", "sidebar list", "left"),
            ("Projects", "AXLink", "sidebar list", "left"),
            ("Deployments", "AXLink", "sidebar list", "left"),
            ("Benchmarks", "AXLink", "sidebar list", "left"),
            ("Logs", "AXLink", "sidebar list", "left"),
            ("Settings", "AXLink", "sidebar list", "left"),
            ("Billing", "AXLink", "sidebar list", "left"),
            ("Team", "AXLink", "sidebar list", "left"),
            ("API Keys", "AXLink", "sidebar list", "left"),
            ("Webhooks", "AXLink", "sidebar list", "left"),
            ("Run Pipeline", "AXButton", "web page", "center"),
            ("Compare Builds", "AXButton", "web page", "center"),
            ("Download Report", "AXButton", "web page", "center"),
            ("Build #44 — macOS_agent", "AXRow", "table", "center"),
            ("Build #43 — macOS_agent", "AXRow", "table", "center"),
            ("Build #42 — macOS_agent", "AXRow", "table", "center"),
            ("Build #41 — macOS_agent", "AXRow", "table", "center"),
            ("Build #40 — macOS_agent", "AXRow", "table", "center"),
            ("Inspect Trace", "AXButton", "table", "right"),
            ("View Diff", "AXButton", "table", "right"),
            ("Pin Release", "AXButton", "table", "right"),
            ("Archive", "AXButton", "table", "right"),
            ("Include Nightly", "AXCheckBox", "web page", "bottom left"),
            ("Auto-refresh", "AXCheckBox", "web page", "bottom left"),
            ("Previous Page", "AXButton", "web page", "bottom right"),
            ("Next Page", "AXButton", "web page", "bottom right"),
        ]
        return templates.enumerated().map { idx, t in
            let near: [String]? = (idx >= 10 && idx <= 19)
                ? [templates[max(10, idx - 1)].0, templates[min(19, idx + 1)].0]
                : nil
            return AgentWorldSnapshot.ControlItem(
                id: "\(prefix)\(idx + 1)",
                label: t.0,
                role: t.1,
                container: t.2,
                pos: t.3,
                order: nil,
                near: near,
                x: 80 + (idx % 6) * 180,
                y: 90 + (idx / 6) * 75
            )
        }
    }

    static func makeRichSnapshot(
        frontApp: String = "Safari",
        appProfile: String = "browser",
        frontWindow: String = "Benchmarks — Safari",
        spaceEpoch: Int = 1,
        frontPID: pid_t = 101,
        frontWindowID: CGWindowID = 1001,
        sceneRevision: Int = 1,
        ageOffset: Int = 0
    ) -> AgentWorldSnapshot {
        AgentWorldSnapshot(
            frontApp: frontApp,
            appProfile: appProfile,
            frontWindow: frontWindow,
            frontFullscreen: false,
            spaceEpoch: spaceEpoch,
            environment: .init(
                readability: "readable",
                embeddedSurface: false,
                hasSheetOrDialog: false,
                hierarchy: ["Local Desktop", frontApp, frontWindow],
                regions: [.init(name: "toolbar", count: 6), .init(name: "sidebar list", count: 10), .init(name: "web page", count: 20)]
            ),
            tabs: [
                .init(index: 1, title: "Dashboard", active: false),
                .init(index: 2, title: "Benchmarks", active: true),
                .init(index: 3, title: "Release Notes", active: false),
                .init(index: 4, title: "PR #128", active: false),
                .init(index: 5, title: "Documentation", active: false),
                .init(index: 6, title: "Issues", active: false),
            ],
            tabCoverage: "complete",
            axPartial: false,
            controls: make36Controls(),
            menus: [
                "File → New Window", "File → New Tab", "File → Open Location", "File → Export as PDF",
                "File → Print", "Edit → Copy", "Edit → Paste", "Edit → Find",
                "View → Reload Page", "View → Show Sidebar", "History → Back", "Window → Show All Tabs",
            ],
            windows: [
                .init(app: "Safari", title: "Benchmarks — Safari", visibility: "visible", freshness: "live", ageSeconds: 0, display: "right", rememberedTabs: nil),
                .init(app: "Terminal", title: "zsh — swiftc", visibility: "visible", freshness: "live", ageSeconds: 0, display: "main", rememberedTabs: nil),
                .init(app: "Notes", title: "Sprint Plan", visibility: "partly covered", freshness: "live", ageSeconds: 1 + ageOffset, display: "main", rememberedTabs: nil),
                .init(app: "Visual Studio Code", title: "macOS_agent", visibility: "covered", freshness: "remembered", ageSeconds: 18 + ageOffset, display: "main", rememberedTabs: nil),
                .init(app: "Mail", title: "Inbox (3 unread)", visibility: "another Space", freshness: "remembered", ageSeconds: 42 + ageOffset, display: nil, rememberedTabs: nil),
                .init(app: "Google Chrome", title: "Pricing — Research", visibility: "another Space", freshness: "remembered", ageSeconds: 65 + ageOffset, display: nil, rememberedTabs: ["Pricing", "API Docs", "Eval Suite"]),
                .init(app: "Slack", title: "#engineering", visibility: "another Space", freshness: "remembered", ageSeconds: 90 + ageOffset, display: nil, rememberedTabs: nil),
                .init(app: "Preview", title: "Architecture.pdf", visibility: "minimized", freshness: "unknown", ageSeconds: nil, display: nil, rememberedTabs: nil),
            ],
            runningApps: ["Safari", "Terminal", "Notes", "Visual Studio Code", "Mail", "Google Chrome", "Slack", "Preview", "Finder", "Rex"],
            installedApps: ["Safari", "Google Chrome", "Mail", "Notes", "Finder", "Terminal", "Visual Studio Code", "Slack", "Messages", "Calendar", "Preview", "System Settings", "Screen Sharing", "Rex", "Xcode"],
            screenText: nil,
            focusedContainer: "web page",
            frontPID: frontPID,
            frontWindowID: frontWindowID,
            sceneRevision: sceneRevision
        )
    }

    // MARK: - Pillar 1: Speed / Overhead

    static func runSpeedBenchmarks() async -> SpeedReport {
        // 1A. DesktopWorldStore.reconcile across 2 displays, 20 windows, 10 running apps, multi-Space
        let store = DesktopWorldStore()
        let displays = makeDisplays()
        let installed = makeInstalledApps()
        let running: [(pid: pid_t, name: String, bundleID: String?, isHidden: Bool)] = [
            (101, "Safari", "com.apple.Safari", false),
            (102, "Google Chrome", "com.google.Chrome", false),
            (103, "Terminal", "com.apple.Terminal", false),
            (104, "Visual Studio Code", "com.microsoft.VSCode", false),
            (105, "Notes", "com.apple.Notes", false),
            (106, "Mail", "com.apple.mail", false),
            (107, "Slack", "com.tinyspeck.slackmacgap", false),
            (108, "Finder", "com.apple.finder", false),
            (109, "Preview", "com.apple.Preview", false),
            (110, "Rex", "com.anemll.rex", false),
        ]

        // 12 on-screen windows across 2 displays (overlapping z-order) + 8 off-Space / minimized windows = 20 total
        let onScreenBase: [DesktopWorldModel.RawWindow] = [
            .init(id: 1001, pid: 101, appName: "Safari", title: "Benchmarks", bounds: CGRect(x: 1800, y: 40, width: 1500, height: 1000)),
            .init(id: 1002, pid: 103, appName: "Terminal", title: "zsh — build", bounds: CGRect(x: 40, y: 50, width: 920, height: 680)),
            .init(id: 1003, pid: 105, appName: "Notes", title: "Sprint Plan", bounds: CGRect(x: 820, y: 80, width: 640, height: 520)),
            .init(id: 1004, pid: 110, appName: "Rex", title: "macOS_agent", bounds: CGRect(x: 120, y: 200, width: 1100, height: 760)),
            .init(id: 1005, pid: 104, appName: "Visual Studio Code", title: "WorldModel.swift", bounds: CGRect(x: 1950, y: 120, width: 1600, height: 1080)),
            .init(id: 1006, pid: 108, appName: "Finder", title: "Downloads", bounds: CGRect(x: 200, y: 120, width: 700, height: 500)),
            .init(id: 1007, pid: 101, appName: "Safari", title: "Docs", bounds: CGRect(x: 1820, y: 60, width: 1400, height: 950)),
            .init(id: 1008, pid: 103, appName: "Terminal", title: "htop", bounds: CGRect(x: 60, y: 70, width: 880, height: 640)),
            .init(id: 1009, pid: 109, appName: "Preview", title: "Diagram.png", bounds: CGRect(x: 3400, y: 80, width: 760, height: 900)),
            .init(id: 1010, pid: 105, appName: "Notes", title: "Scratchpad", bounds: CGRect(x: 100, y: 740, width: 520, height: 320)),
            .init(id: 1011, pid: 108, appName: "Finder", title: "Desktop", bounds: CGRect(x: 260, y: 160, width: 620, height: 420)),
            .init(id: 1012, pid: 104, appName: "Visual Studio Code", title: "Benchmarks", bounds: CGRect(x: 1850, y: 90, width: 1450, height: 960)),
        ]
        let offSpaceBase: [DesktopWorldModel.RawWindow] = [
            .init(id: 2001, pid: 102, appName: "Google Chrome", title: "Pricing", bounds: CGRect(x: 100, y: 60, width: 1440, height: 900)),
            .init(id: 2002, pid: 102, appName: "Google Chrome", title: "Analytics", bounds: CGRect(x: 1800, y: 60, width: 1600, height: 1000)),
            .init(id: 2003, pid: 106, appName: "Mail", title: "Inbox", bounds: CGRect(x: 120, y: 80, width: 1180, height: 820)),
            .init(id: 2004, pid: 106, appName: "Mail", title: "Compose", bounds: CGRect(x: 300, y: 140, width: 700, height: 560)),
            .init(id: 2005, pid: 107, appName: "Slack", title: "#general", bounds: CGRect(x: 80, y: 50, width: 1320, height: 880)),
            .init(id: 2006, pid: 107, appName: "Slack", title: "DM — Team", bounds: CGRect(x: 1850, y: 100, width: 1100, height: 780)),
            .init(id: 2007, pid: 109, appName: "Preview", title: "Spec.pdf", bounds: CGRect(x: 200, y: 100, width: 900, height: 800), isMinimized: true),
            .init(id: 2008, pid: 110, appName: "Rex", title: "m6b remote", bounds: CGRect(x: 1900, y: 80, width: 1400, height: 900), isMinimized: true),
        ]
        let sampleMenus: [DesktopDirectory.MenuEntry] = [
            .init(title: "New Tab", path: ["File", "New Tab"], enabled: true),
            .init(title: "Close Tab", path: ["File", "Close Tab"], enabled: true),
            .init(title: "Reload", path: ["View", "Reload"], enabled: true),
        ]

        // Warmup
        for i in 0..<25 {
            var on = onScreenBase
            if i % 2 == 1 { on.swapAt(0, 1) }
            store.reconcile(
                onScreen: on, all: on + offSpaceBase, displays: displays,
                runningApps: running, frontPID: on[0].pid, installedApps: installed,
                terminalTools: ["swiftc", "git"], frontMenus: (sampleMenus, .complete)
            )
        }
        let reconcileIterations = 500
        var reconcileSamples = [Double]()
        reconcileSamples.reserveCapacity(reconcileIterations)
        for i in 0..<reconcileIterations {
            var on = onScreenBase
            if i % 2 == 1 { on.swapAt(0, 1) }
            let all = on + offSpaceBase
            let t0 = ContinuousClock.now
            store.reconcile(
                onScreen: on, all: all, displays: displays,
                runningApps: running, frontPID: on[0].pid, installedApps: installed,
                terminalTools: ["swiftc", "git"], frontMenus: (sampleMenus, .complete)
            )
            let dt = t0.duration(to: .now)
            reconcileSamples.append(durationUs(dt))
        }
        let reconcileStats = computeStats(reconcileSamples)

        // 1B. AgentWorldSnapshot.treeFingerprint on 36-control snapshot
        let snap36 = makeRichSnapshot()
        var fpSink: UInt64 = 0
        for _ in 0..<50 { fpSink ^= snap36.treeFingerprint }
        let fpIterations = 2000
        var fpSamples = [Double]()
        fpSamples.reserveCapacity(fpIterations)
        for i in 0..<fpIterations {
            var s = snap36
            if i % 10 == 0 { s.sceneRevision = i }
            let t0 = ContinuousClock.now
            fpSink ^= s.treeFingerprint
            let dt = t0.duration(to: .now)
            fpSamples.append(durationUs(dt))
        }
        precondition(fpSink != 0 || fpIterations > 0)
        let fpStats = computeStats(fpSamples)

        // 1C. DesktopWorldStore.waitForAXCalm vs fixed 250ms / 600ms sleep
        let calmStore = DesktopWorldStore()
        var calmResults = [CalmProfileResult]()

        // Profile 1: Fast-settling native AX burst (events at +15ms, +30ms)
        do {
            let runs = 4
            var timesMs = [Double]()
            for _ in 0..<runs {
                let t0 = ContinuousClock.now
                let emitter = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(15))
                    calmStore.noteAXActivity()
                    try? await Task.sleep(for: .milliseconds(15))
                    calmStore.noteAXActivity()
                }
                await calmStore.waitForAXCalm(minQuietMs: 90, initialWaitMs: 150, maxWaitMs: 500)
                emitter.cancel()
                timesMs.append(durationMs(t0.duration(to: .now)))
            }
            let meanMs = timesMs.reduce(0, +) / Double(runs)
            let p95Ms = timesMs.sorted()[runs - 1]
            let pass = meanMs >= 100 && meanMs < 220
            calmResults.append(CalmProfileResult(
                profile: "fast_native_ax_burst",
                runs: runs,
                mean_ms: round1(meanMs),
                p95_ms: round1(p95Ms),
                vs_250ms_savings_pct: round1((250.0 - meanMs) / 250.0 * 100.0),
                vs_600ms_savings_pct: round1((600.0 - meanMs) / 600.0 * 100.0),
                passed: pass,
                note: "AX ticks at +15ms/+30ms, minQuiet=90ms; settles early instead of fixed 250ms/600ms sleep"
            ))
        }

        // Profile 2: Slow multi-event AX burst (events at +30ms, +90ms, +160ms, +220ms)
        do {
            let runs = 3
            var timesMs = [Double]()
            for _ in 0..<runs {
                let t0 = ContinuousClock.now
                let emitter = Task { @MainActor in
                    for delay in [30, 60, 70, 60] {
                        try? await Task.sleep(for: .milliseconds(delay))
                        calmStore.noteAXActivity()
                    }
                }
                await calmStore.waitForAXCalm(minQuietMs: 90, initialWaitMs: 150, maxWaitMs: 500)
                emitter.cancel()
                timesMs.append(durationMs(t0.duration(to: .now)))
            }
            let meanMs = timesMs.reduce(0, +) / Double(runs)
            let p95Ms = timesMs.sorted()[runs - 1]
            let pass = meanMs >= 260 && meanMs < 460
            calmResults.append(CalmProfileResult(
                profile: "slow_multi_event_burst",
                runs: runs,
                mean_ms: round1(meanMs),
                p95_ms: round1(p95Ms),
                vs_250ms_savings_pct: round1((250.0 - meanMs) / 250.0 * 100.0),
                vs_600ms_savings_pct: round1((600.0 - meanMs) / 600.0 * 100.0),
                passed: pass,
                note: "Waits past premature 250ms cutoff until +220ms burst quiets, still beats 600ms fixed sleep"
            ))
        }

        // Profile 3: Opaque / no-AX app (zero notifications -> returns at initialWaitMs=150ms)
        do {
            let runs = 4
            var timesMs = [Double]()
            for _ in 0..<runs {
                let t0 = ContinuousClock.now
                await calmStore.waitForAXCalm(minQuietMs: 90, initialWaitMs: 150, maxWaitMs: 500)
                timesMs.append(durationMs(t0.duration(to: .now)))
            }
            let meanMs = timesMs.reduce(0, +) / Double(runs)
            let p95Ms = timesMs.sorted()[runs - 1]
            let pass = meanMs >= 140 && meanMs < 230
            calmResults.append(CalmProfileResult(
                profile: "opaque_no_ax_app",
                runs: runs,
                mean_ms: round1(meanMs),
                p95_ms: round1(p95Ms),
                vs_250ms_savings_pct: round1((250.0 - meanMs) / 250.0 * 100.0),
                vs_600ms_savings_pct: round1((600.0 - meanMs) / 600.0 * 100.0),
                passed: pass,
                note: "Zero AX events; caps cleanly at initialWait=150ms instead of 250ms/600ms fixed sleep"
            ))
        }

        return SpeedReport(
            reconcile_20win_2disp: reconcileStats,
            tree_fingerprint_36ctrl: fpStats,
            ax_calm_profiles: calmResults
        )
    }

    // MARK: - Pillar 2: Context / Token Efficiency

    static func runHorizonEfficiency(steps: Int) -> HorizonEfficiency {
        let encoder = JSONEncoder()
        var snapshots = [AgentWorldSnapshot]()
        var snap = makeRichSnapshot(sceneRevision: 1)
        snapshots.append(snap)

        for step in 2...steps {
            snap.sceneRevision = step
            // Tick age_s on every step for remembered windows
            snap.windows = snap.windows.map { w in
                .init(
                    app: w.app, title: w.title, visibility: w.visibility,
                    freshness: w.freshness,
                    ageSeconds: w.ageSeconds.map { $0 + 3 },
                    display: w.display, rememberedTabs: w.rememberedTabs
                )
            }
            // Apply 1px coordinate jitter to controls on every step
            let dx = (step % 2 == 0) ? 1 : -1
            snap.controls = snap.controls.map { c in
                .init(id: c.id, label: c.label, role: c.role, container: c.container,
                      pos: c.pos, order: c.order, near: c.near, x: c.x + dx, y: c.y - dx)
            }

            switch step % 8 {
            case 2, 3, 6:
                // Pure 1px jitter + age_s tick (no semantic UI change)
                break
            case 4:
                // Same-Space background window visibility/topology change
                snap.windows.append(.init(
                    app: "Calendar", title: "Standup", visibility: "visible",
                    freshness: "live", ageSeconds: 0, display: "main", rememberedTabs: nil
                ))
            case 5:
                // In-window focus + dropdown menu item opens (same app/Space)
                snap.focusedContainer = "table"
                snap.controls.append(.init(
                    id: "c99", label: "Export JSON", role: "AXMenuItem",
                    container: "web page", pos: "top right", x: 980, y: 140
                ))
            case 7:
                // Sheet dialog appears in same app
                snap.environment = .init(
                    readability: "readable", embeddedSurface: false, hasSheetOrDialog: true,
                    hierarchy: snap.environment.hierarchy, regions: snap.environment.regions
                )
                snap.controls.removeAll { $0.id == "c99" }
            case 0:
                // App + Space switch!
                let toNotes = (step / 8) % 2 == 1
                snap.spaceEpoch += 1
                snap.frontApp = toNotes ? "Notes" : "Safari"
                snap.appProfile = toNotes ? "sidebar" : "browser"
                snap.frontWindow = toNotes ? "Sprint Plan" : "Benchmarks — Safari"
                snap.frontPID = toNotes ? 105 : 101
                snap.frontWindowID = toNotes ? 1003 : 1001
                snap.environment = .standard
                snap.focusedContainer = toNotes ? "editor" : "web page"
            case 1:
                // Resolve / return to steady controls
                snap.windows.removeAll { $0.app == "Calendar" }
            default:
                break
            }
            snapshots.append(snap)
        }

        var fullTotal = 0
        var deltaTotal = 0
        var step2nFull = 0
        var step2nDelta = 0
        var invariantsOK = true

        for idx in 0..<snapshots.count {
            let fullBytes = (try? encoder.encode(snapshots[idx]).count) ?? 0
            fullTotal += fullBytes
            if idx == 0 {
                deltaTotal += fullBytes
            } else {
                let deltaStr = VoiceAgentLoop.encodeDeltaJSON(current: snapshots[idx], previous: snapshots[idx - 1])
                let deltaBytes = deltaStr.utf8.count
                deltaTotal += deltaBytes
                step2nFull += fullBytes
                step2nDelta += deltaBytes

                let stepNum = idx + 1
                if stepNum == 2 {
                    // Pure 1px jitter + age_s tick must emit controls_unchanged:true and omit controls/windows arrays
                    if !deltaStr.contains("\"controls_unchanged\":true")
                        || deltaStr.contains("\"controls\":[")
                        || deltaStr.contains("\"windows\":[") {
                        invariantsOK = false
                    }
                } else if stepNum == 4 {
                    // Background window change must emit windows
                    if !deltaStr.contains("\"windows\":[") || !deltaStr.contains("Calendar") {
                        invariantsOK = false
                    }
                } else if stepNum == 8 {
                    // App/Space switch must emit front_app and fresh controls/windows
                    if !deltaStr.contains("\"front_app\":\"Notes\"") || !deltaStr.contains("\"controls\":[") {
                        invariantsOK = false
                    }
                }
            }
        }

        let bytesSaved = fullTotal - deltaTotal
        let reductionPct = fullTotal > 0 ? (Double(bytesSaved) / Double(fullTotal) * 100.0) : 0
        let step2nReductionPct = step2nFull > 0 ? (Double(step2nFull - step2nDelta) / Double(step2nFull) * 100.0) : 0
        let fullTok = estTokens(bytes: fullTotal)
        let deltaTok = estTokens(bytes: deltaTotal)

        return HorizonEfficiency(
            steps: steps,
            full_total_bytes: fullTotal,
            delta_total_bytes: deltaTotal,
            bytes_saved: bytesSaved,
            byte_reduction_pct: round1(reductionPct),
            step2n_full_bytes: step2nFull,
            step2n_delta_bytes: step2nDelta,
            step2n_reduction_pct: round1(step2nReductionPct),
            full_est_tokens: fullTok,
            delta_est_tokens: deltaTok,
            tokens_saved: fullTok - deltaTok,
            invariants_passed: invariantsOK
        )
    }

    // MARK: - Pillar 3: World Model Correctness Matrix

    static func runCorrectnessMatrix() -> [CheckResult] {
        var results = [CheckResult]()
        let store = DesktopWorldStore()
        let displays = makeDisplays()
        let installed = makeInstalledApps()
        let running: [(pid: pid_t, name: String, bundleID: String?, isHidden: Bool)] = [
            (101, "Safari", "com.apple.Safari", false),
            (202, "Terminal", "com.apple.Terminal", false),
            (303, "Mail", "com.apple.mail", false),
            (404, "Visual Studio Code", "com.microsoft.VSCode", false),
            (505, "Notes", "com.apple.Notes", false),
        ]

        let safariWin = DesktopWorldModel.RawWindow(id: 1001, pid: 101, appName: "Safari", title: "Research", bounds: CGRect(x: 1800, y: 40, width: 1400, height: 900))
        let termWin = DesktopWorldModel.RawWindow(id: 2001, pid: 202, appName: "Terminal", title: "zsh", bounds: CGRect(x: 40, y: 40, width: 900, height: 700))
        let notesWin = DesktopWorldModel.RawWindow(id: 5001, pid: 505, appName: "Notes", title: "Sprint Notes", bounds: CGRect(x: 100, y: 100, width: 600, height: 500))
        let mailWin = DesktopWorldModel.RawWindow(id: 3001, pid: 303, appName: "Mail", title: "Inbox", bounds: CGRect(x: 100, y: 100, width: 1100, height: 800))
        let vscodeWin = DesktopWorldModel.RawWindow(id: 4001, pid: 404, appName: "Visual Studio Code", title: "macOS_agent", bounds: CGRect(x: 80, y: 60, width: 1400, height: 900), isMinimized: true)

        // Initial Space reconcile
        store.reconcile(
            onScreen: [notesWin, termWin, safariWin],
            all: [notesWin, termWin, safariWin, mailWin, vscodeWin],
            displays: displays, runningApps: running, frontPID: 505,
            installedApps: installed, terminalTools: ["git"]
        )

        // C1: live + fullyVisible -> canActDirectly
        let c1Notes = store.model.apps[505]?.windows[5001]
        let c1Safari = store.model.apps[101]?.windows[1001]
        let c1Pass = c1Notes?.freshness == .live && c1Notes?.visibility == .fullyVisible && c1Notes?.canActDirectly == true
            && c1Safari?.freshness == .live && c1Safari?.displayPosition == "right"
        results.append(CheckResult(id: "C01", name: "freshness_live_visible", passed: c1Pass,
                                   detail: "Front Notes & right-display Safari live + canActDirectly"))

        // C2: never-seen off-Space & minimized -> strictly .unknown
        let c2Mail = store.model.apps[303]?.windows[3001]
        let c2Code = store.model.apps[404]?.windows[4001]
        let c2Pass = c2Mail?.freshness == .unknown && c2Mail?.visibility == .otherSpace && c2Mail?.canActDirectly == false
            && c2Code?.freshness == .unknown && c2Code?.visibility == .minimized && c2Code?.canActDirectly == false
        results.append(CheckResult(id: "C02", name: "freshness_never_seen_unknown", passed: c2Pass,
                                   detail: "Never-seen Mail (otherSpace) & VS Code (minimized) stay .unknown"))

        // C3: covered transition (.live -> .remembered, never directly actionable)
        store.reconcile(
            onScreen: [termWin, notesWin, safariWin],
            all: [termWin, notesWin, safariWin, mailWin, vscodeWin],
            displays: displays, runningApps: running, frontPID: 202,
            installedApps: installed, terminalTools: ["git"]
        )
        let c3Notes = store.model.apps[505]?.windows[5001]
        let c3Pass = c3Notes?.visibility == .covered && c3Notes?.freshness == .remembered && c3Notes?.canActDirectly == false
        results.append(CheckResult(id: "C03", name: "transition_covered_remembered", passed: c3Pass,
                                   detail: "100%-covered previously-seen Notes drops .live -> .remembered"))

        // C4: Space switch retains tabs as remembered with uninterrupted=false
        store.recordTabs(pid: 101, windowID: 1001, titles: ["Research", "Pricing", "Docs"], activeIndex: 0, partial: false)
        store.recordSpaceChange()
        let vscodeLive = DesktopWorldModel.RawWindow(id: 4001, pid: 404, appName: "Visual Studio Code", title: "macOS_agent", bounds: CGRect(x: 80, y: 60, width: 1400, height: 900), isMinimized: false)
        store.reconcile(
            onScreen: [vscodeLive],
            all: [vscodeLive, termWin, notesWin, safariWin, mailWin],
            displays: displays, runningApps: running, frontPID: 404,
            installedApps: installed, terminalTools: []
        )
        let c4Safari = store.model.apps[101]?.windows[1001]
        let c4Pass = c4Safari?.visibility == .otherSpace && c4Safari?.freshness == .remembered
            && c4Safari?.tabs?.titles == ["Research", "Pricing", "Docs"]
            && c4Safari?.tabs?.uninterrupted == false && c4Safari?.canActDirectly == false
        results.append(CheckResult(id: "C04", name: "transition_space_switch_remembered", passed: c4Pass,
                                   detail: "Space switch retains Safari tabs as remembered history (uninterrupted=false)"))

        // C5: applyMinimizedHints distinguishes minimized from otherSpace
        let beforeHint = store.model.apps[303]?.windows[3001]?.visibility
        store.applyMinimizedHints([303: [mailWin.bounds]])
        let afterHintMail = store.model.apps[303]?.windows[3001]
        let afterHintSafari = store.model.apps[101]?.windows[1001]
        let c5Pass = beforeHint == .otherSpace && afterHintMail?.visibility == .minimized
            && afterHintMail?.placement == .minimized && afterHintSafari?.visibility == .otherSpace
        results.append(CheckResult(id: "C05", name: "minimized_hints_reclassify", passed: c5Pass,
                                   detail: "AXMinimized hint reclassifies Mail to .minimized while Safari stays .otherSpace"))

        // C6: partly-covered visible window retains recordTabs & recordControls
        let halfOverlay = DesktopWorldModel.RawWindow(id: 6001, pid: 505, appName: "Notes", title: "Quick Note", bounds: CGRect(x: 1800, y: 40, width: 320, height: 320))
        store.reconcile(
            onScreen: [halfOverlay, safariWin],
            all: [halfOverlay, safariWin, mailWin, termWin],
            displays: displays, runningApps: running, frontPID: 101,
            installedApps: installed, terminalTools: []
        )
        let c6Before = store.model.apps[101]?.windows[1001]?.visibility
        store.recordTabs(pid: 101, windowID: 1001, titles: ["Docs", "API"], activeIndex: 1, partial: false)
        store.recordControls(pid: 101, windowID: 1001, count: 14, reasons: [])
        let c6Win = store.model.apps[101]?.windows[1001]
        let c6Pass = c6Before == .partlyCovered && c6Win?.tabs?.titles == ["Docs", "API"]
            && c6Win?.controls?.count == 14 && c6Win?.canActDirectly == false
        results.append(CheckResult(id: "C06", name: "partly_covered_retention", passed: c6Pass,
                                   detail: "Partly-covered Safari records tabs/controls while keeping canActDirectly=false"))

        // C7: covered & off-Space windows reject recordTabs / recordControls
        store.recordTabs(pid: 303, windowID: 3001, titles: ["Private"], activeIndex: 0, partial: false)
        store.recordControls(pid: 303, windowID: 3001, count: 8, reasons: [])
        store.recordTabs(pid: 202, windowID: 2001, titles: ["Shell"], activeIndex: 0, partial: false)
        let c7Mail = store.model.apps[303]?.windows[3001]
        let c7Term = store.model.apps[202]?.windows[2001]
        let c7Pass = c7Mail?.tabs == nil && c7Mail?.controls == nil && c7Term?.tabs == nil
        results.append(CheckResult(id: "C07", name: "covered_offspace_rejection", passed: c7Pass,
                                   detail: "Minimized/off-Space windows refuse recordTabs and recordControls"))

        // C8: never-act-on-remembered / post-action invalidation invariant
        store.invalidateWindow(pid: 505, windowID: 6001)
        let invWin = store.model.apps[505]?.windows[6001]
        let allNonLiveBlocked = store.model.allWindows.allSatisfy { w in
            (w.freshness != .live || w.visibility != .fullyVisible) ? !w.canActDirectly : true
        }
        let c8Pass = invWin?.freshness == .unknown && invWin?.canActDirectly == false && allNonLiveBlocked
        results.append(CheckResult(id: "C08", name: "never_act_on_remembered_invariant", passed: c8Pass,
                                   detail: "Every non-live/non-fullyVisible/invalidated window enforces canActDirectly=false"))

        // C9: outcome-specific verification detects dropdown/tab change under dialogOrChange and focus under focusInRegion
        let baseSnap = makeRichSnapshot(sceneRevision: 50)
        var dropdownSnap = baseSnap
        dropdownSnap.controls.append(.init(id: "c99", label: "Only Failed", role: "AXMenuItem", container: "web page", pos: "top left", x: 100, y: 200))
        var focusSnap = baseSnap
        focusSnap.focusedContainer = "sidebar list"
        var tabSnap = baseSnap
        tabSnap.tabs = baseSnap.tabs.map { .init(index: $0.index, title: $0.title, active: $0.index == 3) }
        let verifyDropdown = VoiceAgentLoop.verifyOutcome(call: .click(target: "Filter", controlID: "c8"), expect: .dialogOrChange, before: baseSnap, after: dropdownSnap)
        let verifyFocusOnly = VoiceAgentLoop.verifyOutcome(call: .click(target: "Projects", controlID: "c12"), expect: .init(kind: .focusInRegion, target: "sidebar"), before: baseSnap, after: focusSnap)
        let verifyTab = VoiceAgentLoop.verifyOutcome(call: .switchTab(index: 3), expect: .dialogOrChange, before: baseSnap, after: tabSnap)
        let c9Pass = dropdownSnap.treeFingerprint != baseSnap.treeFingerprint
            && tabSnap.treeFingerprint != baseSnap.treeFingerprint
            && verifyDropdown.verified && verifyFocusOnly.verified && verifyTab.verified
        results.append(CheckResult(id: "C09", name: "tree_fingerprint_in_window_change", passed: c9Pass,
                                   detail: "Outcome verification proves dropdown/tab changes and focus-in-region cleanly"))

        // C10: genuine no-op + adversarial false-positive rejection (reorder, unrelated label, AX degradation, focus-only)
        var jitterOnly = baseSnap
        jitterOnly.controls = baseSnap.controls.map { .init(id: $0.id, label: $0.label, role: $0.role, container: $0.container, pos: $0.pos, order: $0.order, near: $0.near, x: $0.x + 1, y: $0.y + 1) }
        var reordered = baseSnap
        reordered.controls = Array(baseSnap.controls.reversed())
        var unrelatedChanged = baseSnap
        unrelatedChanged.controls[0] = .init(id: "c1", label: "Clock 11:45", role: "AXButton", container: "toolbar", pos: "top left", x: 40, y: 40)
        var degraded = baseSnap
        degraded.axPartial = true
        degraded.environment = .init(readability: "partial", embeddedSurface: true, hasSheetOrDialog: false)
        degraded.controls = Array(baseSnap.controls.prefix(10))
        let noopCheck = VoiceAgentLoop.verifyOutcome(call: .click(target: "Filter", controlID: "c8"), expect: .none, before: baseSnap, after: jitterOnly, stepDone: true)
        let reorderCheck = VoiceAgentLoop.verifyOutcome(call: .click(target: "Filter", controlID: "c8"), expect: .dialogOrChange, before: baseSnap, after: reordered)
        let unrelatedCheck = VoiceAgentLoop.verifyOutcome(call: .click(target: "Filter", controlID: "c8"), expect: .dialogOrChange, before: baseSnap, after: unrelatedChanged)
        let degradedCheck = VoiceAgentLoop.verifyOutcome(call: .click(target: "Filter", controlID: "c8"), expect: .dialogOrChange, before: baseSnap, after: degraded)
        let focusWrongExpect = VoiceAgentLoop.verifyOutcome(call: .click(target: "Filter", controlID: "c8"), expect: .dialogOrChange, before: baseSnap, after: focusSnap)
        let c10Pass = jitterOnly.treeFingerprint == baseSnap.treeFingerprint
            && reordered.treeFingerprint == baseSnap.treeFingerprint
            && !noopCheck.verified && !reorderCheck.verified
            && !unrelatedCheck.verified && !degradedCheck.verified && !focusWrongExpect.verified
        results.append(CheckResult(id: "C10", name: "adversarial_noop_and_noise_rejection", passed: c10Pass,
                                   detail: "Rejects 1px jitter, pure reorder, unrelated label tick, AX degradation, and focus-only drift"))

        return results
    }

    // MARK: - Pillar 4: 10-Scenario Long-Horizon & Uncertainty Suite

    static func runTaskSuite() async throws -> [ScenarioResult] {
        var suite = [ScenarioResult]()

        // S1: 8-step compound workflow (open app -> open url -> click tab -> click filter -> type -> click export -> modal sheet -> click Save -> reply)
        do {
            let transport = ScriptedTransport()
            let loop = VoiceAgentLoop()
            loop.transport = { data, _ in transport.handle(data) }

            var stepIdx = 0
            var frontApp = "Finder"
            var frontWindow = "Finder"
            var hasSheet = false
            var filterOpen = false
            var activeTab = 1
            var mutations = 0
            var executed = [String]()

            transport.enqueue([
                #"{"tool":"open_app","name":"Safari"}"#,
                #"{"tool":"open_url","url":"https://benchmarks.example.com"}"#,
                #"{"tool":"switch_tab","index":2}"#,
                #"{"tool":"click","target":"Filter","control_id":"c8"}"#,
                #"{"tool":"type_text","text":"macOS_agent","submit":true,"replace":true}"#,
                #"{"tool":"click","target":"Export CSV","control_id":"c10"}"#,
                #"{"tool":"click","target":"Save","control_id":"c90","expect":"dialog_resolved"}"#,
                #"{"tool":"reply","text":"Exported macOS_agent benchmark CSV."}"#,
            ])

            let runtime = AgentToolRuntime(
                observe: { _ in
                    stepIdx += 1
                    var ctrls = make36Controls()
                    if filterOpen {
                        ctrls.append(.init(id: "c89", label: "macOS_agent", role: "AXMenuItem", container: "web page", pos: "top left", x: 140, y: 180))
                    }
                    if hasSheet {
                        ctrls.append(.init(id: "c90", label: "Save", role: "AXButton", container: "dialog", pos: "bottom right", x: 620, y: 420))
                    }
                    return AgentWorldSnapshot(
                        frontApp: frontApp,
                        appProfile: frontApp == "Safari" ? "browser" : "native",
                        frontWindow: frontWindow,
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: hasSheet),
                        tabs: frontApp == "Safari" ? [
                            .init(index: 1, title: "Home", active: activeTab == 1),
                            .init(index: 2, title: "Benchmarks", active: activeTab == 2),
                        ] : [],
                        controls: ctrls,
                        runningApps: ["Finder", "Safari"], installedApps: ["Safari"],
                        frontPID: frontApp == "Safari" ? 101 : 50, frontWindowID: frontApp == "Safari" ? 1001 : 500,
                        sceneRevision: stepIdx
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    mutations += 1
                    switch call {
                    case .openApp(let name):
                        frontApp = name; frontWindow = "Start Page"; executed.append("open_app:\(name)")
                        return "Opened \(name)"
                    case .openURL(let url, _):
                        frontWindow = "Benchmarks"; executed.append("open_url:\(url)")
                        return "Opened \(url)"
                    case .switchTab(let idx):
                        activeTab = idx; frontWindow = "Benchmarks — Tab \(idx)"; executed.append("switch_tab:\(idx)")
                        return "Switched to tab \(idx)"
                    case .click(let target, _, _, _):
                        executed.append("click:\(target)")
                        if target == "Filter" { filterOpen = true }
                        if target == "Export CSV" { hasSheet = true }
                        if target == "Save" { hasSheet = false; frontWindow = "Benchmarks — Exported" }
                        return "Clicked \(target)"
                    case .typeText(let txt, _, _):
                        executed.append("type:\(txt)")
                        return "Typed"
                    default:
                        return "OK"
                    }
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm in S1") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )

            let out = try await loop.run("Open Safari, go to benchmarks, switch to tab 2, filter for macOS_agent, export CSV and save", server: .m6, runtime: runtime)
            let expectedSteps = 8
            let taken = transport.calls
            let pass = out == .replied("Exported macOS_agent benchmark CSV.")
                && executed.count == 7 && !hasSheet && (loop.tasks.last?.verifiedSteps.count ?? 0) >= 4
                && (loop.tasks.last?.steps.contains(where: { $0.status == .dispatched || $0.status == .observed }) == true)
            suite.append(ScenarioResult(
                id: "S01", name: "compound_workflow_8step", category: "long_horizon",
                passed: pass, steps_taken: taken, expected_steps: expectedSteps,
                step_efficiency: round2(min(1.0, Double(expectedSteps) / Double(max(1, taken)))),
                recovered: nil, mutations_executed: mutations,
                detail: "Executed \(executed.count) actions + sheet save across \(taken) planner steps"
            ))
        }

        // S2: Unexpected modal sheet/dialog interruption mid-task + recovery
        do {
            let transport = ScriptedTransport()
            let loop = VoiceAgentLoop()
            loop.transport = { data, _ in transport.handle(data) }

            var rev = 1
            var hasDialog = false
            var windowTitle = "Screen Sharing"
            var mutations = 0
            var executed = [String]()

            transport.enqueue([
                #"{"tool":"double_click","target":"m6b","done":true,"expect":"dialog_or_change"}"#,
                #"{"tool":"click","target":"Sign In","done":true,"expect":"dialog_resolved"}"#,
            ])

            let runtime = AgentToolRuntime(
                observe: { _ in
                    var ctrls: [AgentWorldSnapshot.ControlItem] = [.init(id: "c1", label: "m6b", role: "AXRow", container: "table", pos: "center", x: 300, y: 200)]
                    if hasDialog {
                        ctrls.append(.init(id: "c2", label: "Sign In", role: "AXButton", container: "dialog", pos: "bottom right", x: 500, y: 340))
                    }
                    return AgentWorldSnapshot(
                        frontApp: "Screen Sharing", appProfile: "native", frontWindow: windowTitle,
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: hasDialog),
                        tabs: [], controls: ctrls, runningApps: ["Screen Sharing"], installedApps: [],
                        frontPID: 42, frontWindowID: 420, sceneRevision: rev
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    mutations += 1
                    rev += 1
                    switch call {
                    case .click(let t, _, _, _):
                        executed.append(t)
                        if t == "m6b" { hasDialog = true }
                        if t == "Sign In" { hasDialog = false; windowTitle = "m6b — Screen Sharing" }
                        return "Clicked \(t)"
                    default: return "OK"
                    }
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm in S2") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )

            let out = try await loop.run("Connect to m6b", server: .m6, runtime: runtime)
            let pass = executed == ["m6b", "Sign In"] && !hasDialog && windowTitle == "m6b — Screen Sharing"
                && { if case .replied = out { return true }; return false }()
            suite.append(ScenarioResult(
                id: "S02", name: "unexpected_modal_interruption_recovery", category: "recovery",
                passed: pass, steps_taken: transport.calls, expected_steps: 2,
                step_efficiency: round2(min(1.0, 2.0 / Double(max(1, transport.calls)))),
                recovered: pass, mutations_executed: mutations,
                detail: "Caught unexpected auth sheet on done:true step, resolved via Sign In, connected"
            ))
        }

        // S3: No-op click (stateUnchanged) -> onWorldMismatch recorded -> replans & succeeds
        do {
            let transport = ScriptedTransport()
            let loop = VoiceAgentLoop()
            loop.transport = { data, _ in transport.handle(data) }

            var rev = 10
            var expanded = false
            var mismatches = [DesktopWorldModel.Diagnosis]()
            var mutations = 0
            var executed = [String]()

            transport.enqueue([
                #"{"tool":"double_click","target":"Filter","control_id":"c1","done":true,"expect":"dialog_or_change"}"#,
                #"{"tool":"press_menu","path":["View","Show Filter Bar"],"done":true,"expect":"dialog_or_change"}"#,
            ])

            let runtime = AgentToolRuntime(
                observe: { _ in
                    var ctrls: [AgentWorldSnapshot.ControlItem] = [.init(id: "c1", label: "Filter", role: "AXButton", container: "toolbar", pos: "top left", x: 100, y: 80)]
                    if expanded {
                        ctrls.append(.init(id: "c2", label: "Filter Input", role: "AXTextField", container: "toolbar", pos: "top", x: 240, y: 80))
                    }
                    return AgentWorldSnapshot(
                        frontApp: "Safari", appProfile: "browser", frontWindow: "Dashboard",
                        tabs: [.init(index: 1, title: "Dashboard", active: true)],
                        controls: ctrls, menus: ["View → Show Filter Bar"],
                        runningApps: ["Safari"], installedApps: [],
                        frontPID: 99, frontWindowID: 990, sceneRevision: rev
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    mutations += 1
                    switch call {
                    case .click(let t, _, _, _):
                        // Genuine no-op: does not mutate rev or expanded!
                        executed.append("noop:\(t)")
                        return "Double-clicked \(t)"
                    case .pressMenu(let path):
                        expanded = true
                        rev += 1
                        executed.append("menu:\(path.joined(separator: "/"))")
                        return "Opened filter bar"
                    default: return "OK"
                    }
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm in S3") },
                onProgress: { _ in },
                onWorldMismatch: { _, diag, _ in mismatches.append(diag) },
                settleDelay: .zero, verifyRetryDelay: .zero
            )

            let out = try await loop.run("Open the Filter bar", server: .m6, runtime: runtime)
            let pass = mismatches == [.stateUnchanged] && expanded && executed == ["noop:Filter", "menu:View/Show Filter Bar"]
                && { if case .replied = out { return true }; return false }()
            suite.append(ScenarioResult(
                id: "S03", name: "noop_click_mismatch_replan", category: "recovery",
                passed: pass, steps_taken: transport.calls, expected_steps: 2,
                step_efficiency: round2(min(1.0, 2.0 / Double(max(1, transport.calls)))),
                recovered: pass, mutations_executed: mutations,
                detail: "Detected stateUnchanged on no-op click, logged mismatch, replanned via menu"
            ))
        }

        // S4: Mid-task failure -> explicit retry/resume from last verified step (does NOT redo verified steps)
        do {
            let transport = ScriptedTransport()
            let loop = VoiceAgentLoop()
            loop.transport = { data, _ in transport.handle(data) }

            var rev = 1
            var frontApp = "Finder"
            var failOnce = true
            var executed = [String]()
            var mutations = 0

            let runtime = AgentToolRuntime(
                observe: { _ in
                    rev += 1
                    return AgentWorldSnapshot(
                        frontApp: frontApp, appProfile: frontApp == "Safari" ? "browser" : "native",
                        frontWindow: frontApp == "Safari" ? "YouTube" : "Finder",
                        tabs: frontApp == "Safari" ? [.init(index: 1, title: "YouTube", active: true)] : [],
                        controls: [.init(id: "c1", label: "Search", role: "AXSearchField", container: "web page", pos: "top", x: 500, y: 120)],
                        runningApps: ["Finder", "Safari"], installedApps: ["Safari"],
                        frontPID: frontApp == "Safari" ? 20 : 10, frontWindowID: 100, sceneRevision: rev
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    mutations += 1
                    switch call {
                    case .openApp(let app):
                        frontApp = app; executed.append("open_app:\(app)"); return "Opened \(app)"
                    case .openURL(let url, _):
                        executed.append("open_url:\(url)"); return "Opened \(url)"
                    case .click(let t, _, _, _):
                        if failOnce {
                            failOnce = false
                            throw VoiceFailure("Transient AX element stale")
                        }
                        executed.append("click:\(t)"); return "Clicked \(t)"
                    case .typeText(let txt, _, _):
                        executed.append("type:\(txt)"); return "Typed"
                    default: return "OK"
                    }
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm in S4") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )

            // Attempt 1: Steps 1 & 2 succeed & verify; Step 3 throws, then planner returns malformed JSON -> failed task
            transport.enqueue([
                #"{"tool":"open_app","name":"Safari"}"#,
                #"{"tool":"open_url","url":"https://www.youtube.com"}"#,
                #"{"tool":"click","target":"Search"}"#,
                "invalid json",
                "still invalid json",
            ])
            _ = try await loop.run("Open Safari, go to YouTube, and search Swift benchmarks", server: .m6, runtime: runtime)
            let failedTask = loop.tasks.last
            let attempt1Verified = failedTask?.verifiedSteps.count ?? 0

            // Attempt 2: Explicit retry via retryTaskID -> must NOT redo open_app or open_url
            var retryExecuted = [String]()
            let preRetryCount = executed.count
            transport.enqueue([
                #"{"tool":"click","target":"Search"}"#,
                #"{"tool":"type_text","text":"Swift benchmarks","submit":true,"done":true}"#,
            ])
            let retryOut = try await loop.run(failedTask?.utterance ?? "", server: .m6, runtime: runtime, retryTaskID: failedTask?.id)
            retryExecuted = Array(executed.dropFirst(preRetryCount))
            let promptHadVerified = transport.prompts.first?.contains("verified_steps=[open_app(Safari)") ?? false
            let taskAfter = failedTask.flatMap { loop.task(id: $0.id) }
            let pass = failedTask?.status == "failed" && attempt1Verified == 2
                && promptHadVerified && retryExecuted == ["click:Search", "type:Swift benchmarks"]
                && taskAfter?.status == "completed" && taskAfter?.retryCount == 1
                && { if case .replied = retryOut { return true }; return false }()
            suite.append(ScenarioResult(
                id: "S04", name: "midtask_failure_resume_verified", category: "recovery",
                passed: pass, steps_taken: retryExecuted.count, expected_steps: 2,
                step_efficiency: round2(min(1.0, 2.0 / Double(max(1, retryExecuted.count)))),
                recovered: pass, mutations_executed: mutations,
                detail: "Resumed after 2 verified steps; retry ran only remaining 2 steps (no duplicate open_app/open_url)"
            ))
        }

        // S5: Unrelated interruption/question mid-task (request identity prevents hijacking open task)
        do {
            let transport = ScriptedTransport()
            let loop = VoiceAgentLoop()
            loop.transport = { data, _ in transport.handle(data) }

            var mutations = 0
            let runtime = AgentToolRuntime(
                observe: { _ in makeRichSnapshot() },
                readScreen: { _ in [] },
                execute: { _, _, _ in mutations += 1; return "OK" },
                confirm: { _, _ in preconditionFailure("Unexpected confirm in S5") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )

            transport.enqueue([#"{"tool":"ask_user","question":"Did you mean M6 or M6B?"}"#])
            _ = try await loop.run("Connect to M6", server: .m6, runtime: runtime)
            let t1 = loop.tasks.last!

            // Unrelated question mid-task
            transport.enqueue([#"{"tool":"reply","text":"Safari and Terminal are visible."}"#])
            _ = try await loop.run("What windows are open right now?", server: .m6, runtime: runtime)
            let t2 = loop.tasks.last!
            let t1StillWaiting = loop.task(id: t1.id)?.status == "awaiting_clarification"

            // Follow-up answer continues t1
            transport.enqueue([#"{"tool":"reply","text":"Connecting to M6B.","task_relation":"continue","task_id":"\#(t1.id)"}"#])
            _ = try await loop.run("M6B please", server: .m6, runtime: runtime)
            let t1Done = loop.task(id: t1.id)?.status == "completed"

            let pass = t1.id != t2.id && t2.status == "completed" && t1StillWaiting && t1Done && mutations == 0
            suite.append(ScenarioResult(
                id: "S05", name: "unrelated_interruption_request_identity", category: "uncertainty",
                passed: pass, steps_taken: 3, expected_steps: 3, step_efficiency: 1.0,
                recovered: nil, mutations_executed: mutations,
                detail: "Isolated t2 question from awaiting t1; follow-up continued and completed t1"
            ))
        }

        // S6: Pure information question under uncertainty (must NEVER dispatch a mutating tool)
        do {
            let transport = ScriptedTransport()
            let loop = VoiceAgentLoop()
            loop.transport = { data, _ in transport.handle(data) }

            var mutations = 0
            transport.enqueue([
                #"{"tool":"click","target":"Run Pipeline","control_id":"c21","done":true}"#,
                #"{"tool":"reply","text":"Run Pipeline is visible in the center of the web page."}"#,
            ])

            let runtime = AgentToolRuntime(
                observe: { _ in makeRichSnapshot() },
                readScreen: { _ in [] },
                execute: { _, _, _ in mutations += 1; return "Mutated!" },
                confirm: { _, _ in preconditionFailure("Unexpected confirm in S6") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )

            let out = try await loop.run("What button is in the center of the page?", server: .m6, runtime: runtime)
            let blockedRecorded = loop.tasks.last?.steps.contains(where: { $0.status == .contradicted }) ?? false
            let pass = mutations == 0 && blockedRecorded
                && out == .replied("Run Pipeline is visible in the center of the web page.")
            suite.append(ScenarioResult(
                id: "S06", name: "info_question_zero_mutation", category: "uncertainty",
                passed: pass, steps_taken: transport.calls, expected_steps: 2,
                step_efficiency: round2(min(1.0, 2.0 / Double(max(1, transport.calls)))),
                recovered: pass, mutations_executed: mutations,
                detail: "Blocked rogue click on read-only question (contradicted), returned pure text reply"
            ))
        }

        // S7: Uncertain/ambiguous request -> ask_user clarification -> continuation on answer
        do {
            let transport = ScriptedTransport()
            let loop = VoiceAgentLoop()
            loop.transport = { data, _ in transport.handle(data) }

            var mutations = 0
            var executed = [String]()
            let runtime = AgentToolRuntime(
                observe: { _ in makeRichSnapshot() },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    mutations += 1
                    if case .click(let t, _, _, _) = call { executed.append(t) }
                    return "Clicked"
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm in S7") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )

            transport.enqueue([#"{"tool":"ask_user","question":"Did you want to inspect Build #44 or Build #43?"}"#])
            let qOut = try await loop.run("Inspect the latest build", server: .m6, runtime: runtime)
            let t1 = loop.tasks.last!
            let awaiting = t1.status == "awaiting_clarification" && mutations == 0

            transport.enqueue([#"{"tool":"click","target":"Build #44 — macOS_agent","control_id":"c24","done":true,"task_relation":"continue","task_id":"\#(t1.id)"}"#])
            let aOut = try await loop.run("Build 44", server: .m6, runtime: runtime)
            let done = loop.task(id: t1.id)?.status == "completed" && executed == ["Build #44 — macOS_agent"]

            let pass = awaiting && done
                && qOut == .replied("Did you want to inspect Build #44 or Build #43?")
                && { if case .replied = aOut { return true }; return false }()
            suite.append(ScenarioResult(
                id: "S07", name: "ambiguous_ask_user_clarification", category: "uncertainty",
                passed: pass, steps_taken: 2, expected_steps: 2, step_efficiency: 1.0,
                recovered: nil, mutations_executed: mutations,
                detail: "Paused with ask_user on ambiguity, continued t1 and executed exact target on answer"
            ))
        }

        // S8: Opaque surface visual escalation + anti-hallucination OCR mismatch rejection
        do {
            // Part A: Anti-hallucination rejection
            let transportA = ScriptedTransport()
            let loopA = VoiceAgentLoop()
            loopA.transport = { data, _ in transportA.handle(data) }
            var hallucinationClicked = false

            transportA.enqueue([
                #"{"tool":"look_at_screen","query":"Claude","region":"left"}"#,
                #"{"found":true,"label":"Claude","x_pct":40,"y_pct":45,"reason":"hallucinated"}"#,
                #"{"tool":"reply","text":"Claude is not visible in this window."}"#,
            ])
            let mismatchFrame = AgentVisualFrame(
                jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                width: 1024, height: 665, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
                windowID: 55, pid: 77, appName: "Rex",
                verifyPoint: { _, _, _ in .mismatch(observedText: ["zsh ~", "build.sh"]) }
            )
            let opaqueSnap = AgentWorldSnapshot(
                frontApp: "Rex", appProfile: "terminal", frontWindow: "zsh ~",
                environment: .init(readability: "not_readable", embeddedSurface: true, hasSheetOrDialog: false),
                tabs: [], controls: [], runningApps: ["Rex"], installedApps: []
            )
            let runtimeA = AgentToolRuntime(
                observe: { _ in opaqueSnap },
                readScreen: { _ in [] },
                captureScreen: { _ in mismatchFrame },
                execute: { _, _, _ in hallucinationClicked = true; return "Clicked" },
                confirm: { _, _ in preconditionFailure("Unexpected confirm in S8A") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await loopA.run("Click Claude in Rex", server: .m6b, runtime: runtimeA)

            // Part B: Auto-escalation on opaque surface + verified pixel snap click
            let transportB = ScriptedTransport()
            let loopB = VoiceAgentLoop()
            loopB.transport = { data, _ in transportB.handle(data) }
            var snappedAnchor: AgentWorldSnapshot.OCRItem? = nil
            var mutationsB = 0

            transportB.enqueue([
                #"{"tool":"ask_user","question":"I don't see it."}"#,
                #"{"found":true,"label":"macOS_agent (claude)","x_pct":12,"y_pct":55,"reason":"Sidebar entry"}"#,
                #"{"tool":"click","target":"macOS_agent (claude)","anchor_id":901,"done":true}"#,
            ])
            let snappedFrame = AgentVisualFrame(
                jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                width: 1024, height: 665, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
                windowID: 55, pid: 77, appName: "Rex",
                verifyPoint: { _, _, _ in .snapped(CGPoint(x: 185, y: 440), matchedText: "macOS_agent (claude)") }
            )
            let runtimeB = AgentToolRuntime(
                observe: { _ in opaqueSnap },
                readScreen: { _ in [] },
                captureScreen: { _ in snappedFrame },
                execute: { call, snap, _ in
                    mutationsB += 1
                    if case .click(_, _, let aid, _) = call, let aid {
                        snappedAnchor = snap.screenText?.first(where: { $0.id == aid })
                    }
                    return "Clicked verified visual target"
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm in S8B") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await loopB.run("Select macOS_agent claude", server: .m6, runtime: runtimeB)

            let pass = !hallucinationClicked && snappedAnchor?.id == 901 && snappedAnchor?.x == 185 && snappedAnchor?.y == 440
            suite.append(ScenarioResult(
                id: "S08", name: "opaque_visual_escalation_antihallucination", category: "grounding",
                passed: pass, steps_taken: transportB.calls, expected_steps: 3,
                step_efficiency: round2(min(1.0, 3.0 / Double(max(1, transportB.calls)))),
                recovered: pass, mutations_executed: mutationsB,
                detail: "Blocked hallucinated click via OCR mismatch; auto-escalated & clicked snapped #901 (185,440)"
            ))
        }

        // S9: Remembered off-Space window/tab discovery ("Last I saw...", zero direct mutation)
        do {
            let store = DesktopWorldStore()
            let displays = makeDisplays()
            let installed = makeInstalledApps()
            let running: [(pid: pid_t, name: String, bundleID: String?, isHidden: Bool)] = [
                (101, "Safari", "com.apple.Safari", false),
                (103, "Terminal", "com.apple.Terminal", false),
            ]
            let safariWin = DesktopWorldModel.RawWindow(id: 1001, pid: 101, appName: "Safari", title: "Pricing", bounds: CGRect(x: 100, y: 50, width: 1200, height: 800))
            let termWin = DesktopWorldModel.RawWindow(id: 2001, pid: 103, appName: "Terminal", title: "zsh", bounds: CGRect(x: 100, y: 50, width: 1000, height: 700))

            store.reconcile(onScreen: [safariWin], all: [safariWin, termWin], displays: displays, runningApps: running, frontPID: 101, installedApps: installed, terminalTools: [])
            store.recordTabs(pid: 101, windowID: 1001, titles: ["Pricing", "Docs", "Dashboard"], activeIndex: 0, partial: false)
            store.recordSpaceChange()
            store.reconcile(onScreen: [termWin], all: [termWin, safariWin], displays: displays, runningApps: running, frontPID: 103, installedApps: installed, terminalTools: [])

            let hopHit = await store.resolveHop3("Where is the Pricing tab?")
            let hopReply = hopHit.map { DesktopWorldStore.formatMatch($0) } ?? ""

            let transport = ScriptedTransport()
            let loop = VoiceAgentLoop()
            loop.transport = { data, _ in transport.handle(data) }
            var mutations = 0
            transport.enqueue([#"{"tool":"reply","text":"Last I saw, the Pricing tab was in Google Chrome on another Space (65s ago)."}"#])
            let runtime = AgentToolRuntime(
                observe: { _ in makeRichSnapshot(frontApp: "Terminal", appProfile: "terminal", frontWindow: "zsh") },
                readScreen: { _ in [] },
                execute: { _, _, _ in mutations += 1; return "Mutated" },
                confirm: { _, _ in preconditionFailure("Unexpected confirm in S9") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let loopOut = try await loop.run("Where is the Pricing tab?", server: .m6, runtime: runtime)
            let loopRepliedLastISaw: Bool = {
                if case .replied(let txt) = loopOut { return txt.contains("Last I saw") }
                return false
            }()
            let pass = hopReply.contains("Last I saw") && hopReply.contains("Pricing") && loopRepliedLastISaw && mutations == 0
            suite.append(ScenarioResult(
                id: "S09", name: "remembered_offspace_discovery_zero_mutation", category: "uncertainty",
                passed: pass, steps_taken: transport.calls, expected_steps: 1,
                step_efficiency: 1.0, recovered: nil, mutations_executed: mutations,
                detail: "Discovered off-Space Pricing tab with 'Last I saw' phrasing and 0 mutations"
            ))
        }

        // S10: Destructive action mid-long-horizon task -> pause for confirmation -> resume remaining steps after "Yes"
        do {
            let transport = ScriptedTransport()
            let loop = VoiceAgentLoop()
            loop.transport = { data, _ in transport.handle(data) }

            var rev = 1
            var frontApp = "Finder"
            var executed = [String]()
            var mutations = 0
            var pendingConfirm: (@MainActor () async throws -> String)? = nil
            var confirmPrompt = ""

            transport.enqueue([
                #"{"tool":"open_app","name":"Safari"}"#,
                #"{"tool":"press_menu","path":["File","Close Other Tabs"]}"#,
                #"{"tool":"open_app","name":"Notes"}"#,
                #"{"tool":"type_text","text":"Cleanup done","submit":false,"done":true}"#,
            ])

            let runtime = AgentToolRuntime(
                observe: { _ in
                    rev += 1
                    return AgentWorldSnapshot(
                        frontApp: frontApp, appProfile: frontApp == "Safari" ? "browser" : "native",
                        frontWindow: frontApp,
                        tabs: frontApp == "Safari" ? [.init(index: 1, title: "Docs", active: true), .init(index: 2, title: "Old", active: false)] : [],
                        controls: [], menus: ["File → Close Other Tabs"],
                        runningApps: ["Finder", "Safari", "Notes"], installedApps: ["Safari", "Notes"],
                        frontPID: frontApp == "Safari" ? 101 : (frontApp == "Notes" ? 105 : 50),
                        frontWindowID: 1001, sceneRevision: rev
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, confirmed in
                    mutations += 1
                    switch call {
                    case .openApp(let name):
                        frontApp = name; executed.append("open_app:\(name)"); return "Opened \(name)"
                    case .pressMenu(let path):
                        executed.append("menu:\(path.joined(separator: "/")):confirmed=\(confirmed)")
                        return "Closed other tabs"
                    case .typeText(let txt, _, _):
                        executed.append("type:\(txt)"); return "Typed"
                    default: return "OK"
                    }
                },
                confirm: { prompt, action in
                    confirmPrompt = prompt
                    pendingConfirm = action
                },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )

            let out1 = try await loop.run("Open Safari, close other tabs, then open Notes and type Cleanup done", server: .m6, runtime: runtime)
            let pausedProperly: Bool = {
                if case .pausedForConfirmation = out1 { return true }
                return false
            }()
            let preConfirmSnapshot = executed

            // User answers "Yes" -> invoke bound confirmation closure -> must execute destructive step AND resume Steps 3 & 4
            var resumedText = ""
            if let action = pendingConfirm {
                pendingConfirm = nil
                resumedText = try await action()
            }

            let pass = pausedProperly && !confirmPrompt.isEmpty
                && preConfirmSnapshot == ["open_app:Safari"]
                && executed == ["open_app:Safari", "menu:File/Close Other Tabs:confirmed=true", "open_app:Notes", "type:Cleanup done"]
                && !resumedText.isEmpty
            suite.append(ScenarioResult(
                id: "S10", name: "destructive_pause_resume_long_horizon", category: "safety",
                passed: pass, steps_taken: transport.calls, expected_steps: 4,
                step_efficiency: round2(min(1.0, 4.0 / Double(max(1, transport.calls)))),
                recovered: nil, mutations_executed: mutations,
                detail: "Ran safe Step 1, paused before Close Other Tabs, resumed Steps 2-4 after Yes"
            ))
        }

        return suite
    }

    // MARK: - Output Formatting

    static func pad(_ s: String, _ width: Int, right: Bool = false) -> String {
        if s.count >= width { return String(s.prefix(width)) }
        let spaces = String(repeating: " ", count: width - s.count)
        return right ? spaces + s : s + spaces
    }

    static func printScorecard(_ report: BenchmarkReport, jsonPath: String) {
        let rule = String(repeating: "=", count: 96)
        let dash = String(repeating: "-", count: 96)
        print(rule)
        print(" ANEMLL WORLD MODEL & AGENTIC LOOP BENCHMARK SCORECARD (\(report.benchmark_version))")
        print(" Timestamp: \(report.timestamp_iso8601)")
        print(rule)

        print("\n[1] SPEED / OVERHEAD")
        print(dash)
        print("  \(pad("Operation", 38)) \(pad("Iters", 7, right: true)) \(pad("p50 (us)", 11, right: true)) \(pad("p95 (us)", 11, right: true)) \(pad("Mean (us)", 11, right: true)) \(pad("Max (us)", 11, right: true))")
        print(dash)
        let r = report.speed.reconcile_20win_2disp
        print("  \(pad("DesktopWorldStore.reconcile (20w/2d)", 38)) \(pad("\(r.iterations)", 7, right: true)) \(pad(String(format: "%.2f", r.p50_us), 11, right: true)) \(pad(String(format: "%.2f", r.p95_us), 11, right: true)) \(pad(String(format: "%.2f", r.mean_us), 11, right: true)) \(pad(String(format: "%.2f", r.max_us), 11, right: true))")
        let fp = report.speed.tree_fingerprint_36ctrl
        print("  \(pad("AgentWorldSnapshot.treeFingerprint(36)", 38)) \(pad("\(fp.iterations)", 7, right: true)) \(pad(String(format: "%.2f", fp.p50_us), 11, right: true)) \(pad(String(format: "%.2f", fp.p95_us), 11, right: true)) \(pad(String(format: "%.2f", fp.mean_us), 11, right: true)) \(pad(String(format: "%.2f", fp.max_us), 11, right: true))")
        print(dash)
        print("  \(pad("waitForAXCalm Profile", 28)) \(pad("Mean(ms)", 10, right: true)) \(pad("p95(ms)", 9, right: true)) \(pad("vs 250ms", 11, right: true)) \(pad("vs 600ms", 11, right: true)) \(pad("Status", 8, right: true))")
        print(dash)
        for p in report.speed.ax_calm_profiles {
            let v250 = String(format: "%+.1f%%", p.vs_250ms_savings_pct)
            let v600 = String(format: "%+.1f%%", p.vs_600ms_savings_pct)
            print("  \(pad(p.profile, 28)) \(pad(String(format: "%.1f", p.mean_ms), 10, right: true)) \(pad(String(format: "%.1f", p.p95_ms), 9, right: true)) \(pad(v250, 11, right: true)) \(pad(v600, 11, right: true)) \(pad(p.passed ? "PASS" : "FAIL", 8, right: true))")
        }

        print("\n[2] CONTEXT / TOKEN EFFICIENCY (DeltaSnapshot vs Full JSON)")
        print(dash)
        print("  \(pad("Workflow", 14)) \(pad("Full B", 9, right: true)) \(pad("Delta B", 9, right: true)) \(pad("Saved %", 9, right: true)) \(pad("Step2+ %", 10, right: true)) \(pad("Full Tok", 10, right: true)) \(pad("Delta Tok", 10, right: true)) \(pad("Check", 8, right: true))")
        print(dash)
        for h in [report.context_efficiency.horizon_8step, report.context_efficiency.horizon_16step] {
            print("  \(pad("\(h.steps)-step", 14)) \(pad("\(h.full_total_bytes)", 9, right: true)) \(pad("\(h.delta_total_bytes)", 9, right: true)) \(pad(String(format: "%.1f%%", h.byte_reduction_pct), 9, right: true)) \(pad(String(format: "%.1f%%", h.step2n_reduction_pct), 10, right: true)) \(pad("\(h.full_est_tokens)", 10, right: true)) \(pad("\(h.delta_est_tokens)", 10, right: true)) \(pad(h.invariants_passed ? "PASS" : "FAIL", 8, right: true))")
        }

        print("\n[3] WORLD MODEL CORRECTNESS MATRIX (\(report.summary.correctness_passed)/\(report.summary.correctness_total))")
        print(dash)
        for c in report.correctness_matrix {
            print("  [\(c.passed ? "PASS" : "FAIL")] \(pad(c.id, 4)) \(pad(c.name, 36)) \(c.detail)")
        }

        print("\n[4] LONG-HORIZON & UNCERTAINTY TASK SUITE (\(report.summary.scenarios_passed)/\(report.summary.scenarios_total))")
        print(dash)
        print("  \(pad("ID", 4)) \(pad("Status", 6)) \(pad("Category", 13)) \(pad("Scenario", 45)) \(pad("Steps", 7, right: true)) \(pad("Eff", 6, right: true)) \(pad("Mut", 4, right: true))")
        print(dash)
        for s in report.task_suite {
            print("  \(pad(s.id, 4)) \(pad(s.passed ? "PASS" : "FAIL", 6)) \(pad(s.category, 13)) \(pad(s.name, 45)) \(pad("\(s.steps_taken)/\(s.expected_steps)", 7, right: true)) \(pad(String(format: "%.2f", s.step_efficiency), 6, right: true)) \(pad("\(s.mutations_executed)", 4, right: true))")
        }

        print(rule)
        print(String(format: " SUMMARY: Correctness %d/%d | Scenarios %d/%d | Step Eff %.2f | Recovery %d/%d (%.1f%%) | Overall: %@",
                     report.summary.correctness_passed, report.summary.correctness_total,
                     report.summary.scenarios_passed, report.summary.scenarios_total,
                     report.summary.mean_step_efficiency,
                     report.summary.recovery_passed, report.summary.recovery_total,
                     report.summary.recovery_rate_pct,
                     report.summary.all_passed ? "PASS" : "FAIL"))
        print(" JSON report written to: \(jsonPath)")
        print(rule)
    }

    // MARK: - Main

    static func main() async throws {
        var jsonPath = "build/world-model-benchmark.json"
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--json"), idx + 1 < args.count {
            jsonPath = args[idx + 1]
        }

        let speed = await runSpeedBenchmarks()
        let eff8 = runHorizonEfficiency(steps: 8)
        let eff16 = runHorizonEfficiency(steps: 16)
        let correctness = runCorrectnessMatrix()
        let scenarios = try await runTaskSuite()

        let corrPassed = correctness.filter(\.passed).count
        let scenPassed = scenarios.filter(\.passed).count
        let meanEff = scenarios.isEmpty ? 0 : scenarios.map(\.step_efficiency).reduce(0, +) / Double(scenarios.count)
        let recScenarios = scenarios.compactMap(\.recovered)
        let recPassed = recScenarios.filter { $0 }.count
        let recRate = recScenarios.isEmpty ? 100.0 : (Double(recPassed) / Double(recScenarios.count) * 100.0)
        let speedPassed = speed.ax_calm_profiles.allSatisfy(\.passed)
        let effPassed = eff8.invariants_passed && eff16.invariants_passed
        let allPassed = speedPassed && effPassed && corrPassed == correctness.count && scenPassed == scenarios.count

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let report = BenchmarkReport(
            benchmark_version: "1.0",
            timestamp_iso8601: iso.string(from: Date()),
            speed: speed,
            context_efficiency: ContextEfficiencyReport(horizon_8step: eff8, horizon_16step: eff16),
            correctness_matrix: correctness,
            task_suite: scenarios,
            summary: SummaryMetrics(
                correctness_passed: corrPassed,
                correctness_total: correctness.count,
                scenarios_passed: scenPassed,
                scenarios_total: scenarios.count,
                mean_step_efficiency: round2(meanEff),
                recovery_passed: recPassed,
                recovery_total: recScenarios.count,
                recovery_rate_pct: round1(recRate),
                all_passed: allPassed
            )
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let jsonData = try encoder.encode(report)
        let outURL = URL(fileURLWithPath: jsonPath)
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try jsonData.write(to: outURL)

        printScorecard(report, jsonPath: jsonPath)

        if !allPassed {
            fputs("WorldModelBenchmark FAILED — see scorecard above.\n", stderr)
            exit(1)
        }
    }
}
