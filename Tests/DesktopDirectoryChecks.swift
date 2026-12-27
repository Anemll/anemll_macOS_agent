// Build with -D COMMAND_PANEL_TESTS and AnemllAgentHost/Voice*.swift.
// Verifies DesktopDirectory app/alias resolution, desktop-state questions,
// AXMenuBar matching, destructive-menu & negation guards, cross-app window
// search, actionable diagnostics, and VoiceControl Hop-1 routing.
import Foundation

@main @MainActor
struct DesktopDirectoryChecks {
    static func makeSnapshot() -> DesktopDirectory.Snapshot {
        let apps: [DesktopDirectory.AppEntry] = [
            .init(name: "Safari", url: URL(fileURLWithPath: "/Applications/Safari.app"),
                  bundleID: "com.apple.Safari", aliases: DesktopDirectory.aliases(for: "Safari")),
            .init(name: "Visual Studio Code", url: URL(fileURLWithPath: "/Applications/Visual Studio Code.app"),
                  bundleID: "com.microsoft.VSCode", aliases: DesktopDirectory.aliases(for: "Visual Studio Code")),
            .init(name: "Google Chrome", url: URL(fileURLWithPath: "/Applications/Google Chrome.app"),
                  bundleID: "com.google.Chrome", aliases: DesktopDirectory.aliases(for: "Google Chrome")),
            .init(name: "System Settings", url: URL(fileURLWithPath: "/System/Applications/System Settings.app"),
                  bundleID: "com.apple.systempreferences", aliases: DesktopDirectory.aliases(for: "System Settings")),
            .init(name: "Terminal", url: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
                  bundleID: "com.apple.Terminal", aliases: DesktopDirectory.aliases(for: "Terminal")),
        ]
        let windows: [DesktopDirectory.WindowEntry] = [
            .init(pid: 101, appName: "Safari", title: "Forge Research — Safari", isFrontmost: true),
            .init(pid: 202, appName: "Preview", title: "Q3 Pricing Report.pdf", isFrontmost: false),
            .init(pid: 303, appName: "Terminal", title: "zsh — mactop", isFrontmost: false),
        ]
        let menus: [DesktopDirectory.MenuEntry] = [
            .init(title: "New Private Window", path: ["File", "New Private Window"], enabled: true),
            .init(title: "Export as PDF…", path: ["File", "Export as PDF…"], enabled: true),
            .init(title: "Zoom In", path: ["View", "Zoom In"], enabled: true),
            .init(title: "Zoom Out", path: ["View", "Zoom Out"], enabled: true),
            .init(title: "Quit Safari", path: ["Safari", "Quit Safari"], enabled: true),
            .init(title: "Disabled Action", path: ["Edit", "Disabled Action"], enabled: false),
        ]
        return DesktopDirectory.Snapshot(
            frontApp: "Safari",
            frontPID: 101,
            installedApps: apps,
            runningApps: ["Preview", "Safari", "Terminal"],
            terminalTools: ["mactop"],
            windows: windows,
            menus: menus,
            menuCoverage: .complete
        )
    }

    static func wait(_ until: () -> Bool, timeoutMs: Int = 4000, line: UInt = #line) async throws {
        let steps = max(1, timeoutMs / 10)
        for _ in 0..<steps {
            if until() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Timed out waiting for directory route", line: line)
    }

    static func main() async throws {
        let snapshot = makeSnapshot()

        // 1. Known program & alias resolution (exact + unique shorthand, rejects unknown).
        precondition(DesktopDirectory.resolveApp("Safari", in: snapshot.installedApps)?.name == "Safari")
        precondition(DesktopDirectory.resolveApp("VS Code", in: snapshot.installedApps)?.name == "Visual Studio Code")
        precondition(DesktopDirectory.resolveApp("vscode", in: snapshot.installedApps)?.name == "Visual Studio Code")
        precondition(DesktopDirectory.resolveApp("Chrome", in: snapshot.installedApps)?.name == "Google Chrome")
        precondition(DesktopDirectory.resolveApp("Settings", in: snapshot.installedApps)?.name == "System Settings")
        precondition(DesktopDirectory.resolveApp("NonexistentApp", in: snapshot.installedApps) == nil)
        func entry(_ name: String, _ folder: String = "/Applications") -> DesktopDirectory.AppEntry {
            .init(name:name,url:URL(fileURLWithPath:"\(folder)/\(name).app"),bundleID:nil,
                  aliases:DesktopDirectory.aliases(for:name))
        }
        let chat = entry("ChatGPT")
        let sharing = entry("Screen Sharing")
        let catalog = [chat,sharing,entry("Screen Time")]
        precondition(DesktopDirectory.resolveApp("chat GPT",in:catalog) == chat)
        precondition(DesktopDirectory.resolveApp("C H A T G P T",in:catalog) == chat)
        precondition(DesktopDirectory.resolveApp("ScreenSharing",in:catalog) == sharing)
        precondition(DesktopDirectory.resolveApp("Screen",in:catalog) == nil)
        precondition(DesktopDirectory.resolveApp("chat GPT",in:catalog + [entry("ChatGPT","/Other")]) == nil)
        precondition(DesktopDirectory.resolveApp("chat GPT",in:catalog + [entry("ChatG PT")]) == nil)
        precondition(DesktopDirectory.resolveApp("chat.gpt",in:catalog) == nil)
        let local = DesktopDirectory.installedApps()
        for name in ["Safari","Screen Sharing","Finder","Keychain Access"] {
            precondition(DesktopDirectory.resolveApp(name,in:local) != nil,"Missing system app " + name)
        }
        print("Local application catalog:",local.count,"entries, including system tools, Finder and Safari")

        // 2. Desktop-state questions answered directly from live snapshot (never blind Q&A).
        if case .answer(let r1) = DesktopDirectory.resolve("Is MacTop running?", in: snapshot) {
            precondition(r1.localizedCaseInsensitiveContains("mactop") && r1.contains("terminal"), r1)
        } else { preconditionFailure("Expected running terminal tool answer") }

        if case .answer(let r2) = DesktopDirectory.resolve("Is Chrome running?", in: snapshot) {
            precondition(r2.contains("Google Chrome") && r2.contains("not currently running"), r2)
        } else { preconditionFailure("Expected installed-not-running answer") }

        if case .answer(let r3) = DesktopDirectory.resolve("Is Safari open?", in: snapshot) {
            precondition(r3.contains("Yes, Safari is running"), r3)
        } else { preconditionFailure("Expected running GUI app answer") }

        if case .answer(let r4) = DesktopDirectory.resolve("What windows are open?", in: snapshot) {
            precondition(r4.contains("3 visible windows") && r4.contains("Q3 Pricing Report.pdf"), r4)
        } else { preconditionFailure("Expected window inventory answer") }

        if case .answer(let r5) = DesktopDirectory.resolve("What apps are running?", in: snapshot) {
            precondition(r5.contains("3 running apps") && r5.contains("mactop"), r5)
        } else { preconditionFailure("Expected running apps answer") }

        // 3. Cross-app window search ("Where is …?" and direct window title match).
        if case .window(let win) = DesktopDirectory.resolve("Where is the Q3 Pricing Report window?", in: snapshot) {
            precondition(win.appName == "Preview" && !win.isFrontmost)
        } else { preconditionFailure("Expected background Preview window match") }

        // 4. Active app Menu Bar discovery (enabled, non-destructive only).
        if case .menu(let item, let app) = DesktopDirectory.resolve("Export as PDF", in: snapshot) {
            precondition(app == "Safari" && item.displayPath == "File → Export as PDF…")
        } else { preconditionFailure("Expected Export as PDF menu match") }

        if case .menu(let item, _) = DesktopDirectory.resolve("Open a new private window", in: snapshot) {
            precondition(item.displayPath == "File → New Private Window")
        } else { preconditionFailure("Expected New Private Window menu match") }

        if case .menu(let item, _) = DesktopDirectory.resolve("Zoom in", in: snapshot) {
            precondition(item.title == "Zoom In")
        } else { preconditionFailure("Expected Zoom In menu match") }

        // Disabled, destructive, negated, dictation and general-knowledge phrases must NOT match.
        precondition(DesktopDirectory.resolve("Disabled Action", in: snapshot) == nil)
        precondition(DesktopDirectory.resolve("Quit Safari", in: snapshot) == nil)
        precondition(DesktopDirectory.resolve("Don't export as PDF", in: snapshot) == nil)
        precondition(DesktopDirectory.resolve("Paste into active Pi Export as PDF", in: snapshot) == nil)
        precondition(DesktopDirectory.resolve("What is the capital of France?", in: snapshot) == nil)

        // 5. Actionable diagnostic summary explains checked surfaces.
        let diag = DesktopDirectory.diagnosticSummary(in: snapshot)
        precondition(diag.hasPrefix("No matching action.") && diag.contains("Safari") && diag.contains("5 menu items") && diag.contains("3 open windows"), diag)

        // 6. VoiceControl Hop-1 end-to-end routing (no live AX, no live Gemma, no actions executed).
        let suite = "desktop-directory-check-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var replies = [String]()
        let voice = VoiceControl(whisper: nil, labelWorker: nil, preferences: defaults, currentEditor: { nil }) { _, _ in
            preconditionFailure("Read-only directory routing must never execute an action")
        }
        voice.desktopDirectory = { snapshot }
        voice.showReply = { replies.append($0) }

        func runTyped(_ phrase: String, expect substring: String, line: UInt = #line) async throws {
            let before = replies.count
            voice.typeCommand()
            voice.edit(phrase)
            voice.submit()
            try await wait({ replies.count > before && voice.phase == .idle }, line: line)
            let last = replies.last ?? ""
            precondition(last.contains(substring), "Expected '\(substring)' in '\(last)'", line: line)
            voice.dismiss()
        }

        try await runTyped("Is MacTop running?", expect: "mactop is running in a terminal")
        try await runTyped("How many apps are installed?", expect: "5 installed apps")
        try await runTyped("Is VisualStudioCode installed?", expect: "Visual Studio Code is installed")
        try await runTyped("What windows are open?", expect: "3 visible windows")
        try await runTyped("Where is the Q3 Pricing Report window?", expect: "Q3 Pricing Report.pdf")
        try await runTyped("Export as PDF", expect: "File → Export as PDF…")
        try await runTyped("Some completely unknown thing", expect: "Checked Safari (5 menu items) and 3 open windows")

        // 7. Milestone 2: Rank-before-cut up to 96 labels (item past index 32 still wins #1).
        var wideNames = (1...64).map { "Toolbar Control \($0)" }
        wideNames.append("Export as PDF…")
        wideNames.append(contentsOf: (66...80).map { "Menu Action \($0)" })
        let wide = ScreenLabels(wideNames)
        precondition(wide.labels.count == 80, "Expected 80 labels, got \(wide.labels.count)")
        var wideScores = [Double](repeating: 0.40, count: 80)
        wideScores[64] = 0.91 // "Export as PDF…" beyond the old 32-label cutoff
        wideScores[10] = 0.78
        wideScores[70] = 0.75
        let wideReading = SpeechReading(id: "wide", gemma: "", scores: wideScores)
        precondition(wide.shortlist(wideReading) == ["Export as PDF…", "Toolbar Control 11", "Menu Action 71"])
        precondition(wide.shortlist(wideReading, limit: 10).count == 10)

        // Cap remains bounded at ScreenLabels.maxLabels (96).
        let oversized = ScreenLabels((1...130).map { "Control \($0)" })
        precondition(oversized.labels.count == ScreenLabels.maxLabels)

        // Optional live AgentLabels chunked >32-label match check when helper path is passed.
        if CommandLine.arguments.count == 2 {
            let helper = URL(fileURLWithPath: CommandLine.arguments[1])
            let worker = SpeechWorker(.init(executable: helper, arguments: [], labelsOnly: true))
            defer { worker.unload() }
            worker.warm()
            try await wait({ worker.isReady }, timeoutMs: 25000)
            var liveNames = (1...40).map { "Background Button \($0)" }
            liveNames.append("Export as PDF…")
            liveNames.append("Zoom In")
            liveNames.append(contentsOf: (43...70).map { "Other Setting \($0)" })
            let liveScreen = ScreenLabels(liveNames)
            precondition(liveScreen.labels.count == 70)
            try await worker.prepare(liveScreen.labels)
            let reading = try await worker.match("make this a PDF", labels: liveScreen.labels, clip: nil)
            precondition(reading.scores.count == 70)
            let top = liveScreen.shortlist(reading)
            precondition(top.contains("Export as PDF…"), "Expected Export as PDF… in top 3, got \(top)")
            print("Live AgentLabels 70-label chunked rank-before-cut passed:", top)
        }

        print("DesktopDirectory app aliases, state queries, AXMenuBar search, rank-before-cut and VoiceControl Hop-1 passed")
    }
}
